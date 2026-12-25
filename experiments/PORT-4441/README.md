# PORT-4441: KZG for Elixir that does not freeze the rest of the node

Experiment for `lib/voltaire/lib/c-kzg-4844/bindings/elixir`. Standalone: no existing file is changed.

**Decision: STAY on the stock NIF, and limit how many reconstructions run at once.** With four cores that removes
most of the freeze at a small cost. The native engine built here stays an experiment for nodes with two cores, where
the limit costs a lot; the threshold below says when a switch would be justified.

## The problem

The BEAM runs long NIF calls on its dirty CPU schedulers, one per core by default. It collects the garbage of every
process whose heap is larger than about 1 MB on the same schedulers. The stock binding marks its functions as dirty
CPU work, which is correct, but rebuilding one blob takes 0.3 to 0.5 seconds. While a node rebuilds the blobs of a
slot, unrelated processes with a large state wait until a dirty scheduler becomes free.

`Task.async_stream/3` runs one task per scheduler by default, which is exactly enough to occupy all of them. Leave one:

```elixir
spare = max(:erlang.system_info(:dirty_cpu_schedulers_online) - 1, 1)

Task.async_stream(rows, fn {indices, cells} -> KZG.recover_cells_and_kzg_proofs(indices, cells, settings) end,
  max_concurrency: spare, timeout: :infinity)
```

## What is here

| | |
|---|---|
| `lib/kzg/batcher.ex` | `KZG.Batcher`: today's design at its best. A scheduler in plain Elixir in front of the unmodified NIF: that limit, priorities, timeouts, and one batch for requests that wait together |
| `lib/kzg/engine.ex`, `native/kzg_engine.c` | `KZG.Engine`: the alternative. All operations of `KZG` on threads outside the VM's schedulers, with reconstruction at a lower OS priority |
| `bench/demo.exs` | the effect in four lines of output |
| `bench/slot.exs`, `bench/summary.exs`, `bench/soak.exs` | the measurements |
| `test/` | reference fixtures, behaviour, mutants, and a race check in a stand-in host |

All cryptography is c-kzg-4844 and blst, compiled unchanged from the vendored tree.

```elixir
{:ok, _} = KZG.Batcher.start_link(name: MyKZG, trusted_setup: "trusted_setup.txt", precompute: 8)
{:ok, true} = KZG.Batcher.verify_cell_kzg_proof_batch(commitments, indices, cells, proofs, MyKZG, timeout: 2_000)
results = KZG.Batcher.recover_many([{indices, cells}], MyKZG)
```

`KZG.Engine` is called the same way.

## Results

Rebuilding 21 blobs from half of their cells while 64 column sidecars of 21 cells arrive, one every 20 ms, each in its
own process. Medians over the rounds, in milliseconds. "Delay" is the 99th percentile delay of an unrelated process
with a 60,000 entry map that updates it 100 times a second. Without KZG work it is 5 to 8 ms.

Four cores. In the quiet run the load average was 2.5 to 4.0. In the busy run it was 4.7 to 12.2, because other jobs
used the same machine.

| | quiet, 4 rounds: rebuild | delay | busy, 6 rounds: rebuild | delay |
|---|---|---|---|---|
| stock NIF, `Task.async_stream` default | 1785 | 1228 | 3491 | 2699 |
| stock NIF, one scheduler left free | 2154 | 29 | 3608 | 289 |
| `KZG.Batcher`, defaults | not run | not run | 3603 | 192 |
| `KZG.Batcher`, both limits one lower | 2871 | 5 | 5231 | 245 |
| `KZG.Engine` | 1847 | 30 | 3883 | 80 |

Two cores: the VM pinned to two of the four, 6 rounds, load 1.2 to 3.7. The last two rows start the VM with twice as
many schedulers as cores; both VM setups took turns.

| | rebuild | delay |
|---|---|---|
| stock NIF, `Task.async_stream` default | 3616 | 2992 |
| stock NIF, one scheduler left free | 6704 | 14 |
| `KZG.Batcher`, defaults | 7027 | 8 |
| `KZG.Engine` | 4122 | 26 |
| `KZG.Batcher`, 4 schedulers on 2 cores | 3602 | 205 |
| `KZG.Engine`, 4 schedulers on 2 cores | 3902 | 59 |

- **Four cores:** leaving one scheduler free cuts the delay from 1.2 s to 29 ms on a quiet host, and to about a ninth
  on a busy one. The engine rebuilds 14% faster at the same delay when the host is quiet. When it is busy, the engine
  keeps the delay lower but rebuilds 8% slower, because its threads yield to everybody.
- **Two cores:** leaving one of two schedulers free nearly doubles the rebuild time. The engine is 38% faster than that
  (32% in an earlier run). Extra schedulers make the Elixir setup as fast as the engine, with a much longer delay.

128 sidecars that arrive at once, time until every caller has its answer (5 rounds, load 5.8 to 7.9):

| Invalid sidecars | stock | batcher | engine |
|---|---|---|---|
| 0 | 702 | 306 | 242 |
| 1 | 653 | 272 | 330 |
| 13 | 696 | 1090 | 794 |
| 128 | 642 | 1101 | 830 |

