# Multi-language CLI benchmarks

[run_cli_suite.py](run_cli_suite.py) launches a new process for each sample.
Use the [in-process Rust suite](../rust-suite/README.md) when you want to
exclude process launch from the comparison.

## Check the runner interface

Run commands from the repository root. You can check argument handling and
JSON output without building an engine or executing a transaction.

```sh
python3 bench/cli-suite/run_cli_suite.py --help
python3 bench/cli-suite/runners/guillotine-python/cli.py --measure-startup
```

The second command prints `{"engine": "guillotine-python", "startup_only": true}`.
The Python and Rust FFI runners return here before loading the shared library.
For transaction runs, set `GUILLOTINE_FFI_LIB` to its full path.
The Python runner applies balances, nonces, code and storage before timing the
transaction. A failed setup or an inconsistent result across measured runs
stops the runner. Check these paths with a stub library in both Python modes.

```sh
python3 bench/cli-suite/runners/guillotine-python/test_cli.py
python3 -O bench/cli-suite/runners/guillotine-python/test_cli.py
python3 -OO bench/cli-suite/runners/guillotine-python/test_cli.py
```

For the optimized setup regression (`ea728c03`), the unit suite checks
identical compiled CPython programs at optimization levels 0, 1 and 2.
This equivalence assumes the same interpreter and external behavior.
It also exhausts 402 call traces for one run with zero to two accounts,
optional code, and zero to two slots per account. Every possible first
failure and the all-success path are covered for boolean setter outcomes
and null or valid handles and results. The trace model checks call order
and cleanup. It does not model exceptions from the library or its internals.

With `GUILLOTINE_FFI_LIB` pointing to the native shared library, exercise
all three interpreter modes on a contract that returns a seeded storage
word. The test checks success, gas and the digest of the returned word
for two boundary fixtures and 12 generated workloads (seed `0xEA728C03`).

```sh
python3 bench/cli-suite/runners/guillotine-python/e2e_cli.py
```

## Check PUSH data and jump destinations

With the same library, run both the C analyzer and the Python transaction
runner. The analyzer has its own scanner. A passing list of destinations
alone cannot establish whether a transaction would accept the jump.

```sh
python3 -B scripts/check_jumpdest.py
python3 -B scripts/prove_jumpdest.py  # requires z3-solver
```

The native checks cover all PUSH widths and truncations, 512 generated
layouts (seed `0x1A177EA4`), a 24 KiB contract filled with fake destinations
and five JUMP or JUMPI transactions. They guard against classifying operand
bytes as instructions (`1a177ea4`) and invalid jump targets (`43df99db`).
The Z3 proof covers the non-fused scanner step for every opcode, operand
byte and cursor with up to 24,576 code bytes. Its handwritten models follow
`buildBitmapsAndValidateWithTracer` and `bytecodeAnalyze`. It proves strict
progress, cursor agreement and payload exclusion. The proof assumes the
cursor starts at an instruction boundary and excludes dispatch and fusions.

## Compare Zig and revm on Linux

Use a benchmark host with Zig 0.17.1, Rust with Cargo, Python 3 and `taskset`.
Check host admission from the repository root before each heavy command.
Run `bash scripts/factory-host-guard.sh admit --hosts "" --kind build --json`
for builds and use `--kind bench` for measurements. Proceed locally only
on exit code 0.

The explicit Cargo target directory fixes the binary path for this standalone
[revm crate](runners/revm-cli/Cargo.toml).

```sh
zig build bench-cli-zig -Doptimize=ReleaseFast
cargo build --locked --release --manifest-path bench/cli-suite/runners/revm-cli/Cargo.toml --target-dir target/cli-suite
target/cli-suite/release/revm-cli-bench --measure-startup
target/cli-suite/release/revm-cli-bench --workload bench/rust-suite/fixtures/arithmetic.json --internal-runs 1
```

Expect a startup record followed by a transaction record containing
`success`, `gas_used`, `output_sha256`, `exec_total_ns` and `exec_per_run_ns`.
For a file error, check the path from the repository root and use an individual
[fixture](../rust-suite/fixtures/arithmetic.json). The manifest is an array,
while a workload is an object with `name`, `hardfork`, `block`, `accounts` and `tx`.

Save this as `cli-runners.json`. Each `cmd` is an argument array. Give each
runner a unique `name` and use the optional `env` object for variable overrides.

