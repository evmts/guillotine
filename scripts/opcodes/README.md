# Historical opcode regressions

The old patches sometimes disagree about operand order. These tests use pop
order, with the first argument on top. They exercise the current EVM against
literal results and a separate integer oracle. Some patches originally changed
a reference interpreter that has since moved or been removed. The table maps
behavior across revisions, without assuming that every part of a commit is
covered or that the old executable was reproduced.

## Run

From the repository root, build the current shared library. On macOS use the
same commands with the library suffix changed to .dylib.

```sh
zig build shared -Doptimize=ReleaseFast
export GUILLOTINE_FFI_LIB="$PWD/zig-out/lib/libguillotine_ffi.so"
python3 -B -m unittest discover -s scripts/opcodes -v
python3 -B scripts/opcodes/prove_words.py
```

The Linux SDK job runs the tests on its fresh build. The formal verification
job runs the proof with the same pinned Z3 binary as the SMT suite. Local runs
need the Python standard library and the Z3 executable on PATH.

## Arithmetic, comparison and bitwise operations

| Regression | Historical commits |
|---|---|
| SUB, DIV, SDIV, MOD and SMOD positions and zero divisors | 23ffa1d9, 116da330, 98dc836f, 16613a0b, 4468ca58, 4be05995, b4655e0b, 5d277c53, 30ff0d5b, 0894518a, d6931ad8, 392ea709 |
| Arithmetic and comparison operand conventions | 3bdb3f54, a4457a13, d8956d55, 6b515085 |
| LT, GT and signed comparisons | 09b05ce2, af1cd1db, 9aedabb7, 3f1960ce, 9c5a303a, 03392dd7 |
| Third operand modulus and wide intermediate | 327d1a8b, 23c6a313, 3573b74c, ea1788c5, dcf73041 |
| EXP base, exponent and byte-count pricing in Cancun | 2219059b, 6c5d3eff, f5b70c85, 606681db, dfcc4d0d |
| Shift direction, sign fill, large counts and extension index | 66ac775c, 0e343c2a, 62a03a74, 77d6543c |

Each fixed vector in test_words.py calls the C SDK with a single opcode and
a store/return epilogue. It compares success, gas and exact bytes. The CLI
runs one transaction per generated batch, packs each result into its own
memory word, and checks the digest of the complete return data, exact gas
including memory expansion, and status. The corpus uses 192 cases per opcode
with seed 0xB4655E0B plus the opcode number. The timing check runs a separate
96-case workload for seven iterations after warmup. It checks repeatability
and reports execution time. Gas is deterministic. Compare timings only on
equivalent machines.

The Z3 check in prove_words.py reads selected straight-line argument and
operator expressions from handlers_arithmetic.zig, handlers_comparison.zig
and handler_abi.zig. For arbitrary 256-bit stack inputs it checks SUB and the
four inequalities, and checks operand positions at the DIV, MOD, SDIV, SMOD,
ADDMOD, MULMOD, EXP and SIGNEXTEND helper boundaries. The swapped SUB control
must have a counterexample. Separate models check the carry and borrow rule in
verified_ops.addmodReduced and addmod64Reduced on reduced inputs, and the
SHL/SHR/SAR overshift branches in handlers_bitwise.zig assuming correct u8
limb shifts. The extraction assumes a valid stack, normal dispatch and the
existing handler shapes. It does not prove the compiler, the full handlers,
the helper bodies, gas accounting, or any removed reference interpreter.
The existing Lean Arithmetic module separately checks signed arithmetic,
SIGNEXTEND, SAR, BYTE and EXP byte counting.

## Copy, halt and stack boundaries

| Regression | Historical commits |
|---|---|
| MCOPY pop order and overlapping ranges | 93a57017, ae7eb9c4, 9aedabb7, 4468ca58 |
| CALLDATACOPY and CODECOPY offsets, truncation and zero padding | 7563b7f6, 692ae42d, 9af066f2, 084e5751 |
| RETURN and REVERT ranges, data and expansion gas | 321ef456, a1aa044f, 74289cf4, d51f5d14, 33d83797, 9a986254, 71c1bd73 |
| First-block validation, jump underflow and DUP/SWAP bounds | 846268bb, 6f02b479, c0ca0c65, 1281bb15, e939765b |
| Conditional branch order and valid destinations | 0799b6f9, 8c11d8ca, 4b64a327, 0c2f1c01, 38f067e7, 36dd407d, 5691a55f, 610c0a71 |
| Truncated PUSH termination | 435772fb, 0a1f6de5, e2a19f64 |

