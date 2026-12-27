# GPU schedule proofs

Install the pinned Lean 4.35.0 toolchain with elan. From the repository
root, build the proofs and run the negative audit test with one command.

```sh
bash tools/gpu-evm/verify/lean/test-audit.sh
```

The build treats warnings as errors. [Audit](GpuEvm/Audit.lean) checks each
imported GPU proof module, requires the named theorem anchors and uses
`Lean.collectAxioms` on definitions, theorems, opaque declarations and axioms.
Selection by defining module includes private helpers. The allowed dependencies
are `propext`, `Classical.choice` and `Quot.sound`. The script builds a temporary
module with a private assumption outside the project namespace and requires a
diagnostic naming that assumption. Compiler and import errors fail the test.

## What the model establishes

- [Program](GpuEvm/Program.lean) derives transaction frame properties for programs
  over the modeled overlay interface. [Schedule](GpuEvm/Schedule.lean) relates
  clean grouped execution to sequential receipts and the committed state.
- [Cells](GpuEvm/Cells.lean) checks that conflicting groups become connected by
  reported edges. It covers writers, spenders, observers, payers and blind
  creditors, including conservative promotion of a payer to a spender.
  [Shares](GpuEvm/Shares.lean) relates rounded shares to exact needs.
  [Payers](GpuEvm/Payers.lean) proves that a sequence of additions that leaves
  the over-budget flag clear cannot wrap the 32-bit counter or overspend.
  The first positive share may exceed the rounded budget by one. This relies
  on each lane fitting individually and on the atomic history accounting for
  all recorded needs.
- [Rounds](GpuEvm/Rounds.lean) proves that unchanged membership preserves flags,
  payer needs and receipts, that merging decreases the group count, and that a
  refusal is valid at a covered position in a clean round. [Counterexample](GpuEvm/Counterexample.lean)
  constructs two concrete overlay programs showing why final values alone
  and a single conflict-free group are insufficient.
- [Reload](GpuEvm/Reload.lean) proves that exact ordered address equality
  preserves each probe result in a valid account index, including collisions.
  Replacing payloads preserves the keys. The span tracked by the first pass
  covers every non-plain row and the second pass visits exactly those rows.
  This assumes exclusive access, a valid starting index and fresh indexing
  after a hash seed or layout change. Errors require a full reload.
- [Reuse](GpuEvm/Reuse.lean) proves that counting as many first occurrences as
  transactions certifies distinct senders. This assumes a complete initial
  partition by sender and immutable input. An optimistic transfer plan,
  a prefix or a regrouped plan cannot provide that certificate.
- [Coinbase](GpuEvm/Coinbase.lean) compares immediate fees computed from serial
  receipts with deferred fees computed from lane receipts when the beneficiary
  is unobserved. It works over integer balances. [Carry](GpuEvm/Carry.lean)
  reasons about concurrent limb additions. [FeeBounds](GpuEvm/FeeBounds.lean)
  bounds outstanding fees for any finite sequence of launches, reports and
  payments obeying its queue limits. Its no-overflow result assumes a low
  starting balance and a bound on blind credits.
- [Costs](GpuEvm/Costs.lean) proves that carry propagation yields the exact
  low digits and final carry, a nonzero carry detects overflow, and the
  temporary widths for 32-bit digit multiplication and addition suffice.
  The cost result assumes the two products fit before their final addition.
  It does not establish how Metal compiles the arithmetic.
- [Quotes](GpuEvm/Quotes.lean) proves that an arbitrary padded reduction tree
  covering every indexed quote once selects the same maximum net and earliest
  index as a sequential scan. The count includes exactly valid, profitable
  quotes. Invalid data from any leaf reaches the result. Saturating the maximum
  at the largest narrow value preserves comparisons with all narrow successors.
  Inputs, costs and validation flags are assumed accurate.

These are proofs about definitions in Lean. They assume correct record emission,
atomic exchanges and phase barriers, the modeled budget and queue checks,
and accurate metering. They do not prove the Zig code, Metal compiler, GPU
memory ordering, or consensus behavior of an entire EVM. Run the Metal and
CPU differential suites when changing those implementations.