Merging answers a clean burst 2.3 to 2.9 times as fast, and makes a flood of invalid sidecars up to 1.7 times as slow,
because a failing batch is followed by one check per request.

Submitting a 21-cell sidecar to the engine takes a scheduler 2 microseconds (median), 2,688 cells 0.4 ms (99th
percentile 9 ms).

## When to switch

Switch to the engine if, on a dedicated machine of the size that you deploy and over at least five interleaved rounds
of `bench/slot.exs`, its `recover` time is at least 25% below that of every Elixir-only setup whose `heap p99` is at
most twice the engine's.

This threshold was chosen after the measurements above, so they cannot confirm it. Four cores miss it (14%). Two cores
would reach it (32% and 38%), but on a shared machine with the VM pinned; that needs a new run on a real two-core one.

## Where the binding comes from, and how it installs

- `ckzg_wrap.c` and `kzg.ex` in the vendored tree are identical to c-kzg-4844 v2.1.5. Changes to the binding belong
  upstream. No use of it by guillotine was found in the source archive or in the workflow and SDK files read separately;
  `sdks/`, `.github/`, `test/`, `specs/`, `fixtures/` and `guillotine-cli/` are left out of that archive and were not
  searched completely.
- `mix compile` in the vendored directory fails, because the tree has no `inc/` directory. This experiment builds the
  same sources from outside.
- `ckzg` is not on Hex, and the prebuilt libraries that were looked up (2.1.1, 2.1.5 and 2.1.8 for NIF 2.17 on x86-64
  Linux and arm64 macOS) are not published. So installing it needs a C compiler, and upstream's Makefile needs `clang`
  by name.

## Limits

- Tested on one Linux x86-64 machine with four shared cores. macOS and arm64 are untested; Windows is not supported.
- The engine's low priority works per thread on Linux only. It also yields to *other programs* on the host, and it does
  not protect against a cgroup CPU quota, which counts all threads together.
- Submitting to the engine copies the argument lists on a normal scheduler. That is microseconds for one sidecar; split
  anything above roughly 1,000 cells.
- A call that is already inside c-kzg runs to its end. A timeout or a dead caller only discards its answer.
- The engine module cannot be reloaded while the VM runs, like the stock one. Stopping an engine erases a
  `:persistent_term`, which makes the VM scan all processes once.
- c-kzg allocates the trusted setup, so `:erlang.memory/0` does not count it: 3 MB, or about 96 MB with
  `precompute: 8`. `KZG.Engine.info/1` reports it.

## Run it

Needs Erlang/OTP 26 or newer, Elixir 1.18 or newer, a C compiler and `make`; measured with OTP 29.2.1 and Elixir 1.20.5.
Run from this directory. Outside a guillotine checkout, point `CKZG_DIR` at a c-kzg-4844 tree that includes blst.

```sh
export CKZG_DIR=$PWD/../../lib/voltaire/lib/c-kzg-4844
mix compile
mix run bench/demo.exs

# The reference fixtures are not vendored; take them from the c-kzg-4844 v2.1.5 source archive.
KZG_FIXTURES=/path/to/c-kzg-4844/tests mix test
mix test test/engine_test.exs                  # needs no fixtures
sh test/mutants.sh /path/to/empty/directory    # breaks the engine on purpose; every mutant must be caught

mix run bench/slot.exs --systems stock,stock_spare,batcher,batcher_iso,engine --rounds 6 --out slot.rec
mix run bench/slot.exs --scenario burst --systems stock,batcher,engine --rounds 5 --out burst.rec
# Two cores: run these two in turn, three times each, with a new file name every time.
ELIXIR_ERL_OPTIONS="+S 2:2 +SDcpu 2:2" taskset -c 0,1 mix run bench/slot.exs --systems stock,stock_spare,batcher,engine --rounds 2 --out two1.rec
ELIXIR_ERL_OPTIONS="+S 4:4 +SDcpu 4:4" taskset -c 0,1 mix run bench/slot.exs --systems batcher_wide,engine --rounds 2 --out wide1.rec
elixir bench/summary.exs slot.rec burst.rec
elixir bench/summary.exs two*.rec
elixir bench/summary.exs wide*.rec
mix run bench/soak.exs
```

Race check. ThreadSanitizer cannot run inside the VM, so `test/race_host.c` stands in for it. On kernels with
high-entropy address randomisation, start the last command with `setarch -R`.

```sh
INC=$(erl -noshell -eval 'io:put_chars(code:root_dir()), halt().')/usr/include
SAN="-g -O1 -fsanitize=thread -pthread -I$INC"
mkdir -p _build/race
gcc $SAN -std=c11 -fPIC -shared -isystem $CKZG_DIR/src -isystem $CKZG_DIR/blst/bindings \
    -o _build/race/kzg_engine.so native/kzg_engine.c $CKZG_DIR/src/ckzg.c _build/dev/lib/ckzg/priv/obj/libblst.a
gcc $SAN -std=gnu11 -rdynamic -o _build/race/host test/race_host.c _build/race/kzg_engine.so \
    -Wl,-rpath,$PWD/_build/race
_build/race/host $CKZG_DIR/src/trusted_setup.txt
```

Written with AI assistance (Claude).