```json
[
  {"name":"guillotine-zig","language":"Zig","runtime":"native","cmd":["zig-out/bin/guillotine-cli-bench"]},
  {"name":"revm-v43","language":"Rust","runtime":"native","cmd":["target/cli-suite/release/revm-cli-bench"]}
]
```

Choose an allowed, idle CPU in place of 24 if needed. The orchestrator appends
the runner flags and parses the last line of standard output as JSON.

```sh
python3 bench/cli-suite/run_cli_suite.py \
  --fixtures bench/rust-suite/fixtures --config cli-runners.json \
  --workloads arithmetic --pin-core 24 --out cli-report.json
```

## Read the report

- **Startup** measures process wall time for `--measure-startup` after three
  warmups, with 15 measured launches. The work done before returning depends
  on the runner.
- **Cold** measures a fresh process with one run. `cold_wall_median_ns`
  includes launch and setup. `cold_exec_median_ns` uses the runner's own timer.
- **Warm** asks one process for 25 internal runs per sample, or five for
  `snailtracer`. `warm_wall_net_per_run_ns` subtracts median startup from
  median batch wall time, floors the difference at zero and divides by the
  batch size. `warm_exec_per_run_median_ns` uses the runner's internal timing.

For each workload, the first runner to complete both phases is the reference.
The orchestrator compares **only the last cold result** from each completed
runner. It checks success, output digest and gas. Setting `"strict_gas": false`
on a non-reference runner turns its gas differences into notes on stderr.

Before using a result, check that every expected runner has a `status: "ok"`
row, that `engines_checked` matches the configured count and is at least two,
and that `parity_ok` is true for each expected workload. A runner error can
leave `parity_all_passed` true, even with no peer comparison. Earlier cold
samples and warm results are outside this cross-runner check.

For the two-runner arithmetic example, check the new report before comparing
times. This checks both rows for successful execution and matching gas and
output, including when someone has relaxed the gas check.

```sh
python3 - <<'PY'
import json
from pathlib import Path

report = json.loads(Path("cli-report.json").read_text())
rows = report["results"]
expected = {"guillotine-zig", "revm-v43"}
if len(rows) != 2 or {r["engine"] for r in rows} != expected:
    raise SystemExit("Missing or unexpected runner")
if any(r["workload"] != "arithmetic" or r["status"] != "ok" or not r["success"] for r in rows):
    raise SystemExit("Incomplete or unsuccessful arithmetic run")
if len({(r["gas_used"], r["output_sha256"]) for r in rows}) != 1:
    raise SystemExit("Gas or output mismatch")
print("Both reported cold results match")
PY
```

## Runner differences and input limits

| Runner | Execution path |
|---|---|
| [guillotine-zig](runners/guillotine-zig/main.zig) | Direct Zig module |
| [guillotine-rs](runners/guillotine-rs/src/main.rs) | Rust over the Guillotine C ABI |
| [guillotine-python](runners/guillotine-python/cli.py) | Python 3 with `ctypes` |
| [guillotine-bun](runners/guillotine-bun/cli.ts) | Bun using the [TypeScript SDK](../../sdks/typescript/README.md) |
| [revm-v43](runners/revm-cli/src/main.rs) | BlueAlloy revm, pinned in [Cargo.lock](runners/revm-cli/Cargo.lock) |
| [evm2-nightly-tco](runners/evm2-cli/src/main.rs) | Alloy evm2. The runner prints this label regardless of build flags. |
| [tevm-bun](runners/tevm-bun/cli.ts) | `@evmts/zevm` NativeNode JSON-RPC. The timer surrounds `eth_call` and gas comes from `eth_estimateGas`. |

Bun scripts can also be compiled with `bun build --compile`. Use distinct
config names such as `guillotine-bun-aot` and `tevm-bun-aot` for those binaries.
Both scripts accept `CLI_ENGINE_NAME` to set their own output label.

- Use positive integers for `--internal-runs` (default 1). Zero skips the
  measured loop and can produce an invalid result, including `NaN` in revm.
- Use only the checked-in `CANCUN` and `OSAKA` fixture labels. The Guillotine,
  revm and evm2 runners select Cancun only for the exact string `CANCUN` and
  otherwise select Osaka, even for `PRAGUE` or a typo. The evm2 CLI also
  ignores `block.chain_id`.
- The TEVM runner uses NativeNode defaults for block context and fork.
  Treat it as a separate RPC comparison, particularly for `snailtracer`,
  the suite's Cancun fixture.