The native memory tests compare exact bytes from an independent before-image
and check intrinsic, copy and expansion gas separately from success. The 576
generated copies use seed 0xAE7EB9C4. The CLI times 1 KiB copies and verifies
both successful output and revert data. Stack tests exhaust all 528 truncated
PUSH layouts and all 298 underflow depths for the selected opcodes, exercise
capacity boundaries, and generate 256 stack permutations and 192 branches.
Seeds are 0x435772FB, 0x1281BB15 and 0x0799B6F9. CLI runs independently
check both exceptional and successful paths, with repeated deep stacks.

Run `python3 -B scripts/opcodes/prove_paths.py` alongside the word proof.
Z3 checks the two-window MCOPY index mapping for arbitrary overlap using
the width table in handlers_memory.zig. The model assumes both loads see the
original memory. The script checks the load/store ordering, derives argument
positions from the named pop sequences, and checks copy charge rounding,
64-bit source clamping and the haltFast slice bounds. Separate models cover
the first-block guard at capacity 1024, DUP source bounds, SWAP involution,
and the PUSH sentinel given the allocator's pad length. A 32-byte pad must
yield a counterexample. These claims assume valid memory ownership, stack
metadata and padded buffers. They exclude allocator internals, full copying
loops, state rollback and compiler correctness.

## Persistent state and context

| Behavior | Historical changes |
| --- | --- |
| SSTORE update cost, refunds, operand order and cold access | 499cc16a, c81ae52b, 435772fb, 817fdfde, eee84be5, 4be05995, ff2f50dc |
| Successful snapshots, reverted transfers and sender nonce | d8659c69, bcceb882, 9faccc7c |
| Self-transfer balance | 33cd1bda, e377c2a4 |
| CHAINID width, warm beneficiary, opcode 0x44 and transaction origin | 1e65ac31, 9a7447d1, 5e9700bf, f05dd1c9, eee84be5, 53f26e06 |

The direct SDK tests perform a simulation and two calls per case on the
same handle. They observe balances, storage, an adjacent slot, nonce, gas
and output. They cover 108 three-write combinations with success or revert
and 192 generated sequences of up to 12 writes (seed 0xC81AE52B). Two
additional calls bracket the 2300 gas sentry. The context test varies 128
blocks and messages including wide chain IDs, then exercises self-transfer
on 68 balances (seeds 0x1E65AC31 and 0x33CD1BDA). The CLI repeats five
write patterns with success and revert and two message contexts, with
independent literal gas checks on successful writes.

Run `python3 -B scripts/opcodes/prove_state.py`. Z3 compares a transcription of
Cancun SSTORE branches, using Zig prices, with a refund entitlement model
over all triples of 256-bit values. It also checks the guarded in-place
shortcut, cold surcharge and maximal refund under the London cap. Other
claims cover chain ID width on admitted inputs, big-endian PREVRANDAO,
and zero-fee transfer conservation. Extra cold charges, truncating to 16
bits and writing a stale self-transfer balance must yield counterexamples.
These are algebraic models with selected source checks. They assume correct
account selection, no overflow, valid snapshots and the stated byte order.
Commit, rollback and nonce handling are checked by execution only.

## Nested calls

| Behavior | Historical changes |
| --- | --- |
| Argument order, stack depth, gas forwarding and cold access | e2334bff, 92ad65d0, 038b48c8, 670bdce6, 066298e1, 4ea33b53, eca7233b |
| Changing return data, clipped output and EIP-211 bounds | e6fb6ff1, d024f7a4, 1e8c5b89, 8daf2638, 0cad9192 |
| Storage owner, static protection and nested rollback | 4321a727, c4674582, 817fdfde, 9faccc7c |

The native tests install a separate child account. They exercise CALL,
CALLCODE, DELEGATECALL and STATICCALL in 256 generated pairs of cold and
warm calls, 128 gas and value cases and 128 storage cases. The seeds are
0xE6FB6FF1, 0xECA7233B and 0x4321A727. Checks include both copies of return
data, the untouched output suffix, all five child context fields, committed
balances and storage at both addresses. The CLI repeats eight return-data
workloads five times and checks eight more for ownership and forwarding.
The tests target observable behavior. No particular JIT tier is forced.

Run `python3 -B scripts/opcodes/prove_calls.py`. The script follows Zig
parameter names from buildCallParams into three execute_frame sites and
checks owner and caller selection for arbitrary addresses. The remaining
models cover two-level snapshot selection, the EIP-150 cap, stipend bounds,
cold precharge, clipped output and checked return ranges. They assume
valid call parameters reach those sites, working snapshots, 2300 stipend,
9000 value charge and a 64-bit host. They exclude compiled fast paths,
tracing and database internals. Incorrect DELEGATECALL ownership, retrying
a cold failure at warm cost and skipping the empty copy offset check must
all produce counterexamples.

## Contract creation

