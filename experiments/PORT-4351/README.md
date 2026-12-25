# When does a JIT pay for itself?

An experiment for `bench/rust-suite/crates/bench-jit`. `bench-jit` shows how fast each JIT runs cold and warm. The
person reading it has to decide something else: should the JIT be on for *my* transactions, and for which contracts?
Three ways to answer were built and compared on 21 of the repository's workloads.

## Result

Keep `bench-jit` as it is designed, repair it, and add interpreter rows. The more ambitious designs did not earn a switch.

1. **At b3ceefa `bench-jit` stops at its first workload.** The bridge sends legacy transactions with EIP-1559 fee
   fields and the engine rejects them. Removing two lines from `guillotine_bridge.zig` repairs it (see
   `bridge/build.py`). Every number below uses the repaired bridge.
2. **Its report leaves out the interpreter, which is often the fastest choice.** One USDT transfer
   takes 0.7 to 0.9 ms with Guillotine's JIT and 200 to 290 ms with evm2's LLVM JIT, because both compile first.
   Guillotine's interpreter needs under 6 us.
3. **Interpreter rows fix most of that.** Picking the fastest engine from today's report costs 178% to 199% extra
   time on average, over call counts from 1 to 100,000. With interpreter rows it costs 11% to 12%. (`bench-cached` and
   `bench-uncached` do time interpreters, so a reader could join three reports by hand. That was not graded.)
4. **Timing whole call sequences is not better in practice.** It scores 3% to 4% on the same table, but that table takes
   call sequences as the truth. Against real runs on both sides of a predicted break-even, interpreter rows named 25 of
   34 winners and sequences 26 of 34. In the 22 runs picked by rule it was 17 against 15.
5. **A compile plan made from the timings does not beat the engine's default for long.** Over 2,500 calls the plan was
   1.1 to 1.35 times faster, by compiling nothing. Over 50,000 calls it was 3% faster once and 24% slower once.

A switch to call sequences needs both, on an idle machine with a pinned core:

- `frontier judge` with at least 40 probes: sequences name 90% of the winners and beat interpreter rows by 15 points.
- `frontier verify` on a recorded trace of at least 50,000 calls: the plan is 10% faster than the engine's default, and
  the slowest plan round beats the fastest default round.

## Run it

    LLVM_SYS_231_PREFIX=/path/to/llvm-23 sh experiments/PORT-4351/run.sh /tmp/jit-frontier

It needs Zig 0.17.1, Rust 1.100 and LLVM 23.1. The suite's own build step also makes a ReleaseSafe library.
Here that had not finished after 7 minutes and used 5.8 GB of memory. The experiment goes on without it if it fails.

The decision tool alone needs only Rust and works on any recorded measurement:

    cargo run --release --manifest-path experiments/PORT-4351/core/Cargo.toml -- report MEASUREMENT.json

## How it works

- `bridge/` builds Guillotine as a library in which one engine can run many transactions and the compile policy is
  chosen at run time. It reuses the compiler command of the suite's own bridge.
- `harness/` has three commands. `endpoints` is `bench-jit`'s report with interpreter rows. `measure` starts a cold
  engine and times every call of one transaction. `replay` runs a trace for real under several compile policies. State
  is restored between calls, outside the timer, and all engines must agree on success, gas and output on every call.
- `core/` finds break-evens, picks compile policies, and grades the three designs.

## Limits

- The host was a shared 4-core virtual machine. The same `bench-jit` row differed by a factor of 1.36 (median) between
  three runs. Two contracts of 21 "paid back" in a control where both arms were the interpreter, so a break-even
  beyond a few thousand calls is not reliable here.
- Predicted times only rank policies. They were up to 58% too low on mixed traces. Where each contract ran twice they
  were four to six times too high; a likely cause is first-touch cost, which a running engine has already paid.
- The traces are synthetic. `payments` gives two stablecoins 44% of the calls, the share `METHODOLOGY.md` reports.
- Several workloads are cheap calls, not full trades. The seaport one uses 24,051 gas.
- evm2 was built with stable Rust, not with the nightly tail-call interpreter that `bench-uncached` uses.
