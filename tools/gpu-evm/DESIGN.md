# GPU EVM design

`tools/gpu-evm` executes batches of Ethereum transactions on a Metal GPU and applies
them to a state that lives in GPU-visible memory. The result of a batch equals the
result of executing its transactions one by one in order.

This file is the contract between the components. Change it only together with the code.

## Pipeline

```
host                                  GPU
----                                  ---
encode Tx[] + calldata + access lists
group by sender/recipient  ---------> exec     lanes fetch groups, 32 per SIMD group, until none is left
                                               one lane runs a group's transactions in order
                                               reads the immutable base state
                                               writes receipts, logs, output, Access records
                                      claim    unique record per new key (index CAS)
                                      assign   new keys get table records with zero values
                                      mark     writers exchange the location's cell, chaining all writers
                                      check    observers compare the cell with their own group
                                      gate     commit size = 0 unless every counter is clean
                                      commit   final values -> state tables
read counters, receipts <------------ one command buffer, one wait
conflicts? merge groups, new round
credit fees to the coinbase
```

## Correctness rules

1. `exec` never writes the base state (`accts`, `slots`, their indexes, existing code).
   A group sees the base state plus its own earlier writes, held in a lane-private overlay.
2. `exec` emits one `Access` record for every location the group observed or changed,
   including locations observed by transactions that reverted, halted or were invalid.
   Written flags are sticky across transaction boundaries. A location is written when any
   transaction of the group left it, at that transaction's end, with a value different from
   the one the transaction started with. A later transaction that restores the base value does
   not clear the flag, and neither does a key that starts absent and ends absent.
   A value that changes and returns inside one transaction is observed only, because no other
   transaction can see it (reentrancy locks rely on this for parallelism).

   Why final values are not enough: take interleaved groups A = [tx0, tx2] and B = [tx1].
   tx0 writes a slot 0 to 1, tx1 reads it, tx2 restores 0. Comparing A's final value with the
   base state reports a read-only slot, no conflict is found, and tx1 commits a receipt that
   read 0 instead of 1. `tests/engine.zig` must cover this write-read-write case.
3. Two groups conflict when one writes a location that the other observes or writes.
   The host merges conflicting groups (union-find), keeps block order inside each group and
   runs the merged groups again. Groups that did not conflict keep their results, and their
   records take part in the next check.
4. The batch commits only when no records conflict, no transaction is unsupported, no group
   needs a retry and the coinbase rule holds. Otherwise the state tables stay unchanged.
   Then no group observed or wrote a location that another group wrote at any transaction
   boundary, so running the groups in parallel equals running all transactions in order.
5. Coinbase rule: the fee credit is commutative, so the host adds the sum of fees after the
   commit. A transaction that touches the coinbase account explicitly (as sender, recipient,
   BALANCE, EXTCODE*, call target or beneficiary) raises GE_CT_COINBASE. The host then runs
   the whole batch as one group with GE_PF_SERIAL, where the coinbase is an ordinary account
   credited after every transaction.
6. An invalid transaction (GE_ST_INVALID_FIRST..) changes nothing, pays nothing and the batch
   continues, as in a sequential executor that skips it.
7. An unsupported transaction (GE_ST_UNSUPPORTED_FIRST..) makes the engine refuse the batch.
   Nothing is applied and the caller learns the transaction index and the reason.
8. Lane limits are not semantics. A group that hits one (GE_ST_RETRY_FIRST..) runs again on the
   GPU in a larger lane class. If the largest class is too small the batch is refused.
9. Nothing falls back to the CPU. Every reported result names the tier that produced it.

## Mandatory regressions

Every one of these runs on the device and is compared with the sequential CPU reference.

1. Write-read-write: groups [tx0, tx2] and [tx1] where tx2 restores what tx0 wrote. Cover a
   present slot, a slot that starts absent and ends absent, an account balance, and an account
   that starts absent and ends absent.