| Behavior | Historical changes |
| --- | --- |
| CREATE and CREATE2 nonce, salt, price, initcode and collision | 2d6d233b, 92ce010e, d974d49a, b7797c34, 7b022003, 435772fb, 9a7447d1 |
| Address formatting, constructor RETURN and stored runtime | 36883087, 2a0a3a19, 87602b60, a8f9ffd5, 2d2efaba, b177a306 |

Factories copy constructor bytes from calldata. Both variants return the
address and return-data size. Fixed addresses were computed independently
with Foundry's `cast compute-address` for each deployer and nonce, or salt
0xffff…ffff and initcode 0x69602a60005260206000f3600052600a6016f3.
The direct tests fetch code, nonce and balances, then call the deployed
contract. Seed 0xB7797C34 generates 192 more cases with arbitrary salts,
nonces, endowments, runtime bytes and constructor padding. These check
address width and the state at the reported address. Other cases cover
initcode sizes through 49153, one gas below the admission threshold,
insufficient funds, nonce exhaustion, collisions, oversized runtime and
the reserved 0xEF prefix. Six CLI workloads include repeated deployment
and revert for both variants.

Run `python3 -B scripts/opcodes/prove_create.py`. The models cover default
size limits, rounded word charges, runtime deposit bounds, nonce selection,
snapshot ordering and address width. They assume standard Cancun prices,
correct address derivation and working account and snapshot primitives.
The script checks the order of snapshot and nonce calls in both Zig paths.
The two negative models use floor rounding and an early nonce snapshot.

## Fork transitions

| Behavior | Historical changes |
| --- | --- |
| Opcode activation, CLZ and calldata floor | af9a4f63, c08b17f5, 63c359f3, c61e7c17, 2d6d233b |
| SELFDESTRUCT retention, transfers and beneficiary costs | 3b08736c, 34817436, 063c24fe, 2d6d233b |
| Transient reset, simulation, nested ownership and static protection | 98bfc196, c4674582 |

The C ABI tests compare Shanghai, Cancun, Prague and Osaka for seven
opcode gates, 128 calldata and execution-cost combinations, 96 destruction
scenarios and four constructor destructions. They exercise every possible
CLZ result with generated low bits, reuse handles for 96 transient-storage
transactions interleaved with simulations and test 128 nested transient
writes. The CLI runs Cancun and Osaka, including repeated CLZ and TSTORE
workloads. Specific JIT tiers and direct base-database transient seeding
are outside this suite.

Run `python3 -B scripts/opcodes/prove_forks.py`. It checks default activation
thresholds extracted from the ABI and both Zig tables, a 256-bit CLZ scan,
the Prague floor after refund, SELFDESTRUCT retention and transient visibility.
The models assume standard prices, the stated meaning of CLZ, snapshot
isolation and default configuration. Applying the floor before Prague or
retaining a newly created contract on self-destruction must yield a witness.

## Benchmark ABI

| Behavior | Historical changes |
| --- | --- |
| Transaction admission flag, aligned block info and result layout | be8067f3, d3e01dd0, 8b887960, ce582742 |
| Python runner account setup and native execution | ea728c03 |

The Python and Rust CLI bindings previously stopped at input_len. Main's
LP64 TxParamsFFI also reads disable_balance_check at offset 224. Both
runners now pass a 232-byte structure with the flag explicitly false.
Python's mock test varies 38 input buffers. Rust checks the trailing offset
and size at compile time. The integration check submits eight seeded
transactions to both executables, alternating RETURN and REVERT. It checks
bytes by digest, exact gas, status and repeated measurements. Compare timing
only on equivalent machines and profiles.

```sh
python3 -B bench/cli-suite/runners/guillotine-python/test_cli.py -v
cargo build --locked --manifest-path bench/cli-suite/runners/guillotine-rs/Cargo.toml --target-dir target
python3 -B scripts/opcodes/check_runners.py target/debug/guillotine-rs-cli
python3 -B scripts/opcodes/prove_abi.py
```

The proof compares each field's width and byte positions in the Python
ctypes layouts and parsed Rust repr(C) declarations to Zig extern structs.
The model assumes LP64 natural alignment, byte-sized bools and 8-byte
pointers, usize and u64. The old 224-byte transaction must produce a
counterexample. These are field-layout claims, excluding pointer contents,
marshalling semantics and compiler behavior.

## Receipts, logs and tracing

| Behavior | Historical changes |
| --- | --- |
| C handle identity, error reporting, database isolation and teardown | a1fdf331, 7cec9954, b02662d9, 44c23189, 7aa2b26b |
| LOG0 through LOG4, allocation lifetime and rollback | d68a1c6b, 26e8a225, 03bedd00, 7a49eb6d, 82ec9da1, c4674582 |
| Instruction stepping, gas, tracing and stack order | 3f3ab122, b097f14c, 692ae42d, 8b887960, 1138255c |

