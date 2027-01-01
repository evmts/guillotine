// Controls for the harness itself. Each one plants a known fault, or none, in the real pipeline and
// states the verdict that must follow. A harness that cannot fail proves nothing.
import fs from "node:fs";
import path from "node:path";
import { buildCandidate, identify } from "./artifact.mjs";
import { compare, openCandidate } from "./differential.mjs";
import { DEFAULT_POLICY } from "./gate.mjs";
import { measure, withTwice } from "./bench.mjs";
import { CHAIN, U256, u256Cases } from "./ops.mjs";
import { blockCases, callCases } from "./programs.mjs";
import { SESSION, sessionCases } from "./sessions.mjs";
import { buildKernelOracle, loadOracle } from "./oracle.mjs";
import { ask } from "./protocol.mjs";
import { checkDriver } from "./units.mjs";
import { ParityError, ROOT, fail, readJson } from "./util.mjs";

/** [file, text, replacement, operation that must notice]. */
const MUTATIONS = [
  ["adapters/u256.vibe", "return wrap(a + b) }", "return a + b }", "u256.add"],
  ["adapters/u256.vibe", "return wrap(a - b) }", "return wrap(b - a) }", "u256.sub"],
  ["adapters/u256.vibe", "b === 0n ? 0n : a / b }", "b === 0n ? 1n : a / b }", "u256.div"],
  ["adapters/u256.vibe", "wrap(signed(a) / signed(b))", "wrap(a / b)", "u256.sdiv"],
  ["adapters/u256.vibe", "wrap(signed(a) % signed(b))", "wrap(a % b)", "u256.smod"],
  ["adapters/u256.vibe", "0n : (a + b) % n", "0n : wrap(a + b) % n", "u256.addmod"],
  ["adapters/u256.vibe", "0n : (a * b) % n", "0n : wrap(a * b) % n", "u256.mulmod"],
  ["adapters/u256.vibe", "if (k > 30n) return x", "if (k > 29n) return x", "u256.signextend"],
  ["adapters/u256.vibe", "i > 31n ? 0n", "i > 30n ? 0n", "u256.byte"],
  ["adapters/u256.vibe", "flag(signed(a) < signed(b))", "flag(a < b)", "u256.slt"],
  ["adapters/u256.vibe", "s > 255n ? 0n : x >> s", "0n + (x >> (s & 255n))", "u256.shr"],
  ["adapters/u256.vibe", "return x >= SIGN ? MASK : 0n", "return 0n", "u256.sar"],
  ["adapters/u256.vibe", "return x === 0n ? n : n - 1n", "return n - 1n", "u256.clz"],
  ["adapters/u256_native.vibe", "c = s7 >> 16", "c = 0", "u256.add"],
  ["adapters/u256_native.vibe", "d = d | (a15 ^ b15)", "d = d | 0", "u256.eq"],
];

function mutate(dir, file, from, to) {
  fs.rmSync(dir, { recursive: true, force: true });
  fs.cpSync(path.join(ROOT, "adapters"), dir, { recursive: true });
  const target = path.join(dir, path.basename(file));
  const src = fs.readFileSync(target, "utf8");
  if (src.split(from).length < 2) fail("CONTROL", `${file} no longer contains "${from}"`);
  fs.writeFileSync(target, src.replace(from, to));
}