2. The same shape where one of the writes sits in a transaction or call frame that rolls back.
   A rolled back write is not a write; what the transaction observed is still observed.
3. Transitive retries: merging two groups changes the merged group's accesses so that it now
   conflicts with a group that was clean in the previous round. Stale records of replaced
   groups must not take part in the next check, and records of kept groups must.
4. A write that changes and returns inside one transaction must not create a conflict.

## Transaction rules

Fork rules: Cancun, Prague, Osaka (function constant `GE_FORK`). Default Osaka, the same as
Guillotine. Validation, gas and settlement match `src/tx_runner.zig` and the EEST state tests.
A batch is not a block: each gas limit is checked against the block gas limit on its own, there
is no cumulative block gas check, no system calls and no withdrawals. Sender recovery, RLP
decoding and the state root are outside the engine.

An account is empty when nonce = 0, balance = 0 and code = 0. Empty accounts and missing
accounts are the same thing, so the tables may hold empty accounts and zero slots.

## Kernel runtime interface

Kernels are header-only MSL. `exec` kernels differ only in how they run code. Include order:
`abi.h`, `u256.h`, `keccak.h`, `lane.h`, `state.h`, `tx.h`, then `interp.h` or a generated unit.

`layout.h` (after `abi.h`) is the only place that knows how lane scratch is laid out:

```c
// Index of word `i` of lane `lane` in an array that holds `cap` words per lane.
uint lane_ix(uint lane, uint cap, uint i);
U256 lane_load(device const uint* base, uint lane, uint cap, uint i);          // 8 words from i
void lane_store(device uint* base, uint lane, uint cap, uint i, U256 value);
```

`u256.h` (operands in EVM stack order, first popped first):

```c
U256 u256_zero(); U256 u256_one(); U256 u256_max(); U256 u256_u32(uint); U256 u256_u64(ulong);
U256 u256_add(a,b) _sub _mul _div _sdiv _mod _smod _exp(base,exponent) _addmod(a,b,n) _mulmod(a,b,n)
U256 u256_signextend(byte_index, x) _byte(index, x) _shl(shift, x) _shr(shift, x) _sar(shift, x) _clz(x)
U256 u256_and _or _xor _not;  bool u256_eq _lt _gt _slt _sgt _is_zero
bool u256_add_carry(a, b, thread U256& r);   // true on overflow
bool u256_sub_borrow(a, b, thread U256& r);  // true when a is below b
U256 u256_bswap(U256);        // converts wire-order words to a number and back
uint u256_sat32(U256);        // value, or 0xffffffff when it does not fit
uint u256_bits(U256);         // bit length
U256 u256_addr(Addr);  Addr addr_u256(U256);  bool addr_eq(Addr, Addr);
uint bswap32(uint);
```

`keccak.h`: a sponge that takes 32-bit words in wire order, so callers choose the memory layout.

```c
struct Keccak;                                    // state + position
void keccak_init(thread Keccak&);
void keccak_word(thread Keccak&, uint wire_word); // absorbs 4 bytes, permutes at the rate
void keccak_tail(thread Keccak&, uint wire_word, uint bytes);  // final 0..3 bytes
U256 keccak_final(thread Keccak&);                // digest as a number
U256 keccak_words64(U256 a, U256 b);              // keccak256(a || b), the mapping-slot case
U256 keccak_word32(U256 a);
```

`lane.h` defines `struct Lane`: pointers `constant Gpu* g`, `constant Params* p`, the lane index,
group index, transaction index, the per-group transaction sequence number `seq` (tags warm flags
and original values), overlay/journal/log fill counts, the signed refund counter, `steps`, and a
sticky `fault` (GE_ST_UNSUPPORTED_* or GE_ST_RETRY_*) with `detail`. A set fault ends the group.
Static mode, frames, stack and memory belong to the interpreter.

`state.h`: `ai` and `si` index the lane overlay. All mutations are journaled.