For 96 generated programs the SDK tests retain four results on each handle
across code replacement and later executions, via both call and execute_tx.
They inspect every topic and data byte and release each result separately.
Nested calls bracket child logs with two parent events, including static
protection and reverts at either depth. The CLI repeats 100-event batches.
Tests cover 72 overlapping handle lifetimes, all 250 invalid call tags and
96 instruction traces with independent PCs, stack values, gas and output.
Use a memory checker separately to detect leaks.

Run `python3 -B scripts/opcodes/prove_receipts.py` and the ABI proof. They
check LogEntry layout, the call tag mapping, one handle allocation induction
step, the LOG topic window, fast range checks and disjoint rollback tails.
They assume serialized handle issuance, valid memory and correct snapshot
markers. Removing the exhaustion or empty-range checks produces a witness.
Trace formatting and allocation lifetime are tested by execution only.

## Memory, program and account inspection

| Behavior | Historical changes |
| --- | --- |
| Wide PUSH with MSTORE, MSTORE8 and MLOAD, bounds and growth | 59d02c53, 519f0570, 436e3a51, 6dcbe536, 52c23a8d, 214937e6 |
| PC metadata, gas, calldata and opcode results | 23f918c5, 5620c39f, 8040034e |
| Missing account, empty code, external views and warm hash cost | 980272c0, 7542d2e5, abe56654 |

The memory tests return the entire working region and seven observations
including live gas and PC. They vary write width, address, overlap, folding
opportunities and calldata tails for 256 inputs with seed 0x59D02C53.
Another 192 tests vary account state and EXTCODECOPY arguments with seed
0x980272C0. The CLI repeats 256-write batches, and times 128 hash lookups
per batch for six states including a missing account and 24 KiB of code.
The hash expectations are fixed outputs of Foundry's `cast keccak`. These
cases do not require a particular optimizer, JIT tier or delegated account.

Run `python3 -B scripts/opcodes/prove_inspection.py`. Z3 checks memory
bounds, big-endian MSTORE8 positions, word alignment, calldata partition,
the signed GAS clamp and ordinary account classification. It treats hashes
as opaque values and assumes the big-endian helpers honor their interface.
Truncating a wide offset or confusing absent and empty-code accounts must
yield a counterexample.

## Bytecode ownership and destinations

| Behavior | Historical changes |
| --- | --- |
| Bytecode and dispatch diagnostics, jump locations and wide PCs | 7cec9954, 40683f91, 9b6749a9, 7c1987b7 |
| Cached views, static and dynamic destinations, bounds and offsets | 7fe23c15, ce4b9d84, 1bf0556f, 2ede1227, 43719b95, 27bb583a, d873e5ca, 8ef3a3ee, 5691a55f, 23f918c5 |

The tests overwrite 192 source buffers after bytecode creation and read
back bounded copies. They compare disassembly positions with dispatch
output, check truncation and terminators, and disassemble a PC above
65535. The interpreter executes 1088 generated branches on reused handles
and 64 static branches spanning every PUSH width. The CLI dispatches into
a 24576-byte contract at known instruction boundaries and rejects jumps
to embedded 0x5b bytes. Executing these paths exercises cleanup without
measuring leaks or requiring a particular dispatch implementation.

Run `python3 -B scripts/opcodes/prove_bytecode.py`. The model checks bounded
copy and terminator arithmetic, wide PCs, narrowing after a guard and PUSH
boundary progress. It assumes correct lookup of recorded entries, owned
source storage and a representable output length plus terminator. A missing
terminator reserve or a 16-bit printable PC must give counterexamples.

## Transaction admission and payment

| Behavior | Historical changes |
| --- | --- |
| Intrinsic cost, sender checks, fee caps and upfront math | 0ee3560a, 3053295a, 40683f91, d3e01dd0, be8067f3, 5e9a1a9b |
| Plain transfer, fee settlement, replay and revert | d51bf421, 3adee5e5, f9ae09b7, d8659c69 |

The native transaction tests compare balance changes, nonce, charged gas,
miner tip and output on plain transfers, successful calls and reverts.
They retry each exact nonce and exercise 15 fixed fee boundaries and 192
generated envelopes (seed 0xD51BF421). The CLI checks repeated fee-field
reads and an upfront value overflow. Use a fresh build. Version 0.1.1
accepts transactions on the overflowing cap product, overflowing upfront
sum and underpriced legacy paths, including the CLI overflow case.

Run `python3 -B scripts/opcodes/prove_admission.py`. The solver extracts
the checked product and addition in the cap path of tx_runner.zig. It
checks representability, cap reservation, effective price, refund and
burn arithmetic, and replay exclusion under an exact nonce. The claims
assume the default balance checks, distinct payer and beneficiary, valid
execution gas and no blob charges. Replacing the checked calculations
with wrapping math or omitting the legacy floor yields counterexamples.

