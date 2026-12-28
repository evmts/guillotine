# Ethereum Execution Specs

This directory contains the Ethereum execution specification tests for Guillotine EVM.

## Official EEST state tests (`eest_runner.zig`)

`specs/eest_runner.zig` runs the official **pre-filled** Ethereum Execution Spec
Tests `state_tests/**/*.json` fixtures. A case passes only when the post-state
Merkle Patricia Trie root equals `post[fork][i].hash` and the RLP logs hash
equals `post[fork][i].logs`. It does not read the legacy `:asm` / `:yul`
fillers that the sections below describe.

### Fetch the fixtures

```bash
scripts/fetch-eest-fixtures.sh             # latest ethereum/execution-specs "tests@v*" release
EEST_RELEASE_TAG='tests@v21.0.3' scripts/fetch-eest-fixtures.sh
EEST_CACHE_DIR=/shared/cache scripts/fetch-eest-fixtures.sh --print-dir
```

The script downloads `fixtures.tar.gz`, checks it against the SHA-256 digest
that GitHub publishes for the asset, and extracts only `fixtures/state_tests`.
A `STAMP` file records the tag and digest, so a second run for the same release
downloads nothing. The cache directory ignores itself in version control.

```
.cache/eest-fixtures/
├── current -> tests_v21.0.3
└── tests_v21.0.3/
    ├── STAMP                                  tag, asset, sha256
    └── fixtures/state_tests/
        ├── for_frontier/ … for_osaka/         one tree per fork the tests were filled for
        │   └── <fork>/<eip or suite>/…/*.json
        └── for_amsterdam/                     skipped: fork not implemented
```

### Run

The runner is a standalone executable that imports the `evm` and `crypto`
modules. Every option is an environment variable with an equivalent flag; the
flag wins.

| Variable | Flag | Meaning |
| --- | --- | --- |
| `EEST_FIXTURES_DIR` | `--fixtures=<dir>` | Fixture root. Default `.cache/eest-fixtures/current/fixtures/state_tests`. |
| `EEST_FORK` | `--fork=<a,b>` | Run only these forks. Unset runs Frontier through Osaka. |
| `EEST_FILTER` | `--filter=<text>` | Substring of `<file>::<test name>`. |
| `EEST_REPORT_JSON` | `--report=<path>` | Write the JSON summary. |
| `EEST_JOBS` | `--jobs=<n>` | Worker processes. Default: CPU count. `0` runs in-process. |
| `EEST_TIMEOUT_SECS` | `--timeout=<secs>` | Per-case limit for worker processes. Default 600. |
| `EEST_VERBOSE` | `--verbose` | Print every failure and keep worker stderr. |

```bash
eest-runner --fork=Cancun,Prague --report=eest.json
eest-runner --filter='eip3855_push0' --verbose
eest-runner --filter='push0_contracts.json::test_push0_contracts[fork_Shanghai-state_test-key_sstore]' --jobs=0 --verbose
```

Exit code `0` means every case passed, `1` means at least one failure, `2`
means a usage error (missing fixtures, unknown fork, nothing matched).

Fork names follow the fixtures: `Frontier`, `Homestead`, `TangerineWhistle`
(`EIP150`), `SpuriousDragon` (`EIP158`), `Byzantium`, `Constantinople`,
`ConstantinopleFix` (`Petersburg`), `Istanbul`, `Berlin`, `London`, `Paris`
(`Merge`), `Shanghai`, `Cancun`, `Prague`, `Osaka`. Posts for any other fork
(`Amsterdam`, `BPO*`) are counted under `skipped_forks`.

### Build wiring

`build.zig` belongs to another lane. Contract 3 maps onto the runner as follows:

```zig
const eest_mod = b.createModule(.{
    .root_source_file = b.path("specs/eest_runner.zig"),
    .target = target,
    .optimize = optimize,
});
eest_mod.addImport("evm", modules.evm_mod);
eest_mod.addImport("crypto", modules.crypto_mod);
const eest_exe = b.addExecutable(.{ .name = "eest-runner", .root_module = eest_mod, .use_llvm = true });
if (bn254_lib) |bn254| eest_exe.linkLibrary(bn254);
eest_exe.linkLibC();

const run_eest = b.addRunArtifact(eest_exe);
if (b.option([]const u8, "spec-fork", "EEST fork(s)")) |fork| run_eest.addArg(b.fmt("--fork={s}", .{fork}));
if (test_filter) |filter| run_eest.addArg(b.fmt("--filter={s}", .{filter}));
if (b.option([]const u8, "spec-report", "EEST JSON report path")) |path| run_eest.addArg(b.fmt("--report={s}", .{path}));
b.step("state-tests", "Run official EEST state tests").dependOn(&run_eest.step);
```

`b.addTest` on the same module runs the runner's unit tests (RLP, trie, hex,
intrinsic gas, blob fee, signature decoding).

### What one case does

