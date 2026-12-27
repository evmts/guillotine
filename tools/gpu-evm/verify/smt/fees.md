# Fee settlement model

`fees.py` checks local arithmetic and fee ownership for the logic in `tx.h`
and `settle.metal`. It is not an end-to-end verification of this engine.

The missing dependency was a fee-only credit to a beneficiary with a high balance.
Explicit balance observations and large value credits already mark the coinbase,
but a transaction that only pays fees previously left no such mark. The native
transfer path also checked only its sender and transfer recipient. Consequently
the host could discover overflow only after account/nonce writes committed.

The engine marks a valid nonzero fee against a **base** beneficiary balance of
at least `2^255`. It does not add that fee to the speculative overlay. Existing
coinbase splitting replays it with `GE_PF_SERIAL`; `acct_fund` then checks the
credit after that transaction's debits and refunds. Overflow yields
`unsupported_tx`, detail `0x100`, before the serial part's base-state commit. The
existing undo log restores previously committed parts and host credits. An
overflowing prefix cannot be made valid by a later spend. A high balance itself
does not make a transaction invalid: spending before its own fee remains legal.

`xfer_prepare` checks the beneficiary on the device and falls back for high base
balances. Reading on the host at encode/submit would be stale for queued flights.
The extra `Settle.coinbase` field has offset 96 and makes the struct 116 bytes on
both sides. Native eligibility may write scratch/cells/new zero records before
falling back; it does not commit sender/recipient balances or nonces. This is a
checked serial repair, not a claim of zero device writes before refusal.

The arithmetic checks cover:

- A validated effective tip fits in 128 bits; a fee fits in 160 bits.
- The five uncarried chunk limbs fit in u64; the concrete model checks carry
  reconstruction across the 256-transaction boundary and ignores invalid fees.
- A low beneficiary cannot approach u256 overflow from deferred fees and blind
  credits under the engine bounds. There are at most four queued flights, each
  with `2^19` transactions and u32 gas. We overestimate each transaction at
  `2^33` blind credits, each below `2^192`, giving `2^246` total credits; fees
  per flight are below `2^179`. Four outstanding flights do not bound the old
  debt of a continuously replenished queue. At `Core.owed >= 2^192`,
  `Core.pump` postpones further chained launches until it can pay the debt
  on an idle device. Count only launched flights in the potential function.
  `owed + launched * 2^179 < 2^192 + 4 * 2^179` survives both launches and
  reports, bounding deferred fees below `2^193`. The host queue can still
  accept work while those flights drain.
- A high beneficiary with a nonzero fee cannot commit through either parallel
  gate; serial checked addition either succeeds exactly or preserves its input.
- Serial settlement owns the fee in its overlay; parallel settlement owns it in
  `Flight.due`/`Core.owed`. It must never be paid by both. Invalid receipts own none.
- A beneficiary that is also the sender can receive its unused-gas refund and
  its own tip after a successful debit even at the maximum starting balance.
- Reverse undo restores a prefix delta, host fee and exact serial balance write.

The low-balance argument assumes correct gas metering, at most a bounded number
of monetary operations per gas unit, and the existing `acct_raise` rule: a large
credit or one reaching `2^255` is observed. It also assumes correct account
lookup, no minting by ordinary EVM execution, conflict detection, commit barriers,
disjoint live transaction ranges and correctly retained undo records. It does
not verify those implementations, the scheduler, Metal memory ordering, compiled
code, allocation failures, precompiles, or block validity. No sum-of-balances
restriction is imposed on synthetic states.

The new mark changes `Lane.coinbase` only. It neither loads an overlay entry nor
changes warm flags. CPU/GPU regression tests cover warm coinbase reads, gas
refunds, reverted writes, sequential high-balance spending, and warm repeated
batches. Existing serial replay uses the interpreter even when the requested
tier is compiled; these tests must not count speculative compiled work as
committed compiled coverage.

Run `python3 -B tools/gpu-evm/verify/smt/fees.py` where `z3-solver` is already
available. `--concrete` runs only the small dependency-free checks, not SMT proofs.
Timeout or `unknown` fails the symbolic run. GPU tests and the two original seeds
remain required; a local arithmetic proof is not a substitute for those runs.
