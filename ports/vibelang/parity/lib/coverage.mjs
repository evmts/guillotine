// The coverage map. A port author writes a claim; the status of a module is computed from the
// baseline inventory, the claim, the files on disk and receipts of runs. Nobody can write "done".
import fs from "node:fs";
import path from "node:path";
import { ROOT, byText, fail, readJson, repoPath, requireKeys, sha256File } from "./util.mjs";
import { stripComments } from "./artifact.mjs";

/** Obligation -> kinds of receipt that can discharge it. */
export const OBLIGATIONS = {
  positive: ["suite", "differential"], negative: ["suite"], e2e: ["suite", "fixtures"], fuzz: ["differential", "suite"],
  differential: ["differential"], formal: ["differential"], fixtures: ["fixtures"], benchmark: ["bench"],
};
export const RECEIPT = "vibelang-parity-receipt-v1";

export function loadClaims(dir = path.join(ROOT, "claims")) {
  return fs.readdirSync(dir).filter((f) => f.endsWith(".json")).sort(byText).map((f) => {
    const c = readJson(path.join(dir, f));
    requireKeys(c, ["schema", "id", "owner", "target", "implementation", "modules", "obligations"], ["host", "notes", "suites"], f);
    if (c.schema !== "vibelang-parity-claim-v1") fail("SCHEMA", `${f}: unknown schema`);
    if (`${c.id}.json` !== f) fail("SCHEMA", `${f}: id "${c.id}" must equal the file name`);
    if (c.target !== "native" && c.target !== "bun") fail("SCHEMA", `${f}: target must be native or bun`);
    if (!c.implementation.length || !c.modules.length) fail("SCHEMA", `${f}: a claim needs an implementation and a module`);
    for (const s of c.suites ?? []) { requireKeys(s, ["id", "file"], [], `${f} suite`); if (!s.file.endsWith(".vibe")) fail("SCHEMA", `${f}: suite ${s.id} is not a .vibe file`); }
    for (const m of c.modules) requireKeys(m, ["path", "blob", "api", "tests"], [], `${f} module`);
    requireKeys(c.obligations, Object.keys(OBLIGATIONS), [], `${f} obligations`);
    for (const [k, o] of Object.entries(c.obligations)) {
      requireKeys(o, [], ["evidence", "gap"], `${f} ${k}`);
      if (!Array.isArray(o.evidence) === !o.gap) fail("SCHEMA", `${f} ${k}: give either evidence or a gap with its reason`);
      if (o.evidence && !o.evidence.length) fail("SCHEMA", `${f} ${k}: empty evidence`);
    }
    return c;
  });
}

/**
 * The runs that recreate every receipt the claims cite. A receipt is a file anyone can write, so a
 * reviewer runs these instead of trusting it. `unknown` holds references no command produces.
 */
export function planRuns(claims, suites) {
  const plan = new Map(), unknown = [];
  for (const c of claims) {
    const refs = [...Object.values(c.obligations).flatMap((o) => o.evidence ?? []), ...c.modules.flatMap((m) => Object.values(m.tests).filter(Boolean))];
    for (const id of new Set(refs.map((r) => r.split("#")[0]))) {
      const own = (c.suites ?? []).find((s) => id === `suite-${s.id}-${c.target}`);
      const fixture = suites.map((s) => new RegExp(`^fixtures-(.+)-${s}-(\\w+)$`).exec(id)).findIndex(Boolean);
      const [, name, fork] = fixture < 0 ? [] : new RegExp(`^fixtures-(.+)-${suites[fixture]}-(\\w+)$`).exec(id);
      const run = own ? ["suite", { id: own.id, file: own.file, target: c.target }]
        : fixture >= 0 ? ["fixtures", { candidate: name, suite: suites[fixture], fork: [fork] }]
        : /^diff-/.test(id) ? ["diff", { candidate: id.slice(5) }]
        : /^bench-/.test(id) ? ["bench", { candidate: id.slice(6) }] : null;
      if (!run) unknown.push(`${c.id}: no command produces receipt "${id}"`);
      else if (plan.has(id) && JSON.stringify(plan.get(id)) !== JSON.stringify(run)) fail("CLAIM", `two claims mean different runs by "${id}"`);
      else plan.set(id, run);
    }
  }
  return { plan, unknown };
}