```c
uint  acct_get(thread Lane&, Addr);                       // find or load, no warm change
uint  acct_warm(thread Lane&, Addr, thread bool& cold);   // EIP-2929 access
U256  acct_balance(thread Lane&, uint ai);                // marks GE_ACC_BAL
ulong acct_nonce(thread Lane&, uint ai);                  // marks GE_ACC_BAL
uint  acct_code(thread Lane&, uint ai);                   // marks GE_ACC_CODE, returns CodeRec id
bool  acct_empty(thread Lane&, uint ai);                  // marks both
bool  acct_debit(thread Lane&, uint ai, U256);            // false when the balance is too small
void  acct_credit(thread Lane&, uint ai, U256);
void  acct_set_nonce(thread Lane&, uint ai, ulong);
void  acct_set_code(thread Lane&, uint ai, uint code);
bool  acct_created(thread Lane&, uint ai);  void acct_mark_created(thread Lane&, uint ai);
void  acct_destroy(thread Lane&, uint ai);                // deletion at the end of the transaction
bool  acct_has_storage(thread Lane&, uint ai);            // EIP-7610 collision rule
uint  slot_warm(thread Lane&, uint ai, U256 key, thread bool& cold);
U256  slot_value(thread Lane&, uint si);  U256 slot_original(thread Lane&, uint si);
void  slot_write(thread Lane&, uint si, U256);
U256  tload(thread Lane&, uint ai, U256 key);  void tstore(thread Lane&, uint ai, U256 key, U256 v);
uint  state_mark(thread Lane&);  void state_revert(thread Lane&, uint mark);  // logs, refund too
// Logs: reserve, fill, done. log_word writes wire-order words of the data part.
uint  log_begin(thread Lane&, Addr, uint topics, uint data_len);
void  log_topic(thread Lane&, uint log, uint i, U256);  void log_word(thread Lane&, uint log, uint i, uint w);
```

Created code lives in the lane (`state.h`). It is contiguous, not interleaved, so one view type
serves table code and lane code:

```c
struct CodeView { device const uint* words; device const uint* jumpdests; uint len; };
CodeView code_view(thread Lane&, uint code);                // any code id, 0 is the empty code
U256 code_hash(thread Lane&, uint code);
uint code_begin(thread Lane&, uint len);                    // GE_CODE_LANE id; fault when full
void code_word(thread Lane&, uint code, uint i, uint wire_word);
void code_finish(thread Lane&, uint code, bool hash);       // jumpdest bitmap, optional hash
uint code_mark(thread Lane&);  void code_release(thread Lane&, uint mark);  // drop initcode
```

`group_end` installs surviving created code into the code tables (counters GE_CT_CODES,
GE_CT_CODE_BYTES, GE_CT_JUMP_WORDS). The host restores those counters when the batch is refused.

`precompile.h` (owner crypto) is called by the interpreter for every precompile except identity,
which is a plain memory copy:

```c
// In: a functor, uint operator()(uint i) const returns wire-order input word i, zero past the end.
struct PreResult { uint status; uint gas; uint out_len; };  // status GE_ST_SUCCESS, GE_ST_PRECOMPILE,
                                                            // GE_ST_OUT_OF_GAS, GE_ST_UNSUPPORTED_PRECOMPILE
                                                            // or GE_ST_RETRY_PRECOMPILE; gas = cost
bool precompile_active(uint id);                            // for GE_FORK
template <typename In>
PreResult precompile_run(uint id, thread const In& in, uint in_len, uint gas, thread uint* out); // 256 words
```

`tx.h`:

```c
struct TxRun { ... };   // sender ai, target ai, code id, execution gas, value, price, floor, flags
bool tx_begin(thread Lane&, uint tx_index, thread TxRun&);   // false: the receipt is final
struct RunResult { uint status; uint gas_left; uint out_off; uint out_len; uint detail; Addr created; };
// The runner copies the output into the arena itself with out_begin and out_word.
uint out_begin(thread Lane&, uint bytes);  void out_word(thread Lane&, uint out, uint i, uint w);
void tx_end(thread Lane&, thread TxRun&, thread const RunResult&);
void group_end(thread Lane&);    // emits Access records, installs created code, counts faults
```

An execution kernel is this loop, with `run` supplied by the interpreter or by a compiled unit:

```c
// tid is the lane. One thread of the SIMD group adds 32 to counters[GE_CT_NEXT] and every lane
// takes its share, until the counter passes p.group_count. The host dispatches p.lanes threads
// and sizes group_count so that one dispatch stays well below a second.
Lane L = lane_init(g, p, tid, id);  Group group = g.groups[p.group_base + id];
for (uint i = 0; i < group.count && L.fault == 0; ++i) {
    TxRun t;
    if (tx_begin(L, g.order[group.first + i], t)) {
        RunResult r = run(L, t);
        if (L.fault == 0) tx_end(L, t, r);
    }
}
group_end(L);
```

A group that reaches `step_budget` raises GE_ST_RETRY_STEPS. With GE_PF_SUSPEND the lane stores its
whole state in `lane_save` instead, counts itself in GE_CT_SUSPENDED and stops fetching groups. The
host dispatches the same lanes again with GE_PF_RESUME until no lane is suspended.

## Rounds

Group ids are unique within a batch. When the host merges or retries groups it gives the new group
a new id and marks the replaced ids dead. `spare[0]` of the address table holds one word per group
id (1 = live); the settle kernels skip records of dead groups. The check kernel writes one
(group, writer) pair per conflicting record to `spare[1]`, and the host
feeds the pairs to union-find. The order array, the receipts and the arenas survive across rounds.

## Host interface

All Zig files form one module named `gpu` (root `gpu.zig`), so files import each other by relative
path and tests, benchmarks and tools use `@import("gpu")`: `gpu.abi`, `gpu.types`, `gpu.device`,
`gpu.engine`, `gpu.jit`, `gpu.ref`, `gpu.workloads`, `gpu.diff`. A broken file breaks everybody, so
run `zig ast-check` before you replace a shared file.

`device.zig` wraps Metal (`metal/bridge.m`):

```zig
pub const Device = struct {
    pub fn init(allocator: std.mem.Allocator) !Device          // error.NoDevice without a GPU
    pub fn deinit(self: *Device) void
    pub fn buffer(self: *Device, bytes: usize) !Buffer         // shared storage, zeroed, resident
    pub fn library(self: *Device, metallib: []const u8) !Library
    pub fn compile(self: *Device, source: []const u8) !Library // runtime MSL; diagnostics() on error
    pub fn diagnostics(self: *Device) []const u8
    /// `constants` are the values of function constants 0, 1, ... (GE_FORK, GE_HEAVY).
    pub fn pipeline(self: *Device, library: Library, name: [:0]const u8, constants: []const u32) !Pipeline
    pub fn begin(self: *Device) !Commands
};
pub const Buffer = struct {                                    // also valid through its GPU address
    ptr: [*]align(16384) u8, len: usize, address: u64,
    pub fn slice(self: Buffer, comptime T: type) []T
    pub fn deinit(self: *Buffer) void
};
pub const Commands = struct {                                  // one command buffer, serial dispatches
    pub fn dispatch(self: *Commands, p: Pipeline, gpu: Buffer, params: []const u8, threads: u32) void
    pub fn dispatchIndirect(self: *Commands, p: Pipeline, gpu: Buffer, params: []const u8,
        args: Buffer, offset: usize) void                      // three u32 threadgroup counts
    pub fn commit(self: *Commands) !void
    pub fn wait(self: *Commands) !Timing                       // error.GpuFault on a failed buffer
};
pub const Timing = struct { gpu_ns: u64, wall_ns: u64 };
```

