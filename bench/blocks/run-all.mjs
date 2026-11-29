#!/usr/bin/env node
// Build from the repository root before running this script:
//   zig build bench-blocks-build
//   RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/revm/Cargo.toml
//   RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/evm2/Cargo.toml
//   RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/ethrex/Cargo.toml
//   go -C bench/blocks/runners/geth build -mod=readonly -o target/blocks-geth ./cmd/geth
//   go -C bench/blocks/runners/geth build -mod=readonly -o target/blocks-gevm ./cmd/gevm
//
// Usage: node bench/blocks/run-all.mjs [--bundle PATH] [--iterations N] [--warmup N]

import { spawnSync } from 'node:child_process';
import { accessSync, constants, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../', import.meta.url));
const manifest = JSON.parse(readFileSync(new URL('manifest.json', import.meta.url), 'utf8'));
const defaultBundle = resolve(root, '.cache/mainnet-blocks/26498000-26498099.json');
const bins = [
  ['guillotine', 'zig-out/bin/guillotine-bench-blocks'],
  ['revm', 'bench/blocks/runners/revm/target/release/blocks-revm'],
  ['evm2', 'bench/blocks/runners/evm2/target/release/blocks-evm2'],
  ['ethrex', 'bench/blocks/runners/ethrex/target/release/blocks-ethrex'],
  ['geth', 'bench/blocks/runners/geth/target/blocks-geth'],
  ['gevm', 'bench/blocks/runners/geth/target/blocks-gevm'],
];

function normalize(engine, row) {
  const stats = {
    engine,
    cold: row.cold_total_ms ?? row.cold_ms,
    warm: row.warm_median_ms,
    perBlock: row.warm_per_block_ms ?? row.ms_per_block,
    mgas: row.warm_mgas_per_sec ?? row.mgas_per_sec,
    txPerSec: row.warm_tx_per_sec ?? row.txs_per_sec,
    verified: row.verified_txs ?? row.exact_matches,
    total: row.total_txs ?? row.transactions,
    gas: row.total_gas_used ?? row.actual_gas_total,
  };
  if (
    stats.verified !== manifest.total_transactions ||
    stats.verified !== stats.total ||
    stats.gas !== manifest.total_gas_used
  ) {
    throw new Error(`expected ${manifest.total_transactions} exact receipts and ${manifest.total_gas_used} gas, got ${stats.verified}/${stats.total} and ${stats.gas} gas`);
  }
  if ((row.engine !== undefined && row.engine !== engine) ||
      [stats.cold, stats.warm, stats.perBlock, stats.mgas, stats.txPerSec].some(
        (value) => !Number.isFinite(value) || value <= 0,
      )) {
    throw new Error('invalid runner stats');
  }
  return stats;
}

function leaderboard() {
  const { values } = parseArgs({
    options: {
      bundle: { type: 'string', default: defaultBundle },
      iterations: { type: 'string', default: '5' },
      warmup: { type: 'string', default: '1' },
    },
  });
  for (const name of ['iterations', 'warmup']) {
    const value = values[name];
    if (!/^\d+$/.test(value) || !Number.isSafeInteger(Number(value)) ||
        (name === 'iterations' && Number(value) === 0)) {
      throw new Error(`invalid --${name}: ${value}`);
    }
  }
  const bundle = resolve(values.bundle);
  accessSync(bundle, constants.R_OK);
  const dir = mkdtempSync(join(tmpdir(), 'guillotine-blocks-'));
  const rows = [];
  try {
    for (const [engine, relativePath] of bins) {
      const bin = resolve(root, relativePath);
      try {
        accessSync(bin, constants.X_OK);
      } catch (error) {
        if (error.code === 'ENOENT') {
          process.stderr.write(`Skipping ${engine}: build ${relativePath} first\n`);
          continue;
        }
        throw error;
      }

      const out = join(dir, `${engine}.json`);
      try {
        const result = spawnSync(
          bin,
          ['--bundle', bundle, '--iterations', values.iterations, '--warmup', values.warmup, '--json', out],
          { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] },
        );
        if (result.error) throw result.error;
        if (result.status !== 0) {
          if (result.stdout) process.stderr.write(result.stdout);
          throw new Error(`runner exited with ${result.signal ?? result.status}`);
        }
        rows.push(normalize(engine, JSON.parse(readFileSync(out, 'utf8'))));
      } catch (error) {
        console.error(`${engine}: ${error.message}`);
        process.exitCode = 1;
      }
    }
  } finally {
    rmSync(dir, { recursive: true });
  }

  if (rows.length === 0) throw new Error('no built runner verified the bundle');
  rows.sort((a, b) => a.warm - b.warm);
  console.log('| Engine | Exact receipts | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s |');
  console.log('| --- | ---: | ---: | ---: | ---: | ---: | ---: |');
  const count = new Intl.NumberFormat('en-US', { maximumFractionDigits: 0 });
  for (const row of rows) {
    console.log(`| ${row.engine} | ${count.format(row.verified)}/${count.format(row.total)} | ${row.cold.toFixed(2)} | ${row.warm.toFixed(2)} | ${row.perBlock.toFixed(2)} | ${row.mgas.toFixed(2)} | ${count.format(row.txPerSec)} |`);
  }
}

try {
  leaderboard();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