## Access lists and failed calls

| Exercised behavior | Historical changes |
| --- | --- |
| Returned storage and address sets, including reverted reads | a4209ffe, ff2f50dc, 0cf0d2f4 |
| SELFDESTRUCT records across Shanghai and Cancun | a8213aad, 34817436 |
| Full-width CALL memory ranges and failed transfers | 9637eb56, 5620c39f, 401baaf1, 066298e1 |

Run the discovery command above with `-p test_access.py`. The native
cases compare the exact access sets and destruction records with the
prewarmed and committed entries. Generated repeated reads check both
deduplication and gas. CLI replays check execution and gas, since the
CLI does not expose access records. A failed value transfer must leave
both balances unchanged while returning the unused stipend and gas.

Run `python3 -B scripts/opcodes/prove_access.py` and
`python3 -B scripts/opcodes/prove_abi.py`. The arithmetic models check
range admission, access fees, failed value transfer costs, rollback
lengths, and byte offsets in the C records. The rollback model assumes
a valid ordered checkpoint, unchanged prefixes on pop and shrink, and
a 64-bit host. It excludes allocator, hash-table and cache correctness.
Its deliberate stale checkpoint and premature range check variants
have counterexamples. Separate tests check the returned data.

## Frontier through Osaka storage pricing

| Exercised behavior | Historical changes |
| --- | --- |
| Fork-specific read and dirty-write prices, refund reversals and caps | 1d026b7e, 3a2712f4, c81ae52b, 22c29e7f, 5355ee17, 758bbb93 |
| EVMC storage status and warm fast path | 26535097, 765c83fd |
| Shift activation and pre-Berlin schedule | c08b17f5, 0daafcc6 |

`check_legacy.zig` imports the production gas module and Voltaire's fork
identifiers directly. It compares general, in-place and EVMC prices to an
independent per-slot credit calculation on all 64 triples of four words,
both cold and warm. Two words have identical low 64 bits. Each fork also
runs 512 seeded sequences of 16 writes with refund and settlement checks.

```sh
zig build-exe -OReleaseSafe -fstrip -femit-bin="${TMPDIR:-/tmp}/check-legacy" \
  --dep gas --dep voltaire -Mroot=scripts/opcodes/check_legacy.zig \
  --dep voltaire -Mgas=src/frame/fork_gas.zig \
  -Mvoltaire=lib/voltaire/src/primitives/hardfork.zig
"${TMPDIR:-/tmp}/check-legacy"
zig build test-opcodes -Dopcode-suite=forks
python3 -B scripts/opcodes/prove_legacy.py
```

The interpreter suite runs read, clear, read and restore transactions
on seven forks with an optional second clear. It checks gas, refund
counter and persisted storage. The solver extracts the client mapping
of all nine EVMC status codes. On the model for each schedule it proves
that the representative words give the same price and signed refund as
any original, current and new words of that status. It also checks an
inductive lower bound on refund credit. It assumes the host reports the
correct status, slot identity and access warmth. This check stops before
Amsterdam's separate state gas reservoir.

## Simulation and ephemeral account views

| Exercised behavior | Historical changes |
| --- | --- |
| Repeated simulations, fresh balances, existence, nonce and code | 39c0a3b3, 3ea19da8, ea856163, 2256cb04 |
| Nested views, deletion markers and spill from the inline account | 8b887960, 94c3bdde |

Run discovery with `-p test_overlay.py`, then `zig build test-integration`
and `python3 -B scripts/opcodes/prove_overlay.py`. Payments and factory
deployments compare repeated simulated results, the unchanged base state
and a subsequent committed call. Separate CLI workloads check committed
execution. A subprocess runs 96 traced simulations with a timeout.
The timing sample reports creation batch costs, with no cross-host
threshold. The database tests exercise deletion and spill, nesting and
discarding multiple code entries under the test allocator.

The model proves account presence, field selection and last-write
precedence assuming a valid map, cache and snapshot layer. It checks
source patterns for disposal order. It does not prove allocator safety,
iterator validity, or termination of execution.

## Historical block hashes and transaction blobs

| Exercised behavior | Historical changes |
| --- | --- |
| Ancestor window, setter ownership and block replacement | c1afcfa0, 758bbb93, 8b887960 |
| Transaction-local blob hashes, admission limits and fees | 6c913fdd, 5e9a1a9b, 8b887960 |

Run discovery with `-p test_history.py` against a fresh build. The CLI
checks empty history and blob context. The SDK exercises sparse history
growth, rejecting invalid updates without clearing prior hashes, the
256-block window, block replacement, hash ownership and indices wider
than 64 bits. Type 3 and type 2 transactions share a handle to catch
leaked blob hashes. Negative cases assert the sender, nonce and fees
remain unchanged. Version 0.1.1 lacks the new context setters.

