// Differential oracle for single functions of the baseline. adapters/units.json names them; the types
// decide the words (oracle/unit_main.zig) and the generated cases. No Zig is written per function.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { random } from "./ops.mjs";
import { checkWorktree } from "./oracle.mjs";
import { ask } from "./protocol.mjs";
import { REPO, ROOT, byText, canonical, fail, readJson, repoPath, sha256, sha256File, writeJson } from "./util.mjs";

const NAME = /^[a-z][a-z0-9_]*\.[a-z0-9_]+$/;
const RESERVED = /^(u256|chain|evm|block|rpc)\./;
const DRIVER = ["oracle/unit_main.zig", "oracle/unit_guard.c"];

export function loadUnits(file = path.join(ROOT, "adapters/units.json")) {
  const units = fs.existsSync(file) ? readJson(file) : {};
  for (const [op, at] of Object.entries(units)) {
    if (!NAME.test(op) || RESERVED.test(op)) fail("SCHEMA", `units.json: "${op}" is not a free operation name of the form group.name`);
    target(at);
  }
  return units;
}

/** adapters/unit_cases.json: requests worth asking by name, as `{ op: { "why": "word word" } }`. */
export function loadUnitCases(units, file = path.join(ROOT, "adapters/unit_cases.json")) {
  const all = fs.existsSync(file) ? readJson(file) : {};
  for (const op of Object.keys(all)) if (!units[op]) fail("SCHEMA", `unit_cases.json names ${op}, which is no unit`);
  return all;
}