const EXPORT = /\bexport\s+(?:default\s+)?(?:effect\s+)?(?:async\s+)?(?:function\*?|const|let|class|error|schema|data|service|type|interface|enum)\s+([A-Za-z_$][\w$]*)/g;

const LITERAL = /"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`/g;

export function exportedNames(files) {
  const names = new Set();
  for (const f of files) for (const m of stripComments(fs.readFileSync(f, "utf8")).replace(LITERAL, '""').matchAll(EXPORT)) names.add(m[1]);
  return names;
}

/** `ref` is a receipt id, or `id#test` for one test of a suite. */
function checkReceipt(ref, kinds, claim, impl, config, receipts) {
  const at = ref.indexOf("#"), id = at < 0 ? ref : ref.slice(0, at), test = at < 0 ? null : ref.slice(at + 1);
  const file = path.join(receipts, `${id}.json`);
  if (!/^[\w.-]+$/.test(id)) return `receipt id "${id}" is malformed`;
  if (!fs.existsSync(file)) return `receipt ${id} does not exist`;
  const r = readJson(file);
  if (r.schema !== RECEIPT) return `receipt ${id} has an unknown schema`;
  if (!kinds.includes(r.kind)) return `receipt ${id} is "${r.kind}", need ${kinds.join(" or ")}`;
  if (r.pass !== true) return `receipt ${id} did not pass`;
  if (r.kind === "suite" && !test) return `receipt ${id} is a suite; name the test as ${id}#<test>`;
  if (test && !r.tests?.includes(test)) return `receipt ${id} has no test "${test}"`;
  if (r.baseline !== config.baseline) return `receipt ${id} is for another baseline`;
  if (r.candidate?.target !== claim.target) return `receipt ${id} ran target ${r.candidate?.target}, the claim says ${claim.target}`;
  const ran = new Map((r.candidate.sources ?? []).map((s) => [s.path, s.sha256]));
  for (const p of impl) if (ran.get(p) !== sha256File(repoPath(p, id))) return `receipt ${id} did not run the current ${p}`;
  return null;
}

/** The functions of `file` that a differential run called by name: `[name, whether it saw every input]`. */
function comparedUnits(id, file, receipts) {
  const at = path.join(receipts, `${id}.json`);
  if (!/^[\w.-]+$/.test(id) || !fs.existsSync(at)) return [];
  return Object.values(readJson(at).perOp ?? {}).filter((o) => o.mismatches === 0 && o.unit?.startsWith(`${file}::`))
    .map((o) => [o.unit.slice(file.length + 2), o.everyInput === true && o.outside === 0]);
}