Run `python3 -B scripts/opcodes/prove_history.py`. The solver checks
lookup and update bounds, index conversions, gas reservation and the
initial Cancun, Prague and Osaka count limits. It assumes the standard
fork gates and valid allocations. The reservation claim covers zero
value transfers and relies on a separately computed execution reserve.
It does not model the blob contents, execution or memory ownership.

## Snapshot exhaustion and journal rollback

| Exercised behavior | Historical changes |
| --- | --- |
| Snapshot exhaustion, monotonic IDs, rollback and index rebuild | 085905fa, 9a7447d1, 765c83fd |

Run `zig build test-integration` and `python3 -B scripts/opcodes/prove_journal.py`.
The journal regression seeds the last sixteen available IDs in the
production u64 counter. For 96 generated programs with 128 writes each,
a linear reference filter checks every threshold, including repeated
exhaustion, interleaved writes and the eight-slot spill boundary.
A pre-funded frame must report exhaustion as a host failure, consume
no snapshot and leave both depth and storage untouched.

The model checks monotonic allocation, prefix-maximum induction, stable
write cursors and first-entry retention on tail truncation. It checks
source patterns for snapshot failure propagation. It assumes correct
map operations, no direct writes to the internal entry list and a reset
only between transactions. It does not model allocation failure.

## Balance aliases, fee overflow and contract tracking

| Exercised behavior | Historical changes |
| --- | --- |
| Self-transfer and coincident sender, recipient and fee beneficiary | 33cd1bda, e377c2a4, 1138255c, dca0965d, 3adee5e5 |
| Cleanup of creation and destruction tables, repeated recipients and rollback | 640d9653, 8b887960, 34817436 |

Run discovery with `-p test_transfers.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_transfers.py`. The five address
partitions check the fee, tip, burn, nonce and transferred amount. CLI
workloads observe balance and gas during a write and either return or
revert. Version 0.1.1 incorrectly accepts all four beneficiary credit
overflow cases. Use a new SDK build to exercise the rejection and retry.
The direct database test checks the optimized plain-transfer path outside
the SDK's outer snapshot. The EVM integration test deinitializes populated
creation and destruction maps with an allocator that reports leaks.

The models compare coalesced deltas against sequential debit and credit,
check the combined credit bound, and model ordered checkpoint truncation
and recipient restoration. They assume valid inputs and distinct map
entries for distinct addresses. Cleanup calls are checked structurally.
Allocation safety, pointer lifetime and database rollback remain outside
the proofs.

## Dispatch reuse and handle serialization

| Exercised behavior | Historical changes |
| --- | --- |
| Cached code replacement, pinned parent, eviction and bitmap reuse | 35d0fe09, db9008b1, 9a7447d1, 1138255c |
| Concurrent independent and shared SDK handles | 40683f91 |

Run discovery with `-p test_dispatch.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_dispatch.py`. The Zig test compares
a packed slot bitmap to a linear list on every update. Generated native
programs and CLI runs issue four passes of shuffled STATICCALLs to up to
288 distinct children. Each child returns a unique word, with exact
output and gas checks. CLI samples report time per transaction without
a machine-specific gate. A bounded subprocess uses four workers to
increment one shared slot and replace code independently on private VMs.

The models check slot updates, partial words, child pin accounting and
distinct increment results under serialization. They assume correctly
derived code keys, balanced acquisition and release, working mutexes and
a serialized state update per completed call. The proof does not establish
thread scheduling, eviction policy, hit rates or interpreter termination.

## Memory expansion charges

| Exercised behavior | Historical changes |
| --- | --- |
| MSTORE and MSTORE8 expansion charges, word rounding and reuse | 436e3a51, 7dd9469c, 070fd3fa, b4505220, 39389a89 |

Run discovery with `-p test_expansion.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_expansion.py`. The Zig test checks
flat and indirect memory through 128 resets per layout, including failed
growth. Generated SDK workloads return the GAS delta and MSIZE before
constructing their output. Single stores run at exact and one-short gas
budgets. CLI timings compare growing and reusing the same memory span.

The model checks word rounding, monotonicity and order independence for
two requests within the default aligned memory limit. A constant charge
mutation must produce a counterexample. This assumes successful growth
and exact integer arithmetic within the model bounds. These checks cover
the current counterparts of issue #707. The old C memory API is gone.

## State dumps and trace endings

| Exercised behavior | Historical changes |
| --- | --- |
| Quiet account and storage dumps, nonzero slots, CLI diagnostics | 6381fdd7, 8ecdf1a3, 562123fc, 1c8d34ee, bf5d0de6 |
| Terminal trace PCs, implicit stop, first block gas and JSON stacks | 2f673899, d2ac7202, 4b7f6991, d3823a49, c3e523e7 |