```
post[fork][i]
   │
   ├─ load `pre` into a fresh Database (balance, nonce, code, storage;
   │  a Prague 0xef0100 designator becomes Account.delegated_address)
   ├─ select data / gasLimit / value / access list by `indexes`
   ├─ validate the transaction ──► TransactionException or valid
   │     type gating, intrinsic gas, EIP-7623 floor, nonce, initcode size,
   │     EIP-7825 gas cap, block gas limit, blob count and fees, signature
   │     ranges and chain id (from `txbytes`), EIP-1559 fees, balance, EIP-3607
   │
   ├─ expectException set?  the raised exception must be one of the listed
   │                        alternatives, and the untouched pre-state must
   │                        hash to `hash`
   └─ valid transaction:
        buy gas, bump nonce ─► warm sender / target / precompiles / coinbase /
        access list ─► EIP-7702 authorizations ─► Evm(fork).inner_call ─►
        refund cap (1/2, 1/5 from London) ─► EIP-7623 floor ─► sender refund ─►
        coinbase tip (EIP-1559 burn) ─► apply SELFDESTRUCT records ─►
        EIP-161 empty-account deletion
   ▼
stateRoot = MPT(keccak(address) → rlp[nonce, balance, storageRoot, codeHash])
logsHash  = keccak(rlp([[address, [topics], data], …]))
```

The runner computes both hashes itself: `Database.get_state_root` trusts the
stored `storage_root` field instead of the storage slots, and `src/trie` is not
exported by the `evm` module.

The runner owns the transaction layer because `Evm.call` does not implement it
(it charges a flat 21000 or 53000, ignores calldata, access lists, blobs,
authorizations, the upfront balance check, selfdestruct and EIP-161). Three
choices follow from the EVM's current interface:

- A message call that spends exactly its intrinsic gas and targets an account
  with no code is applied by the runner, because `Evm.inner_call` rejects a
  call that carries zero gas.
- A create transaction passes `gas + 32000` because `inner_call` charges the
  CREATE gas itself.
- EIP-161 uses `Evm.touched_addresses`, which also records read-only accesses
  (`BALANCE`, `EXTCODE*`). An empty pre-state account that a transaction only
  reads is therefore deleted.

### Failure reasons

Each failing case gets one reason, the first that applies:

| Reason | Meaning |
| --- | --- |
| `expected_exception_not_raised` | Fixture expects an invalid transaction; the runner accepted it. |
| `wrong_exception` | Rejected, but with an exception the fixture does not list. |
| `unexpected_tx_rejection` | A valid transaction was rejected. |
| `status_mismatch` | Receipt status differs from the EVM result. |
| `gas_used_mismatch` | Receipt `cumulativeGasUsed` differs. |
| `account_missing`, `unexpected_account` | Account set differs from `post.state`. |
| `nonce_mismatch`, `code_mismatch`, `storage_mismatch`, `balance_mismatch` | First differing field against `post.state`. |
| `state_root_mismatch_unexplained` | Accounts equal `post.state` but the root differs. A non-zero count is a runner bug. |
| `logs_hash_mismatch` | State root matches, logs hash differs. |
| `crash`, `timeout` | The worker process died or exceeded the limit on this case. |
| `runner_error`, `fixture_error` | An error inside the runner, or a fixture the strict parser rejects. |

### Process model

```
parent ──spawn──► worker 0 ──┐   each worker owns files where index % jobs == shard
        ──spawn──► worker 1 ──┤   and streams one line per case on stdout:
        ──spawn──► worker N ──┘   F file · S case start · P pass · X fail · K skip · D file done · E end

worker dies or exceeds the limit on case k  ─►  parent records `crash` / `timeout` for k
                                             ─►  restarts the worker at case k + 1
```

A crash or a hang in the EVM costs one case, never the run. Workers run on a
1 GiB stack because the EVM recurses once per call depth. Debug builds use
`std.heap.DebugAllocator` and report `leak_check` (`clean` or `leaked`).

### Results (2026-11-25)

`tests@v21.0.3` (sha256 `46bd48fb…04fd24`, pinned in
`scripts/fetch-eest-fixtures.sh`), 10,693 files, ReleaseFast: every one of the
66,652 cases passes with fusion on and with fusion off
(`-Devm-enable-fusion=false`), with no failures and no crashes. CI runs both
modes and fails unless the report shows 66,652 / 66,652.

