# Code store and jump map model

`verify_cache.py` proves by induction, with Z3, that frames which run stored code always read the code they started with, and that a lazily built jump map always belongs to the code beside it.

**This proof applies to the handwritten model.** The release manifest identifies the Blood sources. No automated check establishes that the source or LLVM IR implements the model. A change to the functions below needs a new review of the model.

## Run

From the repository root, with Python 3.10+ and the `z3-solver` Python package providing `z3`, run both checks.

```sh
python3 -m unittest discover -s blood/verify -p test_cache.py
python3 blood/verify/verify_cache.py > /tmp/cache.json
```

The report goes to stdout as JSON. The exit code is 0 and `passed` is true only if every claim is proved, the reachability trace exists and every mutant is caught. A timeout or `unknown` fails. This file records no results.

## Model and production code

Line numbers are for Blood source `c7168115`. If they have moved, use the function names.

| Step | Production code |
| --- | --- |
| `initial` | [`ctx_codes`](../src/ctx_types.blood#L54-L60), [`call_journal_new`](../src/call_journal.blood#L41-L52) |
| `preload` | [`ctx_add_code`](../src/ctx_types.blood#L94-L100) when it returns true |
| `set_code` | [`call_set_code`](../src/call_journal.blood#L128-L134), which appends with [`ctx_store_code`](../src/ctx_types.blood#L64-L70) |
| `map` | [`ctx_map_code`](../src/ctx_types.blood#L79-L86), called by [`call_step_plain`](../src/call_vm.blood#L190-L201) |
| `enter` | [`call_snapshot`](../src/call_journal.blood#L55-L64), [`ctx_code_at`](../src/ctx_types.blood#L103-L105) and [`call_frame_stored`](../src/call_frame.blood#L90-L102), as in [`call_op_message`](../src/call_vm.blood#L108-L141). Use position 0 for a [creation](../src/call_create.blood#L158-L186) |
| `revert` | [`call_revert_codes`](../src/call_journal.blood#L109-L124), after the checks of [`call_revert`](../src/call_journal.blood#L83-L88) pass |
| `commit` | A frame leaves [`call_run_frames`](../src/call_vm.blood#L267-L318) without a revert |
| `clear_undo`, `destroy` | [`call_finalize_tx`](../src/call_journal.blood#L198-L215) |

- `revert` can target any active frame. It ends that frame and all above it, which covers a failed frame, a [refused deposit](../src/call_create.blood#L220-L224) and [`call_abort`](../src/call_vm.blood#L212-L218).
- A frame at position 0 with no stored code also stands for the `start` and `body` snapshots of [`tx_run`](../src/tx_run.blood#L254-L284).
- Production removes destroyed accounts before it clears the undo log. The model clears first. The result is the same, because neither action reads what the other writes.

## Proved in the model

For any number of codes, addresses, undo entries and frames, the initial state satisfies the invariant and every step keeps it:

- `codes` and `dests` have equal length, and position 0 is empty.
- Each map is empty or `vm_jumpdests` of the code at the same position.
- Every address lookup is in bounds.
- A frame's code is older than its snapshot, and snapshots are nested.
- Code and lookups from before a snapshot are intact or can be restored from the undo log.

Each step also guarantees:

| Area | Guarantee |
| --- | --- |
| Lifetime | No step changes code that stays stored. Every frame that stays active keeps its position, in bounds, and its code. |
| Lookup | New code is found at its address with no map. Other addresses keep their code. |
| Lazy map | After `map`, the map is exactly that of the code, whether it was built now or kept. |
| Revert | The snapshot check on code and undo lengths passes. Code and lookups equal those at the snapshot. |
| Reuse | Code stored after a revert takes the first dropped position, without the old map, and gets its own. |

A separate lemma covers one pass of the undo loop, for any log length. No query has a quantifier: each claim is negated at fresh constants, and the invariant is assumed only at chosen terms, which can weaken a proof but not make it unsound.

## Mutants

Ten mutants break one step each. For each one Z3 must find a run **from the initial state** that violates a named claim, and must show that the same steps without the mutation cannot. The report has the inputs of each run. The main hazard is `revert keeps the old maps`: new code of equal size at a reused position would run with the old map.

A trace through every step must also be satisfiable, so the guards do not contradict each other.

## Assumed

- `vm_jumpdests` is a function of the code, and its result is [as long as the code](../src/vm_opcodes.blood#L82-L96). Whether it marks the right bytes is not covered.
- `Vec` push, replace, truncate and clear, and `SecureMap` insert, remove and lookup, behave as arrays and maps. A missing key reads as 0.
- `state_account_key` gives each address one key.
- Lengths and positions are unbounded integers, so `u64` overflow and allocation failure are out of scope.
- `ctx_map_code` gets a position inside the store. Its handling of other positions is a separate change and is not modelled.
- Z3 is sound.

## Still to show

- That the sources and the compiled code refine this model. The [store tests](../src/call_code_tests.blood) compare the real store with a list through random deploys, maps and reverts. These tests can detect a disagreement with the model.
- That callers respect the step conditions. [`call_run_stored_frame`](../src/call_vm.blood#L245-L263) checks the index on entry. The proof assumes that the initial code load precedes every live snapshot and that callers leave the vectors and index intact.
- That snapshots are used in nested order. `call_snapshot_fits` compares lengths only, so it can accept a stale snapshot.
- That `state_revert` succeeds and restores `State`, including `code_hash`. The model has no account state, logs, gas or created and destroyed sets.
- That `call_run_frames` pushes, pops and reverts frames in the order modelled, and that `vm_step` gets the code and map of the same frame.
- Memory safety of the borrowed code and map slices.