Run discovery with `-p test_observations.py` and run
`python3 -B scripts/opcodes/prove_observations.py`. A subprocess saves
two SDK state dumps up to 256 slots each. It checks the retained bytes
after changes and VM shutdown and requires empty output streams. The
CLI emits one receipt without diagnostics for twelve timed workloads.
Trace checks cover all PUSH widths, explicit and implicit stops and a
jump to the last byte. An implicit stop must add no synthetic trace step.

The model checks straight-line cursor progression, static gas accounting
and nonzero slot serialization, assuming valid widths, funded execution,
correct big-endian conversion and unique keys in an existing account.
Logger checks are structural. The model excludes I/O, allocation lifetime
and whole-tracer semantics. The original #541 reproducer is unknown.

## Conditional branch fusion

| Exercised behavior | Historical changes |
| --- | --- |
| ISZERO and comparison branches, optional inversion and DUP depth | 0cdb1164, eb8335f8, 9d8a1369 |
| Static JUMPI targets, wide immediates and disabled fusion | 8f921e28, 5364b3b9, e291997f |

Run discovery with `-p test_branch_fusion.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_branch_fusion.py`. The decoder
test checks 33 PUSH widths including zero, all DUP depths, every proper
prefix and disabled patterns. The native fixtures compare 294 pairs of
programs, inserting a one-gas JUMPDEST between predicate and target to
break the pattern. They expose the selected branch and all retained
stack words. The CLI compares up to 512 alternating branches with and
without that extra instruction.

The model derives six comparison routes from the current handler and
checks four-limb equality and borrow propagation against 256-bit branch
conditions. It also checks the complete immediate bound and DUP1 zero
test. The proof assumes correct operand supply, widths, and destination
metadata. The SDK tests exercise bytecode semantics without requiring a
specific execution tier. The Zig test directly invokes the current
fusion recognizer, which replaces the implementation discussed in #712.

## Exceptional halts and empty reverts

| Exercised behavior | Historical changes |
| --- | --- |
| Jump and call stack requirements, including zero-cost terminal opcodes | c0ca0c65, 846268bb, 6f02b479, 92ad65d0 |
| Exceptional status, undefined instructions and returned gas | 7906b507, bc24d3ff, d26fa2f5 |

Run discovery with `-p test_exceptional_halts.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_exceptional.py`. The Zig cases
inspect the halt reason and distinguish a zero-gas REVERT. Native tests
inspect every insufficient entry height for 19 instructions, then run
three child calls under each CALL variant with generated gas budgets.
The caller retains its output window and all child statuses and return
lengths. The CLI tests time up to 96 consecutive failed calls.

The model reads the frame error switch, EVMC status selector and numeric
enum. It compares the ten frame errors with the EVMC v12 codes and checks
the gas and refund rules for the ordinary path without a status override.
The nested gas relation assumes the requested gas was forwarded in full.
The proof starts at classification and excludes interpreter execution.

## Block-start updates and ring expiry

| Exercised behavior | Historical changes |
| --- | --- |
| Beacon roots, parent history and atomic block updates | 8b887960, 12af4074, c6e6f4f6 |

Run discovery with `-p test_block_prologue.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_block_prologue.py`. The Zig case
calls `beginBlock` with a working beacon contract and a noncanonical
history contract. It checks the error, both contracts' preexisting slots,
the enclosing snapshot, a successful retry and 64 ring replacements.
The 480 generated SDK reads and ten timed CLI queries run deployment
bytecode on prepared storage. They check stale timestamps, malformed
input, future blocks, window endpoints and the Osaka calldata floor.

The model checks disjoint root slots, unique live history slots and
expiry, and that unwinding to a pre-update mark covers both updates.
It assumes a correct undo entry per write and LIFO restoration. It does
not prove the storage backend or contract execution. The current
`beginBlock` path replaces the initialization behavior in #711.
Validator deposits and withdrawals are handled separately.

## Workloads from disabled tests

| Exercised behavior | Historical changes |
| --- | --- |
| EIP-2929 repeated SLOAD and warm dirty SSTORE | 92947756, ff2f50dc, 435772fb |
| Retrieving a created contract's runtime code | 8229a2e0 |

Run discovery with `-p test_recovered.py` and run
`python3 -B scripts/opcodes/prove_recovered.py`. These cases recover
the workload inputs disabled in 92947756 and 8229a2e0. The read case
uses the same five keys twice followed by a fresh key. The write case
verifies two final values and exact gas. The original constructor test
labeled 0x52 as MSTORE8. This version uses 0x53 to write one byte at
a time. It deploys with CREATE and CREATE2 and reads the complete
runtime back through EXTCODECOPY. The SDK and CLI run the Cancun
schedule. No historical interpreter is required.