| Fork | Cases | Fusions ON pass | Fusions OFF pass | Fail | Pass % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Frontier | 813 | 813 | 813 | 0 | 100.00 |
| Homestead | 883 | 883 | 883 | 0 | 100.00 |
| TangerineWhistle | 881 | 881 | 881 | 0 | 100.00 |
| SpuriousDragon | 961 | 961 | 961 | 0 | 100.00 |
| Byzantium | 2,332 | 2,332 | 2,332 | 0 | 100.00 |
| ConstantinopleFix | 2,525 | 2,525 | 2,525 | 0 | 100.00 |
| Istanbul | 2,652 | 2,652 | 2,652 | 0 | 100.00 |
| Berlin | 3,593 | 3,593 | 3,593 | 0 | 100.00 |
| London | 3,874 | 3,874 | 3,874 | 0 | 100.00 |
| Paris | 3,889 | 3,889 | 3,889 | 0 | 100.00 |
| Shanghai | 4,088 | 4,088 | 4,088 | 0 | 100.00 |
| Cancun | 11,578 | 11,578 | 11,578 | 0 | 100.00 |
| Prague | 13,919 | 13,919 | 13,919 | 0 | 100.00 |
| Osaka | 14,664 | 14,664 | 14,664 | 0 | 100.00 |
| **Total** | **66,652** | **66,652** | **66,652** | **0** | **100.00** |

16,907 Amsterdam posts are skipped because the fork is not implemented.

The first baseline (2026-11-22) passed 12,500 of 66,652 (18.75%); the commit
history records the fixes since then. The last 311 failures closed with
RETURN/REVERT size-0 handling, the pre-SELFDESTRUCT touch, EXP gas, BLOCKHASH
served from ancestor hashes, and per-fork opcode gating that also covers fusions.

### JSON report

```json
{
  "schema": "guillotine-eest-report/v1",
  "release": "tests@v21.0.3",
  "totals": { "files": 0, "cases": 0, "passed": 0, "failed": 0, "skipped": 0 },
  "forks": {
    "Cancun": {
      "passed": 0, "failed": 0,
      "failure_reasons": { "gas_used_mismatch": 0 },
      "suites": { "cancun/eip4844_blobs": { "passed": 0, "failed": 0 } }
    }
  },
  "skipped_forks": { "Amsterdam": 0 },
  "failure_reasons": {
    "gas_used_mismatch": {
      "count": 0,
      "examples": [ { "fork": "", "file": "", "test": "", "index": 0, "detail": "" } ]
    }
  },
  "leak_check": "clean"
}
```

The report also carries `fixtures_dir`, `fork_filter`, `test_filter`,
`optimize`, `jobs` and `duration_ms`. Each reason keeps its first five examples.

## Legacy filler specs

Use a source checkout with the [build prerequisites](../README.md#compiling--developing).
Initialize the `specs/execution-specs` submodule listed in
[.gitmodules](../.gitmodules) at the revision pinned by Guillotine. From the
repository root, check that the example fixture is readable.

```bash
test -r specs/execution-specs/tests/eest/static/state_tests/stSLoadTest/sloadGasCostFiller.json
```

The check exits silently with status 0 on success. If it fails, verify the
working directory and update the submodule to the pinned revision. The
download for `zig build state-tests` puts pre-filled fixtures in a separate cache.

Select a case by passing a substring of its Zig test name directly to the
build, before any `--`. This example selects the `sloadGasCost` test.

```bash
zig build specs -Dtest-filter=sloadGasCost
```

To run the full set of registered legacy tests, use `zig build specs`.
[cases/root.zig](cases/root.zig) imports generated Zig tests. Each wrapper
reads its filler JSON at runtime, looks up the named case and passes it to
[runner.zig](runner.zig). The Bun runner has its own step, described in
[Bun filler runner](#bun-filler-runner).

Avoid using `-Dspec-max-files` or `-Dspec-skip-files` to bound a run. The build
sets `MAX_SPEC_FILES` and `SKIP_SPEC_FILES`, but the Zig runner does not use
them to select tests.

### Bun filler runner

The Bun runner executes a subset of legacy JSON fillers using the TypeScript
SDK and a native Guillotine build. Use the official EEST runner above for
the full state-test corpus.

From the repository root, install the SDK dependencies and run the regression
tests against a local shared library or a matching native prebuild.

```sh
bun install --cwd=sdks/typescript --frozen-lockfile
bun test ./specs/bun-runner/runner-validation.test.ts ./specs/bun-runner/post-state-validation.test.ts
```

The regression suite creates its own fixtures and checks balances, code and
storage after native calls and simulation. To run a selection of upstream
fillers too, initialize the pinned `specs/execution-specs` submodule and run

```sh
SPEC_PATTERN='TransactionSendingToEmptyFiller.json' zig build specs-bun
```

The runner searches `specs/execution-specs/tests` recursively. Set `SPEC_DIR`
to an absolute path to use a different fixture directory. `SPEC_PATTERN`
matches JSON filenames. `TEST_FILTER` selects a substring of a fixture name
or relative path. `-Dspec-max-files=N` limits the number of matching files.
The Zig target runs the regression suite and searches all matching files by
default. Running `ethereum-specs.test.ts` directly defaults to 100 files.

Each expectation runs in a fresh EVM per selected fork. The runner checks
the specified balances, nonces, bytecode and storage against committed state,
including rollback after a revert. It supports single-variant transactions,
raw bytecode, and Shanghai through Osaka. A missing network selector defaults
to Osaka. Assembly, unsupported fields or selectors, missing state checks
and empty selections fail explicitly.
