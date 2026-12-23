# Blood migration evidence

## Single frames

The [raw samples](results/frames/scaling.json) show that the Blood interpreter took more time per additional unit of gas on every loop. This implementation rebuilds its jump map and uses an opcode interpreter. Guillotine's Zig engine uses warm schedules and can fuse instructions. The measurements cannot isolate the compiler or the language.

| Loop | Zig ns/gas | Blood ns/gas | Paired Blood / Zig time, 95% interval |
|---|---:|---:|---:|
| Arithmetic | 0.782 | 10.153 | 13.00× (12.98–13.08) |
| Branches | 0.387 | 7.872 | 20.37× (20.21–20.42) |
| Fixed memory | 0.595 | 9.486 | 15.94× (15.88–16.00) |
| Growing memory | 0.681 | 8.298 | 12.18× (12.08–12.38) |
| MULMOD and EXP | 1.856 | 7.829 | 4.22× (4.20–4.24) |

[Scaling method](bench/SCALING.md) with default Zig settings, JIT disabled, on an Apple M4 Pro Mac mini running macOS. Each pair compares N and 5N loop iterations. There were 30 rounds of two calls per batch. The report also includes unfused and whole-schedule references. The [end-to-end call samples](results/frames/bench.json) used 30 rounds of six calls. They include a whole Zig transaction and a Blood frame, so their fixed costs differ. These synthetic loops say nothing about real block throughput.

- Blood source `005282c7e58258ac2aa52c44a6c59d8ddfce4dac`, version 0.0.19, release library built by `python3 blood/verify/prove.py --out blood/out/proved`. [Source, library and tool hashes](results/frames/ir_pins.json) identify the build. Temporary directory prefixes are removed from the reports.
- Zig source `20b4c244081fef4beb8cafea632d82989cc3e787`, version 0.17.1, `zig build shared -Doptimize=ReleaseFast -j3`. Both benchmark scripts record the Blood source in the revision field and identify the Zig reference in the build field.
- [Core](results/frames/full2-fuzz.json), [storage](results/frames/full2-storage_fuzz.json) and [context](results/frames/full2-ctx_fuzz.json) ran 209,950, 27,940 and 10,569 cases respectively. All passed. The scripts in `blood/fuzz` used `--seed 20261222` with `--count` of 200000, 25000 and 10000 respectively, plus fixed cases. The ABI only observes selected state. See the campaign documents for coverage.
- `make -C blood check test` passed 221 tests in each build mode. The same 221 passed with `blood test --release --asan --timeout 40` using Homebrew clang 22 for sanitizer instrumentation. Apple clang 17 hung during sanitizer initialization even for an empty C executable. Lint reported large copied structures.
- Python unittest discovery in `blood/fuzz`, `blood/bench` and `blood/verify` passed 99, 35 and 94 tests. The [scalar](results/frames/verify_ir.json), [word](results/frames/verify_words.json), [storage](results/frames/storage.json) and [context](results/frames/context.json) proofs cover 16 compiled functions. The interpreter, rollback and allocator remain outside the proofs.