The model checks the read and write gas totals assuming distinct
untouched slots and nonzero writes, plus byte offsets across the
constructor and copy ranges. It assumes valid memory and successful
deployment. See also the access, state and creation models. These cases
address selected skipped tests in #696. They do not inventory all skips.

## PUSH iteration and SnailTracer jumps

| Exercised behavior | Historical changes |
| --- | --- |
| Bitmap ranges, iterator PCs and zero-filled PUSH suffixes | cd13efc5, 0a1f6de5, 435772fb |
| PUSH32 of negative eight followed by SDIV and PC | b4c70b06, d10bbb00 |
| SnailTracer deployment, runtime variants and PC 0x2e0 | 59ff444b, 26f0d4c9, 5b71a67b |

Run discovery with `-p test_iteration.py`, `zig build test-integration`
and `python3 -B scripts/opcodes/prove_iteration.py`. The Zig test uses
the unfused iterator on empty code and all 560 combinations of PUSH
width and available suffix size. It checks counts, instruction offsets,
jump destinations, immediate values and repeated end-of-code reads.
It exercises current analysis APIs for #477. The old optional instruction
array and EVM constructor no longer exist.

The SDK runs the original SnailTracer constructor and compares the
complete output with its deployed fixture. For jumps it replaces the
first two PUSH1 instructions with an equally long jump sequence. Positive
cases return the PC just beyond the destination. Negative cases retain
the full suffix and must consume the transaction gas. The tests run
both deployed and metadata-free fixtures, without assuming the engine
strips metadata. The CLI repeats selected jumps and SDIV sequences. The
SDIV tests expose both operand orders and check PC after all operations.

Z3 checks one unfused PUSH step over integer indices, assuming the code
fits the PC type and the initial offset starts an instruction. It compares
the analyzed range against iterator advancement and next-PC lookup. A
separate model checks byte positions in the slow zero-padding path. These
claims exclude fast loads, the Solidity program and the dispatcher.

## Empty calls and benchmark receipts

| Exercised behavior | Historical changes |
| --- | --- |
| Empty child success, gas preservation and return buffer replacement | 37d601f5, 41c8d015, e6fb6ff1 |
| ContractCalls storage, benchmark gas and output digests | 13be02fd, 792a8561, 8a915291, 15b9cf82 |

Run discovery with `-p test_benchmark_host.py` and
`python3 -B scripts/opcodes/prove_benchmark_host.py`. The old
`TestHost.inner_call` from #840 is gone. The new checks send CALL,
CALLCODE, DELEGATECALL and STATICCALL to an empty account after a
nonempty identity call. The caller must get success, no return data,
unchanged output memory and the entire forwarded amount back.

The SDK runs ContractCalls with generated initial storage. A simulation
and two transactions distinguish committed child writes from discarded
ones. The CLI checks each Rust suite workload against its recorded gas
and output digest, including ERC20, SnailTracer and recursive workloads.
Timings check the normalization of internal runs. The suite uses no
fixed machine-speed threshold and does not test the retired JS runner.

The models assume successful dispatch, distinct parent and target
addresses, a clean target slot and successful child calls. They check
empty-call gas and copy lengths, warm SSTORE gas deltas from the recorded
baseline, and readback arithmetic after simulation or commit. They do
not verify the benchmark contracts or independently derive the baseline.

## Traced comparisons

| Exercised behavior | Historical changes |
| --- | --- |
| EQ trace at end of code and behind a jump | 978ec5f9, 46dff645 |
| LT, GT, SLT and SGT operand order, then ISZERO | 6afa4653, ad05967d, 9c5a303a, 4699839e |

Run discovery with `-p test_comparison_traces.py` and run
`python3 -B scripts/opcodes/prove_comparison_traces.py`. The test enables
tracing on all four cases disabled in 978ec5f9. The direct pairs are 5/5
and 5/10. The pairs behind a JUMP to offset 69 are 100/100 and 100/99.
Each original program ends on EQ. Appending STOP exposes the resulting
stack. Generated traces compare stack, opcode, PC, cost and gas before
each instruction. The CLI returns the flag in a 32-byte word.

The model checks 256-bit equality against zero XOR and signed comparisons
against unsigned order with the sign bit flipped. Source checks connect
the formulas to stack reads and tracer projections. They assume the trace
receives the actual stack in top-first order. They do not establish
capture, serialization or allocation correctness.

Folded constants also trace SHL and SHR. The model checks the 8-bit count and
the zero result for counts of 256 or more against full-width shifts, and pins
the operand reads in both handlers. Removing the guard gives a counterexample.
