# Full-Chain Historical Ethereum Replay in `revm` (MANUAL-ONLY)

> **DO NOT RUN AUTOMATICALLY.** Replaying the entire Ethereum mainnet history from block `0` (Frontier, July 2015) through tip (Osaka, 26.5M+ blocks, >2.7B transactions) is a rare, ultra-expensive macro benchmark intended to be triggered **strictly manually** on dedicated bare-metal hardware (`nyc-01` / `nyc-02` with local archive/Reth data).

## Safety Gates

1. **Dual Runtime Gate:** The binary refuses to execute unless **both** `CONFIRM_FULL_CHAIN_REPLAY=1` and `--i-know-full-chain-is-expensive` are explicitly set.
2. **Zero Automated Triggers:** Excluded from root `Cargo.toml`, `build.zig`, and all scheduled/push CI workflows. The GitHub Actions workflow [`.github/workflows/full-chain-revm-manual.yml`](../../.github/workflows/full-chain-revm-manual.yml) uses `on: workflow_dispatch` only with an explicit text confirmation input (`YES_RUN_FULL_CHAIN`).
3. **Resumable Checkpointing:** Writes atomic JSON checkpoints every `--checkpoint-every` blocks (default `1000`) with per-hardfork block count, tx count, gas, execution time, and parity mismatch counters so multi-day runs survive restarts.

## Hardfork Schedule Covered

Automatically transitions `revm::primitives::hardfork::SpecId` at canonical Ethereum mainnet activation blocks/timestamps:

`FRONTIER (0)` → `HOMESTEAD (1,150,000)` → `TANGERINE_WHISTLE (2,463,000)` → `SPURIOUS_DRAGON (2,675,000)` → `BYZANTIUM (4,370,000)` → `PETERSBURG (7,280,000)` → `ISTANBUL (9,069,000)` → `BERLIN (12,244,000)` → `LONDON (12,965,000)` → `MERGE (15,537,394)` → `SHANGHAI (ts 1681338455)` → `CANCUN (ts 1710338135)` → `PRAGUE (ts 1746612311)` → `OSAKA (ts 1764798551)` → optional `AMSTERDAM` (`--amsterdam-time`).

## Safe Verification (Does NOT Run Full Chain)

```bash
cargo test --manifest-path bench/full-chain-revm/Cargo.toml
cargo run --release --manifest-path bench/full-chain-revm/Cargo.toml -- --dry-run
```

The tests include a synthetic block. The release command prints JSON with
`status` set to `dry_run_ok`, the requested block range, a reminder about the
manual gate and the hardfork schedule at 14 fixed milestones. Changing the
range does not filter that list.

Use this output to inspect the schedule. The [dry-run branch](src/main.rs)
returns before opening the block stream or loading a checkpoint. Even a
missing `--blocks-jsonl` path can produce `dry_run_ok`. That result tells you
nothing about input validity, receipt parity or whether a run will resume.

Before a manual replay, check that the block file exists and contains the
expected range. Use a fresh checkpoint path for a new dataset. To resume,
confirm that the saved range and input match the earlier run. The loader
accepts a readable checkpoint without comparing its range with the arguments
and starts fresh if it cannot read or decode the file.

A checkpoint saves counters, not EVM state. On resume, the harness re-executes
the completed blocks in the file to rebuild state without counting them again,
so a restart repeats that execution time. Keep the original `--start-block` and
leave the completed blocks in the file.

Blocks accept an optional `difficulty` hex string. Transactions accept an
optional `access_list` of objects with `address` and `storage_keys`. Malformed
hex values stop the run with an error. The stream format does not support blob
hashes or fees, authorization lists, priority fees, ancestor block hashes or
excess blob gas. Blocks that depend on them can report mismatches, or diverge
silently when expected results are absent.

## Manual Invocation (When Ready)

```bash
CONFIRM_FULL_CHAIN_REPLAY=1 ./bench/full-chain-revm/run-manual.sh \
  --blocks-jsonl /data/ethereum-archive/mainnet-0-tip.jsonl \
  --start-block 0 \
  --end-block 26600000 \
  --checkpoint bench/full-chain-revm/checkpoint.json
```
