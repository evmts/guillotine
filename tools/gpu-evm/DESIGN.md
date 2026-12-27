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
                                      commit   check counters, write final values and reduce fees
read counters, receipts <------------ one command buffer, one wait
conflicts? merge groups, new round
credit fees to the coinbase
```

### Native transfers

For an unsplit batch with empty calldata and no access lists the scheduler can submit
two Metal kernels. The interpreter tier counts these commits in `Stats.native_transfers`.

1. `xfer_prepare` checks fees, gas, nonce, sender funds and code at both endpoints. A
   repeated sender mark in the same epoch rejects the fast path. One thread owns
   each new recipient's pending entry and initializes its account in reserved space.
2. After a barrier, `xfer_commit` publishes new IDs, applies nonces and balance deltas,
   and writes receipts and fee totals. A sole writer can update a balance directly.
   Contended balances use atomic limb operations. Self-transfers pay only gas.
   A zero-value payment to an absent address creates no account.

If any transaction fails eligibility, commit does no work. The host removes pending
entries and rebuilds the full schedule with sender grouping. This also handles a
sender that depends on an earlier payment. Table exhaustion follows the normal
repair path. The fast path needs one pair and one index per transaction.

### General settlement

The claim pass marks existing records, reserves IDs and initializes new keys.
The mark pass publishes the new keys and marks their cells. After conflict checking,
each commit thread checks counters before writing state. Each group of 256 threads
also reduces gas, fees, steps and receipt sizes. Single-part batches use those offsets
when decoding receipts. Split batches use a separate sizing pass because the device
retains only the last part's totals.

### Contract compilation

`engine_jit.Manager` tracks calls with calldata per code ID. With promotion enabled,
the interpreter tier considers compilation after 128 calls to one code ID or 256
calls in total. If the proposed unit exceeds 8 KiB of unique EVM bytecode, automatic
promotion stops and existing compiled units remain valid. This heuristic limits
exposure to synchronous compilation. In a mixed swap workload the uncapped Metal
compile took over eleven minutes before the run was stopped. Small programs can
also compile slowly. Explicit compiled mode bypasses the size heuristic and
attempts compilation on the first eligible batch. Only an
idle queue permits changes to code records. The compiler caches Metal pipelines by
code and selectors. Standalone contracts can specialize on observed selectors. A
selector miss can replay through the interpreter and trigger a full compile at the
next idle boundary. Units with external calls omit
selector filtering. When a call returns, a resumed block can appear before its
caller in the generated source. `Printer.layoutSaved` therefore assigns the offsets
of all live reloads before either side emits a stack access. Each resumed block
packs eight-word values first, followed by two-word and one-word values.

The regression tests check that the emitted save and reload agree, then run a
loop and sequential calls with different return statuses on Metal. The engine
differential suite includes seed 6002. JIT seeds 2 and 3 check return data and
logs for nested calls.

`engine_rounds.countTiers` counts the final execution of each group. Replay work does
not add another committed transaction. Compilation is synchronous and may dominate
cold latency. Transfer benchmarks exclude warmups. The search benchmark reloads
state and resets promotion counters per snapshot but can reuse cached units.

The local [SMT checks](verify/smt/settle.py) run with
`python3 -B tools/gpu-evm/verify/smt/settle.py`. They check subtraction and borrow
at each 32-bit limb, the single-writer condition after the transfer barrier, and
tier accounting over a partition of the committed range. They assume atomic
operations are linearizable, epoch marks are visible after the barrier and groups
are disjoint. Metal execution and the compiler are tested against the serial
reference separately.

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
   read 0 instead of 1. `tests/acceptance_order.zig` covers this write-read-write case.
3. Two groups conflict when one writes a location that the other observes or writes.
   The host merges conflicting groups (union-find), keeps block order inside each group and
   runs the merged groups again. Groups that did not conflict keep their results, and their
   records take part in the next check.
4. The batch commits only when no records conflict, no transaction is unsupported, no group
   needs a retry and the coinbase rule holds. Otherwise the state tables stay unchanged.
   Then no group observed or wrote a location that another group wrote at any transaction
   boundary, so running the groups in parallel equals running all transactions in order.
5. Coinbase rule: the fee credit is commutative, so the host adds the sum of fees after the
   commit. A transaction that observes the coinbase account (as sender, BALANCE, SELFBALANCE,
   EXTCODEHASH, a value transfer out of it, an emptiness check) sets GE_RC_COINBASE in its receipt
   and counts in GE_CT_COINBASE. It must see the fees of all earlier transactions, so the host
   splits the batch there: the part before it commits together with its fees, the transaction runs
   alone with GE_PF_SERIAL, where the coinbase is an ordinary account credited after every
   transaction, and the part after it runs in parallel again. The split point is the smallest
   marked index of a round without conflicts, because a mark set on stale state may be wrong
   (the argument of rule 7). A refusal in a later part undoes the parts already committed, so a
   refused batch leaves the state untouched. A blind credit to the coinbase (rule 10) commutes
   with the fees and is not an observation.

   A nonzero transaction fee also marks the coinbase when its base balance is at least
   `2^255`, even when no opcode accesses that account. Deferred fees otherwise have no
   record and could overflow only after commit. The native transfer eligibility pass checks
   this beneficiary on the device and falls back to the interpreter for a high balance.
   Serial replay checks each fee after the transaction's debits/refunds, refusing an overflow
   with `unsupported_tx`, detail `0x100`; earlier parts are undone. It neither rejects all
   high balances nor relies on a sum-of-balances limit. Below the threshold, bounded blind
   credits and fees cannot overflow; the bounds and assumptions are in
   [the local fee model](verify/smt/fees.md). No fee is paid both by serial execution and by
   the host. The new fee-only mark does not change warm account state.

   A continuously replenished queue can defer fees across arbitrarily many batches.
   Once deferred fees reach `2^192`, the engine allows outstanding command buffers to
   finish before launching additional batches. At most four outstanding flights can
   add less than `2^179` each. This keeps the total below `2^193`. Callers keep
   submitting and finishing batches in the same order.
6. An invalid transaction (GE_ST_INVALID_FIRST..) changes nothing, pays nothing and the batch
   continues, as in a sequential executor that skips it.
7. An unsupported transaction (GE_ST_UNSUPPORTED_FIRST..) makes the engine refuse the batch.
   Nothing is applied and the caller learns the transaction index and the reason. The refusal must
   be true for sequential execution, not only for a speculative run on stale state. So a group that
   ends with an unsupported transaction still emits its Access records (written flags only for its
   completed transactions). If any live groups conflict they are merged and run again, also when
   the unsupported group is not one of them. The engine refuses only after a round without any
   conflict in which every live group has records, and names the smallest unsupported transaction
   index.

   Two details matter. A clean unsupported group is not enough: with a = b = 0, tx0: a := 1,
   tx1: if a = 1 then b := 1, tx2: if b = 0 then unsupported, the first round only reports the pair
   (tx0, tx1), yet tx2 is fine once b = 1. And only the smallest index is certain, because a group
   stops at its fault and nobody knows what its later transactions would have written.
8. Lane limits are not semantics. A group that hits one (GE_ST_RETRY_FIRST..) runs again on the
   GPU in a larger lane class. If the largest class is too small the batch is refused.
9. Nothing falls back to the CPU. Every reported result names the tier that produced it.

10. Blind credits: most value transfers add to a balance that the group never reads: payments to
    an exchange, deposits into WETH, payable contracts. As ordinary writes they would serialize the
    whole batch. A credit to an account whose balance and nonce the group has not observed is kept
    as a sum in the overlay and recorded with GE_ACC_ADD instead of GE_ACC_WRITE.
    - Two blind credits to the same account do not conflict. A blind credit conflicts with every
      group that observes or writes the account's balance or nonce.
    - As soon as the group observes the balance (BALANCE, debit, nonce, emptiness) the sum is merged
      into the observed value and the ordinary rules apply, with the sticky written flag when an
      earlier transaction of the group had already credited the account.
    - One record per group and account is either ADD or ordinary, never both. After the merge the
      record is ordinary and has the written flag when any transaction of the group credited the
      account, unless that credit was undone inside its own transaction.
    - The sum counts only credits that survived their call frame and transaction. A sum of zero is
      not recorded.
    - The new-account charge of CALL needs emptiness. An account with code is not empty, so a callee
      with code needs no balance observation.
    - The sum cannot overflow: a credit is blind only when the base balance is below 2^255 and the
      group's sum stays below 2^224. Otherwise it is an ordinary observed write.
    - commit adds the sums with one atomic addition per limb and carries the overflow bit into the
      next limb. Addition is linear, so concurrent carries give the exact 256-bit sum.

    Implement this after the first complete version of a component works, but leave room for it.

11. Sufficient balances: a sender pays for gas and value, a contract pays out. Both only ask "is the
    balance at least X?". Credits of other groups can only make the balance larger, so a comparison
    that is true on the base state stays true in block order. A group that learned nothing else about
    a balance does not depend on foreign credits.
    - `acct_covers` answers the comparison. When it is true it marks GE_ACC_SPEND, when it is false
      it marks GE_ACC_BAL, because a foreign credit could turn the answer around. Reading or changing
      the nonce also marks GE_ACC_SPEND. BALANCE, SELFBALANCE and emptiness checks mark GE_ACC_BAL.
    - The record of an account that is marked with SPEND and not with BAL has GE_ACC_SPEND instead of
      GE_ACC_BAL and GE_ACC_WRITE. `value` is the change of the balance modulo 2^256 (final minus
      base), key.l[0..1] is the final nonce. commit stores the nonce and adds the change with the
      atomic addition of rule 10. The group's own credits to the account are part of the change.
    - SPEND counts as a write of the balance and the nonce even when nothing changed. It conflicts
      with SPEND, WRITE and BAL of other groups, and not with ADD. In the cells: SPEND exchanges BAL
      like a writer, does not store SEEN, and compares nothing else.
    - A record is SPEND only while the base balance and the balance after each credit of the group are
      below 2^255. A credit that reaches 2^255 marks GE_ACC_BAL. Checking only the final balance is not
      enough: every credit also asks "does the sum fit in 256 bits", and a foreign credit could turn
      that answer around in the middle of the group.
    - The coinbase rule needs an exact observation. A coinbase that only sends (SPEND) commutes with
      the fees, so the payment of a block builder does not split the batch.
    - Money that the group itself has added to an account before may be spent without a mark. The record is
      then ADD with the net sum. A sum of zero is recorded when some transaction boundary saw another balance.
    Consequence: plain transfers between any accounts conflict only when they have the same sender,
    or when a sender needs money that it receives in the same batch. The scheduler groups by sender.
12. Accounts do not become empty: the gas of a CALL with value, of SELFDESTRUCT and the result of
    EXTCODEHASH depend on whether an account is empty. After Cancun an account that is not empty stays so,
    whatever other groups do: credits add, a sender's nonce goes up, code stays. The only exception is an
    address that held a balance and is created and destroyed within one transaction (EIP-6780).
    - `acct_empty` marks GE_ACC_CODE. Only when the answer is "empty" it marks GE_ACC_BAL too.
    - The deletion of an account that was not empty when the transaction began marks GE_ACC_CODE_WRITE, also
      when the code is the same before and after. That is how the observers of rule 12 see it.
    Consequence: a contract that pays an existing account, above all the coinbase, credits it blindly.
13. Several payers: a WETH withdrawal or a swap that ends in ether debits the balance of a contract. A
    group that did not touch the nonce of the account, only asked "is the balance at least X?" and always
    got a yes relies on a part of the base balance:
    need = the largest X - (balance the group saw - base balance) over its questions, at least 0.
    Other groups take away at most the sum of their needs at any moment and credits only help, so every
    yes holds in block order when the needs of all live groups together are at most the base balance.
    - Questions of one group add up through "the balance the group saw": after it has taken 40, a question
      about 40 more needs 80. The difference to the base balance may be negative, so it must not wrap.
    - The account must have code, which the question marks with GE_ACC_CODE. Without code it could become empty
      (rule 12), and it pays only as a sender or while it is created, which touches the nonce. Otherwise SPEND.
    - The record has GE_ACC_PAY instead of GE_ACC_SPEND: `value` is the change, the nonce stays, key.l[3]
      is the share and key.l[4] the budget: with k = max(bits(base) - 24, 0) the budget is base >> k and the
      share is need >> k, plus 1 when that cut off bits. Questions of rolled back frames and of a
      transaction that stopped count too. Only for a base balance below 2^96; otherwise SPEND.
    - A table that is empty at the start of every round adds the shares of an account. The account is
      over budget when a second or later share makes the sum larger than the budget; one payer alone never
      is, because its answers were true on the base state. Over budget all payers conflict with each other.
      An account that finds no place in the table treats its payers like SPEND.
    - PAY conflicts with SPEND, WRITE and BAL of other groups, not with ADD.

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
5. Blind credits: many groups pay one account in one round without a conflict; one more group that
   reads that balance is ordered correctly; a credit to an absent account; carries across all limbs.
6. A transaction that is unsupported only on stale state does not make the engine refuse the batch,
   including the case of rule 7 where the conflict is between two other groups. A true refusal names
   the smallest unsupported index.
7. Sufficient balances: a ring of transfers in which every account sends and receives runs in one round
   without a conflict; a sender that needs the money it receives earlier in the batch gets the result of
   block order; the same account is spent from in one group and read with BALANCE in another; a coinbase
   that sends does not split the batch.
8. Emptiness: many contracts pay one existing account without code in one round without a conflict; the same
   with an account that is absent, where only the first payment costs 25,000 gas more; payments to the coinbase
   do not split the batch when it exists; an address with a balance is created and destroyed in one group
   while another group pays it.
9. Several payers: many withdrawals from one contract in one round; together more than the balance, so that
   block order decides which one fails; deposits and withdrawals of the same group with an empty contract; a
   BALANCE reader between two withdrawals; more paying contracts than the table of rule 13 has places; a group
   that withdraws twice; a balance of more than 24 bits that is one wei short; a withdrawal that rolls back.

## Transaction rules

Fork rules: Cancun, Prague, Osaka (function constant `GE_FORK`). Default Osaka, the same as
Guillotine. Validation, gas and settlement match `src/tx_runner.zig` and the EEST state tests.
A batch is not a block: each gas limit is checked against the block gas limit on its own, there
is no cumulative block gas check, no system calls and no withdrawals. Sender recovery, RLP
decoding and the state root are outside the engine.

An account is empty when nonce = 0, balance = 0 and code = 0. Empty accounts and missing
accounts are the same thing, so the tables may hold empty accounts and zero slots.

### Blob and set-code transactions, delegated accounts

Until an owner has built its part, the kernels refuse types 3 and 4 with GE_ST_UNSUPPORTED_TX and calls
to delegated accounts with GE_ST_UNSUPPORTED_DELEGATION. The layout of the lists is in `abi.h`.

- Blob transactions (EIP-4844, EIP-7691, EIP-7594): from Cancun, with a recipient, 1 to 6 hashes on
  Cancun, 9 on Prague, 6 on Osaka, first byte 0x01, fee cap at or above the blob base fee. Anything else
  is GE_ST_BAD_BLOB. The balance check adds count * 131072 * cap (an overflow is GE_ST_BAD_BALANCE), the
  charge is count * 131072 * blob base fee. It is burned and stays paid when the transaction fails.
  BLOBHASH reads the list.
- Set-code transactions (EIP-7702): from Prague (before it GE_ST_BAD_TYPE), with a recipient and at least
  one entry, else GE_ST_BAD_AUTH. Each entry costs 25,000 intrinsic gas. The entries run in order after the
  sender's nonce went up and before the first frame, and stay when the transaction fails. An entry is
  skipped unless its chain id is 0 or ours, its nonce is below 2^64 - 1 and the signer is valid; then the
  signer becomes warm; it is skipped unless the signer's code is empty or a delegation and its nonce is
  the one of the entry. Otherwise the refund counter grows by 12,500 when the signer's account is not
  empty, its code becomes 0xef0100 || address (no code for address zero) and its nonce goes up.
- A call to an account whose code is a delegation runs the code of the target address in the context of the
  called account. CALL, CALLCODE, DELEGATECALL and STATICCALL pay 2600 or 100 for the target (cold or warm)
  on top of their access cost; the outermost call only warms it. One level: a target that is a delegation
  itself runs its bytes, a precompile runs as empty code. EXTCODESIZE, EXTCODECOPY and EXTCODEHASH see the
  23 bytes. `code_follow` in state_code.h does the lookup for all callers:

```c
// The code that runs when an account with the delegation `code` is called: the code of the target
// address, 0 when it has none. The target becomes warm; `cold` tells that it was not.
uint code_follow(thread Lane& L, uint code, thread bool& cold);
U256 tx_blob_hash(thread const Lane& L, U256 index);  // tx.h; zero past the end of the list
```

- Signers and targets are read and written like every account, so the conflict rules need nothing new.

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
ulong acct_nonce(thread Lane&, uint ai);                  // marks GE_ACC_SPEND (rule 11)
uint  acct_code(thread Lane&, uint ai);                   // marks GE_ACC_CODE, returns CodeRec id
bool  acct_empty(thread Lane&, uint ai);                  // marks both
bool  acct_covers(thread Lane&, uint ai, U256);           // balance >= amount? marks SPEND, a share or BAL (rules 11, 13)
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
// Resumable form for calls that run longer than one dispatch (BLAKE2F rounds, large pairings).
// at = 0 starts a call; budget is in work units of about one opcode. GE_ST_NONE means not finished:
// keep `at` and `out` and call again with the same arguments.
struct PreSlice { uint at; uint budget; };
template <typename In>
PreResult precompile_slice(uint id, thread const In& in, uint in_len, uint gas, thread uint* out, thread PreSlice& s);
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
(group, writer) pair per conflicting cell to `spare[1]` (up to three per account record; a pair that does not
fit is dropped but its conflict is still counted), and the host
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
| arith | `shaders/u256.h`, `shaders/keccak.h`, `shaders/unit.metal`, `tests/arith*.zig` |
| crypto | `shaders/precompile*.h`, `shaders/precompile_unit.metal`, `tests/precompiles*.zig` |
| txstate | `shaders/lane.h`, `shaders/state*.h`, `shaders/tx.h`, `shaders/state_unit.metal`, `tests/txstate*.zig` |
| interp | `shaders/interp*.h`, `shaders/exec_interp.metal`, `tests/opcodes*.zig` |
| engine | `engine*.zig`, `state.zig`, `schedule.zig`, `batch.zig`, `shaders/settle.metal`, `tests/engine*.zig` |
| jit | `jit.zig`, `jit/*`, `shaders/jit*.h`, `tests/jit*.zig` |
| oracle | `ref.zig`, `ref_lib.zig`, `ref/*`, `revm/*`, `tests/ref*.zig` |
| conform | `eest*.zig`, `fuzz*.zig`, `diff.zig`, `tests/differential*.zig` |
| bench | `workloads.zig`, `workloads/*`, `bench*.zig`, `RESULTS.md` |
| proof | `verify/*` |
