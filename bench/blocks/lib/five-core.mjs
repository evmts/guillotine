// Result contract of bench/blocks/bench-5core.mjs: which number may be called Cold, and when a row is verified.
//
// A replay runner reports a Cold time. It is the time of a cold first pass only when the runner ran one before
// anything warmed its caches. With `--warmup 0` the Guillotine runner used to report its last (warmed) timed
// replay under that name, and the revm runner its warm median. This module never repeats a number it cannot
// tie to a cold pass: such a number becomes `null` and the row says why.

export const SCHEMA_VERSION = 2;
export const DEFAULT_WARMUP = 1;

/** Sources that tie `cold_ms` to a replay that started with empty caches. */
export const COLD_WITNESSED = new Set(["warmup_pass", "first_timed_pass"]);

const count = (flag, text) => {
  if (!/^\d+$/.test(String(text)) || !Number.isSafeInteger(Number(text))) throw new Error(`${flag} needs a whole number, got ${JSON.stringify(text)}`);
  return Number(text);
};

/** Parse the command line. `--warmup` defaults to 1: every runner then times a cold pass before its warm passes. */
export function parseArgs(argv, defaults = {}) {
  const opts = { bundles: [], iterations: 3, warmup: DEFAULT_WARMUP, core1: null, cores5: null, outFile: null, zigBinDir: null, blocksBinDir: null, ...defaults };
  for (let i = 0; i < argv.length; i++) {
    const flag = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${flag} needs a value`);
      return argv[++i];
    };
    if (flag === "--bundle") opts.bundles.push(value());
    else if (flag === "--iterations") opts.iterations = count(flag, value());
    else if (flag === "--warmup") opts.warmup = count(flag, value());
    else if (flag === "--core1") opts.core1 = value();
    else if (flag === "--cores5") opts.cores5 = value();
    else if (flag === "--out") opts.outFile = value();
    else if (flag === "--zig-bin-dir") opts.zigBinDir = value();
    else if (flag === "--blocks-bin-dir") opts.blocksBinDir = value();
    else throw new Error(`Unknown arg: ${flag}`);
  }
  if (opts.iterations < 1) throw new Error("--iterations must be at least 1");
  return opts;
}

/**
 * Where a runner's Cold number comes from.
 *
 * A runner that writes `cold_source` is believed. A runner that does not (evm2, revm) is believed only when this
 * script asked it for a warmup pass, and the row is marked as resting on the request, not on a witness.
 * With `--warmup 0` and no witness there is no evidence of a cold pass, so there is no Cold number.
 */
export function coldEvidence(raw, warmup) {
  const source = raw.cold_source;
  if (typeof source === "string") {
    if (COLD_WITNESSED.has(source)) return { source, witnessed: true, usable: true };
    return { source: "unavailable", witnessed: true, usable: false, reason: `runner reports cold_source=${source}` };
  }
  if (warmup >= 1) return { source: "warmup_pass_requested", witnessed: false, usable: true };
  return { source: "unavailable", witnessed: false, usable: false, reason: "--warmup 0 and the runner names no cold pass" };
}

const pick = (raw, ...names) => {
  for (const name of names) if (raw[name] !== undefined && raw[name] !== null) return raw[name];
  return undefined;
};

/**
 * Compare a runner result with the bundle's own totals: transaction count, exact (status and gas) matches and
 * total gas. Two counters of one result that agree with each other prove nothing; each must equal the corpus.
 */
export function checkParity(raw, bundle) {
  const reasons = [];
  const txs = bundle.total_transactions;
  const gas = bundle.total_gas_used;
  if (!Number.isInteger(txs) || txs <= 0 || !Number.isInteger(gas) || gas <= 0) {
    return { ok: false, reasons: ["bundle has no total_transactions / total_gas_used to check against"], evidence: "none" };
  }
  const want = (name, value, expected) => {
    if (value !== expected) reasons.push(`${name} ${value} != corpus ${expected}`);
  };
  const perTx = raw.exact_matches !== undefined;
  if (perTx) {
    for (const name of ["transactions", "exact_matches", "status_matches", "gas_matches"]) want(name, raw[name], txs);
    want("actual_gas_total", raw.actual_gas_total, gas);
    want("expected_gas_total", raw.expected_gas_total, gas);
  } else {
    want("total_txs", raw.total_txs, txs);
    want("verified_txs", raw.verified_txs, txs);
    want("total_gas_used", raw.total_gas_used, gas);
  }
  return { ok: reasons.length === 0, reasons, evidence: perTx ? "per_transaction_counters" : "runner_summary" };
}

// A time is a measurement only when it is a finite number above zero; anything else is "not measured".
const round = (value, places) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? Number(value.toFixed(places)) || null : null);

/** One result row. Timings appear only for a row whose parity equals the corpus. */
export function normalizeRow(cfg, raw, bundle, opts, wallSec) {
  const head = { id: cfg.id, label: cfg.label, family: cfg.family, cores: cfg.cores, keccak_cache: cfg.keccak_cache, wall_sec: wallSec };
  const parity = checkParity(raw, bundle);
  const verified = pick(raw, "exact_matches", "verified_txs") ?? null;
  const totalTxs = pick(raw, "transactions", "total_txs") ?? null;
  const totalGas = pick(raw, "actual_gas_total", "total_gas_used") ?? null;
  if (!parity.ok) {
    return { ...head, status: "parity_failed", reason: parity.reasons.join("; "), verified_txs: verified, total_txs: totalTxs, total_gas: totalGas,
             expected_txs: bundle.total_transactions ?? null, expected_gas: bundle.total_gas_used ?? null, parity_ok: false, parity_evidence: parity.evidence };
  }
  const cold = coldEvidence(raw, opts.warmup);
  const coldMs = cold.usable ? round(pick(raw, "cold_total_ms", "cold_ms"), 2) : null;
  // A lone timed replay that is also the cold pass is not a warm sample.
  const warmIsCold = raw.warm_includes_cold_pass === true || (!cold.witnessed && opts.warmup === 0 && opts.iterations === 1);
  const warmMs = warmIsCold ? null : round(pick(raw, "warm_median_ms", "warm_ms"), 2);
  const mgas = (ms) => round(totalGas / 1e6 / (ms / 1000), 1);
  return {
    ...head,
    status: "ok",
    cold_ms: coldMs,
    cold_mgas: coldMs === null ? null : mgas(coldMs),
    cold_source: cold.source,
    cold_witnessed: cold.witnessed,
    ...(cold.usable ? {} : { cold_unavailable_reason: cold.reason }),
    warm_ms: warmMs,
    warm_mgas: warmMs === null ? null : mgas(warmMs),
    ...(warmIsCold ? { warm_unavailable_reason: "the only timed replay is the cold pass" } : {}),
    // Without a warmup pass, a runner that names no warm-pass count times its first (cold) pass among the warm ones.
    ...(opts.warmup === 0 && !warmIsCold && raw.warm_passes === undefined ? { warm_may_include_cold_pass: true } : {}),
    txs_per_sec: warmMs === null ? null : Math.round(totalTxs / (warmMs / 1000)),
    verified_txs: verified,
    total_txs: totalTxs,
    total_gas: totalGas,
    expected_txs: bundle.total_transactions,
    expected_gas: bundle.total_gas_used,
    parity_ok: true,
    parity_evidence: parity.evidence,
  };
}

/**
 * Read a five-core result file of any age. A file written before schema 2 records no warmup count and no cold
 * source, and the script that wrote it defaulted to `--warmup 0`. Its Cold numbers are kept under
 * `legacy_cold_ms` / `legacy_cold_mgas` for the record and removed from `cold_ms` / `cold_mgas`, so nothing
 * downstream can print them as Cold. Its warm numbers are kept: with no warmup they include the first pass.
 */
export function segregateLegacy(doc) {
  if (!doc || typeof doc !== "object" || !Array.isArray(doc.bundles)) return doc;
  if (doc.schema_version >= SCHEMA_VERSION && Number.isInteger(doc.warmup)) return doc;
  const bundles = doc.bundles.map((bundle) => ({
    ...bundle,
    configs: (bundle.configs || []).map((row) => {
      if (row.status !== "ok") return row;
      const { cold_ms: legacyMs = null, cold_mgas: legacyMgas = null, ...rest } = row;
      return { ...rest, cold_ms: null, cold_mgas: null, cold_source: "legacy_unwitnessed", cold_witnessed: false, legacy_cold_ms: legacyMs, legacy_cold_mgas: legacyMgas };
    }),
  }));
  return {
    ...doc,
    bundles,
    legacy: {
      cold_evidence: "none",
      reason: "written before schema 2 by a runner that defaulted to --warmup 0: the Guillotine rows reported the last warmed timed replay as Cold, the revm row its warm median; the warm medians include the first pass",
    },
  };
}