/** Status of every module of the baseline. Throws on a claim that contradicts the inventory. */
export function coverage({ config, modules, claims, receipts }) {
  const byPath = new Map(modules.map((m) => [m.path, m]));
  const scope = new Map(config.classes.map((c) => [c.name, c.scope]));
  const rows = new Map(modules.map((m) => [m.path, { path: m.path, class: m.class, status: scope.get(m.class) === "port" ? "unported" : "excluded", problems: [] }]));
  for (const c of claims) {
    for (const p of c.implementation) if (!p.endsWith(".vibe")) fail("CLAIM", `${c.id}: ${p} is not VibeLang; a TypeScript file is not a port`);
    const files = c.implementation.map((p) => repoPath(p, c.id));
    for (const f of files) if (!fs.existsSync(f)) fail("CLAIM", `${c.id}: ${path.relative(ROOT, f)} does not exist`);
    const names = exportedNames(files);
    const problems = [];
    for (const [k, o] of Object.entries(c.obligations)) {
      if (o.gap) { if (k !== "formal") problems.push(`${k}: ${o.gap}`); }
      else for (const id of o.evidence) { const bad = checkReceipt(id, OBLIGATIONS[k], c, c.implementation, config, receipts); if (bad) problems.push(`${k}: ${bad}`); }
    }
    for (const m of c.modules) {
      const base = byPath.get(m.path) ?? fail("CLAIM", `${c.id}: ${m.path} is not in the baseline`);
      const row = rows.get(m.path);
      if (row.status === "excluded") fail("CLAIM", `${c.id}: ${m.path} is excluded from the port`);
      if (row.claim) fail("CLAIM", `${m.path} is claimed by ${row.claim} and ${c.id}`);
      if (base.blob !== m.blob) fail("CLAIM", `${c.id}: ${m.path} is ${base.blob} in the baseline, the claim names ${m.blob}`);
      for (const k of Object.keys(m.api)) if (!base.api.includes(k)) fail("CLAIM", `${c.id}: ${m.path} has no declaration "${k}"`);
      for (const k of Object.keys(m.tests)) if (!base.tests.includes(k)) fail("CLAIM", `${c.id}: ${m.path} has no test "${k}"`);
      const own = [];
      for (const [k, v] of Object.entries(m.api)) if (!names.has(v)) own.push(`api: ${k} maps to "${v}", which the implementation does not export`);
      // Only a module with baseline models owes a formal result.
      // There is no prover for VibeLang. Equality with the proven Zig on every input is as good.
      const proven = new Set((c.obligations.formal.evidence ?? []).flatMap((id) => comparedUnits(id, m.path, receipts)).filter(([, every]) => every).map(([name]) => name));
      // The models name a function without its type, so every function of that name is owed.
      const unproven = base.formal.filter((f) => { const all = base.api.filter((a) => a.startsWith("fn ") && a.slice(3).split(".").at(-1) === f); return !all.length || !all.every((a) => proven.has(a.slice(3))); });
      if (unproven.length) own.push(`formal: ${c.obligations.formal.gap ? `${c.obligations.formal.gap}; ` : ""}${unproven.length} functions have baseline models and are not compared on every input: ${unproven.slice(0, 6).join(", ")}${unproven.length > 6 ? ", ..." : ""}`);
      const noApi = base.api.filter((x) => !(x in m.api)), noTest = [...new Set(base.tests)].filter((x) => !(x in m.tests));
      if (noApi.length) own.push(`api: ${noApi.length} of ${base.api.length} declarations unmapped`);
      if (noTest.length) own.push(`tests: ${noTest.length} of ${new Set(base.tests).size} baseline tests unmapped`);
      for (const id of new Set(Object.values(m.tests))) { const bad = checkReceipt(id, ["suite", "differential", "fixtures"], c, c.implementation, config, receipts); if (bad) own.push(`tests: ${bad}`); }
      const called = new Set((c.obligations.differential.evidence ?? []).flatMap((id) => comparedUnits(id, m.path, receipts)).map(([name]) => name));
      const functions = Object.keys(m.api).filter((k) => k.startsWith("fn "));
      Object.assign(row, { notCalledByName: functions.filter((k) => !called.has(k.slice(3))), claim: c.id, target: c.target, api: [base.api.length - noApi.length, base.api.length], problems: [...own, ...problems] });
      row.status = row.problems.length ? "partial" : "verified";
    }
  }
  const list = [...rows.values()];
  const count = (s) => list.filter((r) => r.status === s).length;
  const port = list.length - count("excluded");
  return { rows: list, totals: { files: list.length, port, excluded: count("excluded"), unported: count("unported"), partial: count("partial"), verified: count("verified") }, complete: count("verified") === port };
}