/** `src/a.zig::Type.fn`, or `module::Type.fn` for a module the build passes to the library. */
function target(at) {
  const m = /^([\w./-]+)::([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)$/.exec(at) ?? fail("SCHEMA", `units.json: "${at}" is not <file or module>::<declaration>`);
  if (m[1].endsWith(".zig")) repoPath(m[1], "units.json");
  return { from: m[1], decl: m[2] };
}

/** The Zig expression for a target. Names that are Zig keywords need quoting, and quoting is always allowed. */
const expression = ({ from, decl }) => `@import(${JSON.stringify(from)})${decl.split(".").map((d) => `.@"${d}"`).join("")}`;

/**
 * The compiler command of the project's own library build, from `zig build --verbose`. Its module
 * graph, generated options and C libraries are the project's, not a copy that could drift.
 */
export function readCommand(text, root) {
  const line = text.split("\n").find((l) => l.includes(" build-lib ") && l.includes(`-Mroot=${root}`)) ?? text.split("\n").find((l) => l.includes(" build-lib ") && l.includes(`${path.sep}${root} `) && l.includes("-Mroot="));
  if (!line) fail("ORACLE", `zig build --verbose shows no library build of ${root}`);
  if (/["'\\]/.test(line)) fail("ORACLE", "the library build command holds quoted words, which this reader does not split");
  return line.replace(/^info\(verbose\): /, "").trim().split(/\s+/);
}

export function unitCommand(words, { main, guard, out, typesOnly }) {
  const args = [];
  let optimized = 0;
  for (let i = 1; i < words.length; i++) {
    const w = words[i];
    if (w === "build-lib") args.push("build-exe");
    else if (w.startsWith("-Mroot=")) args.push(`-Mroot=${main}`);
    else if (w === "--name") i++;
    else if (["-static", "-dynamic", "--listen=-", "-fstrip"].includes(w)) continue;
    else if (/^-(O|soname|install_name)/.test(w)) { if (/^-O(fast|ReleaseFast)$/.test(w)) { optimized++; args.push(w === "-Ofast" ? "-Osafe" : "-OReleaseSafe"); } else if (w.startsWith("-O")) args.push(w); }
    else if (typesOnly && w === "-fllvm") args.push("-fno-llvm", "-fno-lld");
    else if (typesOnly && w.startsWith("-flto")) continue;
    else args.push(w);
  }
  if (!optimized) fail("ORACLE", "the library build is not optimized");
  return [...args, ...(typesOnly ? [] : ["-fsanitize-coverage-trace-pc-guard"]), guard, `-femit-bin=${out}`];
}

/**
 * Each kind of type written and read back by a function that returns its argument, plus the three ways
 * a call can answer without a value. Returns what went wrong.
 */
export function checkDriver({ zig, dir }) {
  const work = path.join(dir, "driver"), from = path.join(ROOT, "tests/unit_types.zig");
  fs.rmSync(work, { recursive: true, force: true });
  fs.mkdirSync(work, { recursive: true });
  for (const f of [path.join(ROOT, DRIVER[0]), from]) fs.copyFileSync(f, path.join(work, path.basename(f)));
  const names = [...fs.readFileSync(from, "utf8").matchAll(/^pub (?:inline )?fn (\w+)/gm)].map((m) => m[1]);
  fs.writeFileSync(path.join(work, "ops.zig"), `const t = @import("unit_types.zig");\npub const ops = .{\n${names.map((n) => `    .{ "t.${n}", t.${n} },\n`).join("")}};\n`);
  const out = path.join(work, "units");
  for (const [cmd, args] of [["clang", ["-O2", "-std=c17", "-c", path.join(ROOT, DRIVER[1]), "-o", path.join(work, "guard.o")]], [zig, ["build-exe", "-OReleaseSafe", "-lc", "-fsanitize-coverage-trace-pc-guard", path.join(work, "unit_main.zig"), path.join(work, "guard.o"), `-femit-bin=${out}`]]]) {
    const r = spawnSync(cmd, args, { cwd: work, encoding: "utf8", maxBuffer: 2 ** 26 });
    if (r.status !== 0) fail("ORACLE", `${path.basename(cmd)} failed: ${r.stderr.trim().slice(0, 1500)}`);
  }
  const types = describeUnits(out), wrong = [];
  let cases = 0;
  for (const op of Object.keys(types)) {
    if (op === "t.fixed") { if (types[op] !== "generic") wrong.push(`${op} is not refused`); continue; }
    const asked = unitCases(op, types[op], { count: 600, seed: 3, words: { ints: [200n], bytes: [] }, edges: (wave) => ask([out, "edges"], wave, { name: "edges" }) });
    cases += asked.length;
    ask([out], asked, { name: "driver" }).forEach((got, i) => { const want = expected(op.slice(2), asked[i].args); if (got !== want) wrong.push(`${op} ${asked[i].args.join(" ")}: ${got}, expected ${want}`); });
  }
  return { cases, wrong };
}
function expected(name, args) {
  const n = parseInt(args[0], 16), pairs = (size) => { const out = []; for (let i = 1; i < args.length; i += size(i)) out.push(args.slice(i, i + size(i)).join(" ")); return ["ok", args[0], ...out.sort(byText)].join(" "); };
  switch (name) {
    case "floats": return `ok ${args.map((w) => { const e = w.length === 16 ? 0x7ff0000000000000n : 0x7f800000n, v = BigInt(`0x${w}`) & (w.length === 16 ? (1n << 63n) - 1n : (1n << 31n) - 1n); return v > e ? (w.length === 16 ? "7ff8000000000000" : "7fc00000") : w; }).join(" ")}`;
    case "table": return pairs((i) => (args[i + 1] === "1" ? 3 : 2));
    case "dropped": return "err PANIC";
    case "greedy": return "err OUT_OF_MEMORY";
    case "stored": case "ordered": return pairs(() => 2);
    case "doubled": return `ok - ${((n * 2) % 2 ** 32).toString(16).padStart(8, "0")}`;
    case "guarded": case "checked": return n > 200 ? "err TOO_LARGE_FOR_THIS" : `ok ${args[0]}`;
    case "increment": return n === 255 ? "err PANIC" : `ok ${(n + 1).toString(16).padStart(2, "0")}`;
    default: return `ok ${args.join(" ")}`;
  }
}

let libraryCommand;
/**
 * Build an oracle for `ops`, ReleaseSafe: the baseline's checks stay on, so a call outside a
 * function's contract panics and is known as such instead of answering at random.
 */
export function buildUnits({ ops, units, config, modules, zig, dir, typesOnly = false }) {
  if (!zig) fail("TOOLCHAIN", "set ZIG to the pinned Zig compiler");
  const list = Object.fromEntries(ops.map((o) => [o, units[o] ?? fail("USAGE", `units.json does not name ${o}`)]));
  checkWorktree(modules);
  const cc = process.env.CC || "clang";
  const digest = sha256(canonical({ list, cc, compiler: sha256File(zig), harness: sha256File(path.join(ROOT, "lib/units.mjs")), baseline: config.baseline, typesOnly, driver: DRIVER.map((f) => sha256File(path.join(ROOT, f))) }));
  const work = path.join(dir, digest.slice(0, 16)), out = path.join(work, "units"), file = `${out}.receipt.json`;
  if (fs.existsSync(file) && fs.existsSync(out)) { const r = readJson(file); if (r.digest === digest && r.sha256 === sha256File(out)) return { file: out, receipt: r }; }
  fs.rmSync(work, { recursive: true, force: true });
  fs.mkdirSync(work, { recursive: true });
  // The driver becomes the root of the build. Links let it import any file of the baseline by path.
  for (const top of new Set(Object.values(list).map((t) => target(t).from).filter((f) => f.endsWith(".zig")).map((f) => f.split("/")[0]))) fs.symlinkSync(path.join(REPO, top), path.join(work, top));
  fs.copyFileSync(path.join(ROOT, DRIVER[0]), path.join(work, "unit_main.zig"));
  fs.writeFileSync(path.join(work, "ops.zig"), `pub const ops = .{\n${ops.map((o) => `    .{ "${o}", ${expression(target(list[o]))} },\n`).join("")}};\n${typesOnly ? "pub const types_only = true;\n" : ""}`);
  const run = (cmd, args) => {
    const r = spawnSync(cmd, args, { cwd: REPO, encoding: "utf8", maxBuffer: 2 ** 28 });
    if (r.status !== 0) fail("ORACLE", `${path.basename(cmd)} ${args[0]} failed: ${(r.stderr || String(r.error)).trim().slice(0, 1500)}`);
    return r.stderr;
  };
  const guard = path.join(work, "guard.o");
  run(cc, ["-O2", "-std=c17", "-Wall", "-Wextra", "-Werror", "-c", path.join(ROOT, DRIVER[1]), "-o", guard]);
  // The library is built already, so this only repeats its command. One process asks once.
  // `opda` and FastLZ functions only depend on local Zig sources. Keep the
  // sandbox guard and checked arithmetic while skipping the unrelated Rust link.
  const localOnly = !typesOnly && ops.length > 0 && ops.every((op) =>
    /^src\/layer2\/optimism\/(da_footprint|fast_lz)\.zig$/.test(target(list[op]).from));
  const words = localOnly ? null : (libraryCommand ??= readCommand(run(zig, [...config.oracle.build, "--verbose"]), config.unitRoot));
  const args = localOnly
    ? ["build-exe", "-OReleaseSafe", "-lc", "-fsanitize-coverage-trace-pc-guard", path.join(work, "unit_main.zig"), guard, `-femit-bin=${out}`]
    : unitCommand(words, { main: path.join(work, "unit_main.zig"), guard, out, typesOnly });
  run(zig, args);
  const receipt = { schema: "vibelang-parity-oracle-v1", baseline: config.baseline, zig: config.zig, digest, optimize: "ReleaseSafe", functions: list, command: ["zig", ...args.slice(0, 3), "..."], sha256: sha256File(out) };
  writeJson(file, receipt);
  return { file: out, receipt };
}

/** Parameter types per operation, or a string that says why a function cannot be called. */
export function describeUnits(file) {
  const r = spawnSync(file, ["types"], { encoding: "utf8", maxBuffer: 2 ** 26 });
  if (r.status !== 0) fail("ORACLE", `the unit oracle cannot describe itself: ${r.stderr}`);
  return JSON.parse(r.stdout);
}

/** Numbers and byte strings a baseline file mentions: thresholds, selectors, addresses, keys. */
export function dictionary(source) {
  const code = source.replace(/\/\/[^\n]*/g, "");
  const ints = new Set(), bytes = new Set();
  for (const [t] of code.matchAll(/\b0x[0-9a-fA-F][0-9a-fA-F_]*|\b\d[\d_]*\b/g)) {
    const v = BigInt(t.replaceAll("_", ""));
    if (v > 1n && v < 1n << 256n) ints.add(v);
    if (t.startsWith("0x") && t.length >= 6 && t.length % 2 === 0 && !t.includes("_")) bytes.add(t.slice(2).toLowerCase());
  }
  for (const m of code.matchAll(/"((?:[0-9a-fA-F]{2}){2,64})"/g)) bytes.add(m[1].toLowerCase());
  return { ints: [...ints], bytes: [...bytes] };
}

const WAVES = 6;

/** Every value of a type, or null if there are more than `most`. */
function everyValue(t, most) {
  const product = (parts) => parts.reduce((all, vs) => (all && vs && all.length * vs.length <= most ? all.flatMap((a) => vs.map((v) => [...a, ...v])) : null), [[]]);
  switch (t.k) {
    case "none": return [[]];
    case "bool": return [["0"], ["1"]];
    case "int": return 2 ** t.bits <= most ? Array.from({ length: 2 ** t.bits }, (_, i) => [i.toString(16).padStart(Math.ceil(t.bits / 4) || 1, "0")]) : null;
    case "enum": return t.open ? null : t.values.map((v) => [v]);
    case "optional": { const vs = everyValue(t.of, most); return vs && [["0"], ...vs.map((v) => ["1", ...v])]; }
    case "struct": return product(t.fields.map((f) => everyValue(f, most)));
    case "array": return t.n <= 64 ? product(Array(t.n).fill(everyValue(t.of, most))) : null;
    default: return null;
  }
}
const DOMAIN = 1 << 17;
/** All requests an operation can get, when they are few enough to ask them all. Equality on these is a proof. */
export const everyCase = (types) => (typeof types === "string" ? null : everyValue({ k: "struct", fields: types }, DOMAIN));

/**
 * Requests for one operation. Values repeat within and between requests, because equal and nearly
 * equal operands reach most branches. After the first wave the baseline guides the rest: `edges`
 * tells which of its branches a request took, and one request of each kind is repeated with one
 * argument changed, so that rare branches are met often and from both sides.
 */
export function unitCases(op, types, { count, seed, words, edges, extra = {} }) {
  if (typeof types === "string") fail("USAGE", `${op} cannot be driven: ${types}`);
  const given = Object.values(extra).map((line) => ({ op, args: line.split(" "), origin: "edge" }));
  const every = everyCase(types);
  if (every) return every.map((args) => ({ op, args, origin: "edge" }));
  const r = random(BigInt(seed) ^ BigInt(`0x${sha256(op).slice(0, 15)}`));
  const below = (n) => Number(r.u64() % BigInt(n)), pick = (xs) => xs[below(xs.length)];
  const hexOf = (n) => { let s = ""; while (s.length < 2 * n) s += r.u64().toString(16).padStart(16, "0"); return s.slice(0, 2 * n); };
  const near = (v) => v + BigInt(below(3) - 1);
  let pool = [], edge = false, changing = false;
  const int = ({ bits, signed }) => {
    if (bits === 0) return "0";
    const all = (1n << BigInt(bits)) - 1n;
    const kinds = [
      () => pick([0n, 0n, 1n, 2n, all, all - 1n, all >> 1n, (all >> 1n) + 1n]),
      () => near(pool.length ? pick(pool) : 0n),
      () => near(words.ints.length ? pick(words.ints) : 0n),
      () => BigInt(`0x${hexOf(32)}`) >> BigInt(256 - 1 - below(Math.min(bits, 255))),
      () => BigInt(below(64)),
    ];
    const v = (edge ? kinds[0]() : changing && below(2) ? kinds[1 + below(2)]() : pick(kinds)()) & all;
    pool.push(v);
    return (signed ? BigInt.asUintN(bits, v) : v).toString(16).padStart(Math.ceil(bits / 4), "0");
  };
  /** Bits of ordinary numbers, of the special ones, and seldom of any number at all. */
  const float = (bits) => {
    const v = pick([() => 0, () => 1, () => -1, () => 0.5, () => below(1000), () => Number(r.u64()) / 2 ** 64, () => Number(r.u64()), () => (words.ints.length ? Number(pick(words.ints)) : 2), () => Infinity, () => NaN, () => null])();
    if (v === null) return hexOf(bits / 8);
    const b = Buffer.alloc(bits / 8);
    if (bits === 64) b.writeDoubleBE(v); else b.writeFloatBE(v);
    return b.toString("hex");
  };
  const bytes = (n) => {
    if (n === 0) return "-";
    const known = words.bytes.map((b) => b.slice(0, 2 * n));
    const kinds = [() => "00".repeat(n), () => "ff".repeat(n), () => hexOf(n), () => (known.length ? pick(known).padEnd(2 * n, "0") : hexOf(n)), () => (known.length ? pick(known).padStart(2 * n, "0") : hexOf(n)),
      () => { const s = hexOf(n), at = below(n); return `${s.slice(0, 2 * at)}${"00".repeat(n - at)}`; }];
    return pick(kinds)();
  };
  const length = () => pick([() => 0, () => 1, () => below(8), () => 32, () => below(100), () => below(600), () => (words.ints.length ? Number(near(pick(words.ints)) & 0x1fffn) : below(64))])();
  const value = (t, depth = 0) => {
    switch (t.k) {
      case "none": return [];
      case "int": return [int(t)];
      case "bool": return [String(below(2))];
      case "enum": return [pick(t.values)];
      case "bytes": return [bytes(t.n)];
      case "blob": return [bytes(length())];
      case "optional": return below(5) === 0 ? ["0"] : ["1", ...value(t.of, depth + 1)];
      case "array": return Array.from({ length: t.n }, () => value(t.of, depth + 1)).flat();
      case "list": { const n = below(depth ? 4 : 7); return [n.toString(16), ...Array.from({ length: n }, () => value(t.of, depth + 1)).flat()]; }
      case "float": return [float(t.bits)];
      case "map": {
        // Each key once, so that a port need not know which of two entries wins.
        const entries = new Map(Array.from({ length: below(depth ? 4 : 7) }, () => { const key = value(t.key, depth + 1); return [key.join(" "), [...key, ...value(t.of, depth + 1)]]; }));
        return [entries.size.toString(16), ...[...entries.values()].flat()];
      }
      case "struct": return t.fields.flatMap((f) => value(f, depth + 1));
      case "union": { const i = below(t.of.length); return [i.toString(16), ...value(t.of[i], depth + 1)]; }
      default: return fail("ORACLE", `unknown type kind ${t.k}`);
    }
  };
  /** A byte string like `was`: another beginning, another length, or one byte changed. */
  const edit = (was) => {
    const b = was === "-" ? "" : was;
    const cut = (s, n) => (n <= 0 ? "-" : s.length >= 2 * n ? s.slice(0, 2 * n) : s + hexOf(n - s.length / 2));
    return pick([
      () => (words.bytes.length ? ((k) => cut(k + b.slice(k.length), Math.max(k.length, b.length) / 2))(pick(words.bytes)) : cut(b, length())),
      () => cut(b, Number(near(BigInt(b.length / 2)))),
      () => cut(b, words.ints.length ? Number(near(pick(words.ints)) & 0x1fffn) : length()),
      () => { if (!b) return hexOf(1); const at = below(b.length / 2); return b.slice(0, 2 * at) + hexOf(1) + b.slice(2 * at + 2); },
    ])();
  };
  const out = [];
  const kinds = new Map();
  const request = (params) => ({ op, args: params.flat(), params, origin: edge ? "edge" : "random" });
  for (let k = 0; k < WAVES; k++) {
    const wave = [];
    for (let i = 0; i < Math.ceil(count / WAVES); i++) {
      edge = k === 0 && i % 2 === 0;
      if (i % 4 === 0) pool = [];
      if (k === 0) { wave.push(request(types.map((t) => value(t)))); continue; }
      const seeds = pick([...kinds.values()]), at = below(types.length), params = [...pick(seeds).params];
      // Its own numbers are what the changed argument is likely compared with.
      pool = params.flat().filter((w) => /^[0-9a-f]{1,64}$/.test(w)).map((w) => BigInt(`0x${w}`));
      changing = true;
      params[at] = types[at].k === "blob" && below(4) ? [edit(params[at][0])] : value(types[at]);
      changing = false;
      wave.push(request(params));
    }
    out.push(...wave);
    edges(wave).forEach((key, i) => kinds.set(key, [...(kinds.get(key) ?? []), wave[i]].slice(-50)));
  }
  return [...given, ...out.slice(0, count).map(({ params, ...r }) => r)];
}

/** Cases of one operation that must be comparable: a corpus the function mostly rejects shows little. */
export const leastUnitCases = (asked) => Math.min(100, Math.ceil(asked / 20));

/** An answer that says the call was outside the function's contract. A port owes nothing there. */
export const outsideContract = (answer) => answer === "err PANIC" || answer === "err HANG" || answer === "err VARIES";

/** Two runs of the baseline. An answer that changes came from undefined memory or an address. */
export const stableAnswers = (first, second) => first.map((a, i) => (a === second[i] ? a : "err VARIES"));