`gpu` is bound at buffer(0) (an `abi.Gpu` address table or any other struct of addresses) and `params`
at buffer(1) as inline constants up to 4 KiB. Dispatches in one command buffer run in order, each one
sees the writes of the previous one. Threadgroups hold 32 threads.

`dev.sh` builds and runs one test or tool without the repository build:

```
tools/gpu-evm/dev.sh test tests/arith.zig shaders/unit.metal            # test root, then shader files
tools/gpu-evm/dev.sh run bench.zig shaders/exec_interp.metal shaders/settle.metal -- --help
```

It compiles the named shader files to one metallib that the program reads as
`@embedFile("metallib")` and uses `GE_CACHE` as the Zig cache directory.

`engine.zig` exports:

```zig
pub const Options = struct {
    fork: types.Fork = .osaka,
    accounts: u32, slots: u32,      // table capacities, rounded up to powers of two
    max_txs: u32, data_bytes: u32,  // batch capacities
    tier: enum { interpreter, compiled } = .interpreter,
    seed: u32 = 0,
};
pub const Engine = struct {
    pub fn init(allocator: std.mem.Allocator, options: Options) !Engine
    pub fn deinit(self: *Engine) void
    pub fn load(self: *Engine, accounts: []const types.Account) !void   // replaces the state
    pub fn encode(self: *Engine, txs: []const types.Transaction) !Batch // types -> ABI arrays
    pub fn execute(self: *Engine, batch: Batch, block: types.Block) !Outcome
    pub fn receipts(self: *Engine, allocator, outcome) ![]types.Receipt
    pub fn dump(self: *Engine, allocator) ![]types.Account              // sorted, non-empty
};
pub const Outcome = union(enum) {
    committed: Stats,
    refused: struct { tx: u32, status: types.Status, detail: u32 },     // state unchanged
};
pub const Stats = struct {
    rounds: u32, groups: u32, conflicts: u32, serial: bool,
    interpreted: u32, compiled: u32,       // transactions per tier
    gas: u64, steps: u64,
    gpu_ns: u64,                           // GPUEndTime - GPUStartTime, summed over buffers
    wall_ns: u64,                          // execute() entry to return
};
```

`ref/` implements the same input and output with the Guillotine CPU EVM (`src/tx_runner.zig`), so a
differential test runs one workload on both and compares receipts and the full post-state.

## Ownership

| Owner | Files |
| --- | --- |
| lead | `shaders/abi.h`, `abi.zig`, `types.zig`, `gpu.zig`, `metal/*`, `device.zig`, `build_step.zig`, `dev.sh`, `DESIGN.md`, `README.md`, root `build.zig` |
| metalperf | `shaders/layout.h`, `perf/*` |
| arith | `shaders/u256.h`, `shaders/keccak.h`, `shaders/unit.metal`, `tests/arith.zig` |
| crypto | `shaders/precompile*.h`, `shaders/precompile_unit.metal`, `tests/precompiles*.zig` |
| txstate | `shaders/lane.h`, `shaders/state*.h`, `shaders/tx.h`, `shaders/state_unit.metal`, `tests/txstate*.zig` |
| interp | `shaders/interp*.h`, `shaders/exec_interp.metal`, `tests/opcodes*.zig` |
| engine | `engine*.zig`, `state.zig`, `schedule.zig`, `batch.zig`, `shaders/settle.metal`, `tests/engine*.zig` |
| jit | `jit.zig`, `jit/*`, `shaders/jit*.h`, `tests/jit*.zig` |
| oracle | `ref.zig`, `ref_lib.zig`, `ref/*`, `revm/*`, `tests/ref*.zig` |
| conform | `eest*.zig`, `fuzz*.zig`, `diff.zig`, `tests/differential*.zig` |
| bench | `workloads.zig`, `workloads/*`, `bench*.zig`, `RESULTS.md` |
| proof | `verify/*` |
