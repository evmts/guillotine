# Can work counts decide which commits need a VM timing run?

Result: no, not with this rule. On the newest 50 commits it would have avoided 63% of the runs, but it skipped one
commit with a confirmed 3.5% slowdown. The bar was zero.

| | Newest 50 commits | 36 older commits |
| --- | ---: | ---: |
| Commits that changed the program | 19 | 14 |
| Runs avoided | 12 (63%) | 4 (29%) |
| Commits with a confirmed slowdown of 3% or more | 5 | 3 |
| Of those, skipped | 1 | 0 |
| Skipped slowdowns of 5% or more | 0 | 0 |
| Verdict | no-go | no-go |

Base: `evmts/guillotine` `b3ceefa75f953820689e2cd2aa8bbbe917d2c387`. The older commits were added to see whether the
result holds elsewhere. They end at `39ca1ae61`.

## The rule

Run callgrind on the replay function for 14 blocks. Skip the VM run when no block grows by 1% or more in instructions
or in KCachegrind's cycle estimate (instructions, cache misses and branch misses). The limit was fixed before any
commit pair was timed. A missing or failed count always means run.

A commit whose stripped binary equals its parent's needs neither counts nor timings. In the newest 50 commits that was
31 commits. Hash the stripped file: debug information contains build paths and line numbers, so the unstripped digest
reported 24 changes where only 19 changed the program.

A slowdown is confirmed when the median paired CPU time of one block is at least 3% worse in two separate sessions.

## What it missed

`520bc584a` slowed the `small_math` block by 3.5% and 4.1% with the same instruction count (+0.00%). In two later
sessions on other cores it measured 3.5% and 2.8%, so its size is close to the 3% line. The 13 hottest handlers have the
same instructions in both binaries, but start 16 bytes later relative to a cache line. The next commit moved them back and
the time returned. That fits code placement as the cause, but no build changed placement alone, so it is not proven.
Callgrind does not model placement.

A second skipped commit, `adbbf928c`, is on the line too: `small_math` measured 3.7% and 2.8% worse, so it does not count
as confirmed, but two later sessions gave 3.1% and 3.6%.

A tighter limit is not a fix. At 0.25% the newest 50 commits pass (58% avoided, none missed), but only because an
unrelated block of the same commit grew by 0.26%. That limit was picked after seeing the data, and on the older commits
it avoids 21% of the runs, below the 25% kill line.

## What was not tested

- **The VM runs are a stand-in.** Timings are paired CPU times on one core of a shared cloud container, not runs on the
  project's Linux benchmark hosts. The same binary against a copy of itself differed by about 0.6% at most on any block.
- **The blocks are synthetic.** `bundle.py` generates them from a fixed seed. The pinned mainnet bundle needs an archive RPC.
- **Interpreter only.** The JIT was not run, and many of these commits change the JIT.
- **One CPU target.** Every build used `x86_64_v3+adx`, because valgrind cannot run AVX-512 code. AVX-512 kernels were
  not measured.
- **Slowdowns can be missed.** Only blocks at 2% or more in the first session got a second one.
- `build_commit.py` edits three lines of the build files in its own copy: it allows benchmark steps with an explicit CPU,
  builds only the crypto crate, and uses the native Rust output directory. EVM and benchmark sources are unchanged.

## Reproduce

Needs Linux x86_64, valgrind, binutils, Rust and Zig 0.17.1 unpacked at `$W/zig/ziglang`. `$W` is an empty work directory.

```sh
mkdir -p $W/dl $W/t $W/tools && cp build_commit.py $W/tools/
python3 fetch_history.py https://github.com/evmts/guillotine.git b3ceefa75f953820689e2cd2aa8bbbe917d2c387 400 $W/dl/history.json
python3 -c 'import json,sys; [print(c["sha"]) for c in json.load(open(sys.argv[1]))[:51]]' $W/dl/history.json |
  while read -r sha; do python3 build_commit.py $W $sha --digest-only; done > $W/dl/inputs.jsonl
bash build_all.sh $W 0 51
python3 bundle.py $W/out/b3ceefa75f953820689e2cd2aa8bbbe917d2c387/bin/guillotine-bench-blocks $W/bundles
python3 ledger.py $W 0 51 > $W/ledger.jsonl
python3 run.py $W/ledger.jsonl $W/bundles $W/results 3
python3 score.py $W/results/pairs.json
python3 -m unittest test_pilot
```

`results/` has the stripped digest of every commit's binary, and the counts and timings of every block of every pair.
`score.py` also prints a mirrored table with parent and child swapped. It is derived data, not a second set of commits.