export function runControls({ out, config, modules, toolchain, compiler, zig, oracleFile, kernelFile, workloads, rounds }) {
  fs.rmSync(out, { recursive: true, force: true });
  fs.mkdirSync(out, { recursive: true });
  const controls = [];
  const control = (name, body) => {
    try { const [pass, detail] = body(); controls.push({ name, pass, detail }); }
    catch (e) { if (!(e instanceof ParityError)) throw e; controls.push({ name, pass: false, detail: e.message.slice(0, 300) }); }
  };
  const refuses = (name, code, body) => {
    try { body(); controls.push({ name, pass: false, detail: "was accepted" }); }
    catch (e) { if (!(e instanceof ParityError)) throw e; controls.push({ name, pass: e.code === code, detail: e.message.split("\n")[0].slice(0, 200) }); }
  };
  loadOracle(config, oracleFile);
  if (config.kernel) loadOracle(config, kernelFile, config.kernel.driver);
  const candidates = readJson(path.join(ROOT, "adapters/candidates.json"));
  const byEntry = (file) => candidates.find((c) => c.name === (file.includes("native") ? "u256-native" : "u256-bun"));

  // The oracle itself: one request list must have one answer, and one changed digit must be seen.
  const skewed = (mode) => [process.execPath, path.join(ROOT, "tests/skew_adapter.mjs"), oracleFile, mode];
  const own = config.oracle.op === SESSION ? sessionCases({ count: 20, seed: 11 }) : [...u256Cases(Object.keys(U256), { count: 20, seed: 11 }), ...callCases({ count: 300, seed: 11 }), ...blockCases({ count: 100, seed: 11 })];
  const ops = [...new Set(own.map((c) => c.op))];
  const first = ask([oracleFile], own, { name: "oracle" });
  const versus = (candidate) => compare({ requests: own, baseline: first, candidate, ops, minimum: 1 });
  control("the oracle repeats its answers", () => { const r = versus(ask([oracleFile], own, { name: "oracle" })); return [r.pass, `${r.cases} cases, ${r.failed} differ`]; });
  control("a proxy that changes nothing is accepted", () => { const r = versus(ask(skewed("same"), own, { name: "same" })); return [r.pass, `${r.cases} cases, ${r.failed} differ`]; });
  control("one changed digit is caught", () => {
    let bad;
    try { bad = versus(ask(skewed("corrupt"), own, { name: "corrupt", batch: own.length })).failed; } catch (e) { if (!(e instanceof ParityError)) throw e; return [e.code === "PROTOCOL", e.message.slice(0, 160)]; }
    return [bad === 1, `${bad} of ${own.length} cases differ`];
  });

  if (config.kernel) {
    // Mutated ports. The unmutated file is the positive control for the same path.
    const seen = new Map();
    const answers = (ops) => { const key = ops.join(); if (!seen.has(key)) { const requests = u256Cases(ops, { count: 60, seed: 11 }); seen.set(key, { requests, baseline: ask([oracleFile], requests, { name: "oracle" }) }); } return seen.get(key); };
    const judge = (dir, file, op) => {
      const c = byEntry(file);
      const { requests, baseline } = answers([op]);
      const cand = openCandidate({ ...c, entry: path.relative(ROOT, path.join(dir, path.basename(c.entry))), host: c.host.map((h) => path.relative(ROOT, path.join(dir, path.basename(h)))) }, { dir: path.join(dir, "out"), compiler, toolchain });
      return compare({ requests, baseline, candidate: cand.answer(requests), ops: [op], minimum: 60 });
    };
    for (const file of ["adapters/u256.vibe", "adapters/u256_native.vibe"]) control(`unmutated ${path.basename(file)} is accepted`, () => {
      const dir = path.join(out, `clean-${path.basename(file)}`);
      mutate(dir, file, "// EVM", "// EVM");
      const r = judge(dir, file, "u256.add");
      return [r.pass, `${r.cases} cases, ${r.failed} differ`];
    });
    MUTATIONS.forEach(([file, from, to, op], i) => {
      control(`mutant ${op} (${path.basename(file)}: ${to}) is caught`, () => {
        const dir = path.join(out, `mutant-${i}`);
        mutate(dir, file, from, to);
        const r = judge(dir, file, op);
        return [!r.pass, `${r.failed} of ${r.cases} cases differ`];
      });
    });

  }

  control("the unit driver reads and writes every kind of type", () => { const r = checkDriver({ zig, dir: out }); return [r.wrong.length === 0 && r.cases > 1000, `${r.cases - r.wrong.length} of ${r.cases} right${r.wrong.length ? `; ${r.wrong[0].slice(0, 160)}` : ""}`]; });
  if (config.oracle.op === "block.run") {
    // Ports share adapters/evm_codec.vibe. Read and written again, every request and answer must be the same.
    const blocks = workloads.filter((w) => w.op === "block.run").map((w) => ({ op: w.op, args: w.args }));
    const asked = [...own.filter((c) => c.op === "evm.call" || c.op === "block.run"), ...blocks];
    const replies = ask([oracleFile], asked, { name: "oracle", timeout: 300000 }), call = (c) => c.op === "evm.call";
    const again = [...asked.map((c) => ({ op: call(c) ? "codec.call" : "codec.block", args: c.args })), ...asked.map((c, i) => ({ op: call(c) ? "codec.result" : "codec.outcome", args: replies[i].split(" ").slice(1) }))];
    const entry = path.join(ROOT, "tests/codec_echo.vibe");
    let built;
    const echo = () => (built ??= buildCandidate({ entry, target: "bun", out: path.join(out, "codec"), compiler, toolchain, host: [path.join(ROOT, "adapters/host.ts")] })).artifact;
    control("the EVM codec keeps every word of requests and answers", () => {
      const got = ask([echo()], again, { name: "codec" }), lost = again.filter((c, i) => got[i] !== `ok ${c.args.join(" ")}`);
      return [replies.every((r) => r.startsWith("ok ")) && lost.length === 0, `${again.length - lost.length} of ${again.length} kept${lost.length ? `; ${lost[0].op} ${lost[0].args.join(" ").slice(0, 120)}` : ""}`];
    });
    control("the EVM adapter loop answers plain and timed requests alike", () => {
      const some = [asked.find(call), asked.find((c) => !call(c))];
      const [a, b, c, d] = ask([echo()], [...some, ...some.map((c) => ({ op: "bench", args: ["3", c.op, ...c.args] }))], { name: "codec" });
      const untimed = (r) => r.replace(/^ok [0-9a-f]+ /, "ok ");
      return [a === untimed(c) && b === untimed(d) && a !== b, `${a.slice(0, 60)}`];
    });
  }

  if (config.oracle.op === SESSION) control("the RPC adapter loop keeps every word, plain and timed", () => {
    // Its node answers with the request itself, and the first time with what it was opened with.
    const hex = (s) => Buffer.from(s).toString("hex"), text = (w) => Buffer.from(w, "hex").toString();
    const asked = [...own, { op: SESSION, args: [hex("{}"), hex('{"é":"𝔾"}'), hex("x"), hex('{"id":1,"p":"é𝔾"}'), hex('{"method":"note"}')] }];
    const want = asked.map(({ args: [c, g, , ...rest] }) => ["ok", hex(JSON.stringify([text(c), g === "-" ? null : text(g)])), ...rest.map((w) => (text(w).includes('"id"') ? w : "-"))].join(" "));
    const { artifact } = buildCandidate({ entry: path.join(ROOT, "tests/rpc_echo.vibe"), target: "bun", out: path.join(out, "rpc"), compiler, toolchain, host: [path.join(ROOT, "adapters/host.ts")] });
    const plain = ask([artifact], asked, { name: "rpc" }), timed = ask([artifact], asked.map((c) => ({ op: "bench", args: ["2", c.op, ...c.args] })), { name: "rpc" }).map((r) => r.replace(/^ok [0-9a-f]+ /, "ok "));
    const wrong = want.filter((w, i) => plain[i] !== w || timed[i] !== w).length;
    return [wrong === 0, `${want.length - wrong} of ${want.length} sessions kept`];
  });

  // Provenance and artifact kind.
  control("the Zig oracle is not accepted as AOT output", () => { const k = identify(oracleFile); return [k.kind === "unsupported", k.reason ?? k.kind]; });
  const program = (name, target, body) => {
    const entry = path.join(out, `${name}.vibe`);
    fs.writeFileSync(entry, `effect function main(): void {\n${body}\n}\nrunSync(main())\n`);
    return buildCandidate({ entry, target, out: path.join(out, name), compiler, toolchain });
  };
  control("a native build is recognized", () => { const b = program("tiny", "native", "  console.log(`${1 + 2}`)"); return [b.kind === "aot-native", `${b.kind}, ${b.size} bytes`]; });
  control("a Bun build is not reported as native", () => { const b = program("array", "bun", "  const xs = [1, 2]\n  console.log(`${xs.length}`)"); return [b.kind === "bun-standalone", `${b.kind}, ${b.size} bytes`]; });
  refuses("a native build of a program that needs arrays is refused", "AOT", () => program("array-native", "native", "  const xs = [1, 2]\n  console.log(`${xs.length}`)"));
  refuses("a native build of bigint code is refused", "AOT", () => program("bigint", "native", "  console.log((1n << 255n).toString())"));
  const tampered = path.join(out, "oracle");
  const copy = () => { fs.copyFileSync(oracleFile, tampered); fs.copyFileSync(`${oracleFile}.receipt.json`, `${tampered}.receipt.json`); };
  refuses("an oracle changed after its build is refused", "ORACLE", () => { copy(); fs.appendFileSync(tampered, "x"); loadOracle(config, tampered); });
  refuses("an oracle of another baseline is refused", "ORACLE", () => { copy(); loadOracle({ ...config, baseline: "0".repeat(40) }, tampered); });
  refuses("a Debug oracle is refused", "ORACLE", () => { copy(); const r = readJson(`${tampered}.receipt.json`); fs.writeFileSync(`${tampered}.receipt.json`, JSON.stringify({ ...r, optimize: "Debug" })); loadOracle(config, tampered); });

  // Speed. The same binary on both sides must not fail; a slower build of the same source must.
  const policy = DEFAULT_POLICY;
  const answer = (file, w) => ask([file], [{ op: w.op, args: w.args }], { name: "oracle" })[0];
  const time = (w, baseline, candidate) => measure({ workload: w.twice ? w : withTwice(w, baseline), expected: answer(baseline, w), baseline: [baseline], candidate: [candidate].flat(), rounds, policy, targetNs: 15e6 });
  const small = (config.kernel ? ["chain-mulmod"] : []).concat(config.controlWorkload);
  for (const name of small) {
    const w = workloads.find((x) => x.name === name) ?? fail("CONTROL", `workload ${name} is gone`);
    const file = CHAIN[w.op] ? kernelFile : oracleFile;
    control(`${name}: the baseline against itself is not judged slower or faster`, () => {
      const r = time(w, file, file), { ratio } = r.warm;
      return [r.warm.verdict === "INCONCLUSIVE" && !!ratio && ratio.low <= 1 && ratio.high >= 1, `warm ${r.warm.verdict}${ratio ? `, ratio ${ratio.ratio.toFixed(3)} [${ratio.low.toFixed(3)}, ${ratio.high.toFixed(3)}]` : ""}; ${r.warm.reasons.join("; ")}`];
    });
    if (CHAIN[w.op]) control(`${name}: work that does not grow with its size fails the gate`, () => { const r = time({ ...w, twice: { args: w.args, expected: answer(file, w) } }, file, file); return [r.warm.verdict === "FAIL" && /work/.test(r.warm.reasons.join()), `warm ${r.warm.verdict}, ${r.warm.reasons.join("; ")}`]; });
    if (file !== oracleFile) continue;
    control(`${name}: three times the work fails the gate`, () => { const r = time(w, file, skewed("slow")); return [r.warm.verdict === "FAIL" && r.warm.ratio?.low > 2.5, `warm ${r.warm.verdict}, ${r.warm.reasons.join("; ")}`]; });
    control(`${name}: a clock that reports half the time fails the gate`, () => { const r = time(w, file, skewed("liar")); return [r.warm.verdict === "FAIL" && /timer/.test(r.warm.reasons.join()), `warm ${r.warm.verdict}, ${r.warm.reasons.join("; ")}`]; });
  }
  if (config.kernel) control("chain-mulmod: a Debug build of the same kernel fails the gate", () => {
    const slow = path.join(out, "kernel-debug");
    buildKernelOracle({ config, modules, zig, out: slow, optimize: "Debug" });
    const r = time(workloads.find((x) => x.name === "chain-mulmod"), kernelFile, slow);
    return [r.warm.verdict === "FAIL" && r.warm.ratio?.low > 1, `warm ${r.warm.verdict}, ${r.warm.reasons.join("; ")}`];
  });
  return { pass: controls.every((c) => c.pass), controls };
}
