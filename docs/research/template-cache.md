# Template cache invariants

A hot tag has bit zero set, including when the original hash is even. Indexing with the lowest 11 bits could reach only 1,024 of the 2,048 sets. Both insertion and lookup now use bits 1 through 11. The replacement policy keeps bits 12 and 13. This restores reachability of all 8,192 slots without growing the table. Workload hit rate still depends on the distribution of the tags.

A comparison between two contracts establishes which immediate values must be supplied at run time. A pinned template may delay an update to this set of parameters. If that template is evicted first, its pending update is discarded. Using the old comparison flag at this point can substitute a different contract's immediate. The family directory and per-contract table also evict independently. Check the old family number before recording the current one. Only reuse a non-reference comparison during the same family's initial warmup.

## Verification

The regression in the native template sharing test pins a narrow entry, observes a second varying immediate, evicts the entry, rebuilds it and executes both contracts. With the indexing change alone it returned 5,197 where the clone required 9,293. Both results match after rechecking the comparison. The full JIT suite also covers stateful parameterized PUSH32 and exceptional halt rollback.

Run from the repository root with Zig 0.17.1.

```sh
zig build check
zig build -j1 -Dstrip=true
zig build test-opcodes -j1 -Dstrip=true
zig build test-jit -j1 -Dstrip=true
python3 verify/smt/run_smt_suite.py --check-pins
python3 verify/smt/run_smt_suite.py --only '^template_'
```

The unit tests fill all sets, test the first conflicting insertion and check all 8,192 replacement positions. Seed `0xa675104c8e297d33` checks 32,768 placements against the odd-tag ordinal. Seed `0x45ab32de9cb170cc` checks 1,024 deferred retries against the varying immediates.

The source pins for `template_skeleton_set_coverage` tie the bit-vector model to tag generation, indexing, lookup and insertion. The four-way, 2,048-set geometry is fixed in the model. The pins for `template_cached_diff_scope` cover the guard and its caller. The proof assumes stable reference tags, nonzero installed generations that survive eviction, and monotonically growing masks before first installation. It verifies the guard. Native execution and rollback require the separate tests. Neither model addresses hash collisions or establishes a throughput gain.
