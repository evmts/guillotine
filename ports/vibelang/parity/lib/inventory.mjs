// Lists every Zig file of the pinned baseline commit. Git's object store is the source, not the
// worktree, so a deleted, renamed or edited file cannot shrink the list.
import { spawnSync } from "node:child_process";
import { scan } from "./zigscan.mjs";
import { REPO, byText, canonical, fail, sha256 } from "./util.mjs";

function git(args, input) {
  const r = spawnSync("git", ["-C", REPO, ...args], { input, maxBuffer: 2 ** 31 - 1 });
  if (r.status !== 0) fail("GIT", `git ${args[0]} failed: ${r.stderr?.toString().trim() || r.error}`);
  return r.stdout;
}

export function classify(file, classes) {
  for (const c of classes) if (new RegExp(c.match).test(file)) return c.name;
  return fail("UNCLASSIFIED", `${file} matches no class in config.json`);
}

function readBlobs(ids) {
  const out = git(["cat-file", "--batch"], ids.join("\n") + "\n");
  const blobs = new Map();
  let at = 0;
  for (const id of ids) {
    const eol = out.indexOf(10, at);
    const [got, type, size] = out.subarray(at, eol).toString().split(" ");
    if (got !== id || type !== "blob") fail("GIT", `object ${id} is ${type ?? "missing"}`);
    blobs.set(id, out.subarray(eol + 1, eol + 1 + Number(size)));
    at = eol + 1 + Number(size) + 1;
  }
  return blobs;
}

export function takeInventory(config) {
  const tree = git(["ls-tree", "-r", "-z", config.baseline]).toString().split("\0").filter(Boolean);
  const entries = [];
  for (const line of tree) {
    const [meta, file] = line.split("\t");
    const [mode, type, blob] = meta.split(" ");
    if (type === "blob" && file.endsWith(".zig")) entries.push({ file, blob, mode });
  }
  if (!entries.length) fail("EMPTY", `no Zig file in ${config.baseline}`);
  entries.sort((a, b) => byText(a.file, b.file));
  const blobs = readBlobs([...new Set(entries.map((e) => e.blob))]);
  const formal = takeFormal(config, new Set(entries.map((e) => e.file)));
  return entries.map(({ file, blob }) => {
    const src = blobs.get(blob).toString("utf8");
    let s;
    try { s = scan(src); } catch (e) { fail("SCAN", `${file}: ${e.message}`); }
    return { path: file, blob, class: classify(file, config.classes), lines: s.codeLines, tests: s.tests, api: s.api, exports: s.exports, imports: s.imports, formal: formal.get(file) ?? [] };
  });
}

/**
 * Functions the baseline proves something about, by file. `formalPins` maps "file::function" to the
 * digest of the source the SMT models were written from, so each entry is an obligation for a port.
 */
function takeFormal(config, files) {
  const out = new Map();
  for (const key of Object.keys(JSON.parse(git(["show", `${config.baseline}:${config.formalPins}`]).toString()))) {
    const [file, name, extra] = key.split("::");
    if (!name || extra !== undefined || !files.has(file)) fail("SCAN", `${config.formalPins} names "${key}", which is no function of a baseline file`);
    out.set(file, [...(out.get(file) ?? []), name].sort(byText));
  }
  return out;
}

/**
 * Build steps of the baseline: the suites that a port must keep. A step name is a literal, a `b.fmt`
 * template (kept as its template) or an identifier (kept as `<name>`). Every `.step(` call must parse
 * as one of the three, so a new spelling fails here instead of vanishing.
 */
export function parseSteps(src, file) {
  const steps = [];
  src = src.replace(/^\s*\/\/.*$/gm, "");
  for (const m of src.matchAll(/\bb\.step\(/g)) {
    const rest = src.slice(m.index + m[0].length);
    const lit = /^\s*"([^"]+)"/.exec(rest);
    const fmt = /^\s*b\.fmt\(\s*"([^"]+)"/.exec(rest);
    const name = /^\s*([A-Za-z_]\w*)\s*,/.exec(rest);
    if (!lit && !fmt && !name) fail("SCAN", `${file}: cannot read the step name at "${rest.slice(0, 40).trim()}"`);
    steps.push({ step: lit?.[1] ?? fmt?.[1] ?? `<${name[1]}>`, file });
  }
  return steps;
}

export function takeSuites(config) {
  const steps = config.buildFiles.flatMap((f) => parseSteps(git(["show", `${config.baseline}:${f}`]).toString(), f));
  if (!steps.length) fail("EMPTY", "the build files declare no step");
  for (const s of steps) if (!config.suites[s.step]) fail("UNCLASSIFIED", `build step "${s.step}" of ${s.file} has no entry in config.json suites`);
  for (const k of Object.keys(config.suites)) if (!steps.some((s) => s.step === k)) fail("STALE", `config.json lists build step "${k}", which no build file declares`);
  return steps.map((s) => ({ ...s, role: config.suites[s.step] })).sort((a, b) => byText(a.step, b.step));
}

/**
 * The scan against `zig build -l`, which is the authority: it knows generated names and leaves out the
 * steps of other builds. Returns the role of each offered step, and what does not match.
 */
export function checkOffered(steps, offered, { suites, stepNames = {}, otherBuilds = [] }) {
  const own = steps.filter((s) => !otherBuilds.includes(s.file)), roles = {}, problems = [];
  const escape = (s) => s.replace(/[.*+?^$()|[\]\\]/g, "\\$&"), generated = (s) => /[<{]/.test(s);
  const pattern = (s) => new RegExp(stepNames[s] ?? (s.startsWith("<") ? fail("SCHEMA", `config.json stepNames must say what ${s} can be`) : `^${escape(s).replace(/\{\w*\}/g, "[\\w-]+")}$`));
  const patterns = own.filter((s) => generated(s.step)).map((s) => [pattern(s.step), suites[s.step]]);
  for (const name of offered) {
    if (name === "install" || name === "uninstall") continue;
    const role = own.some((s) => s.step === name) ? suites[name] : patterns.find(([re]) => re.test(name))?.[1];
    if (role) roles[name] = role; else problems.push(`zig build offers "${name}", which no scanned build file declares`);
  }
  for (const s of own) if (!generated(s.step) && !offered.includes(s.step)) problems.push(`${s.file} declares "${s.step}", which zig build does not offer`);
  return { roles, problems };
}

export function summarize(config, modules, suites) {
  const classes = {};
  for (const c of config.classes) classes[c.name] = { scope: c.scope, files: 0, lines: 0, tests: 0, api: 0, exports: 0, formal: 0 };
  for (const m of modules) {
    const c = classes[m.class];
    c.files++;
    c.lines += m.lines;
    c.tests += m.tests.length;
    c.api += m.api.length;
    c.exports += m.exports.length;
    c.formal += m.formal.length;
  }
  return {
    schema: "vibelang-parity-inventory-lock-v1",
    baseline: config.baseline,
    files: modules.length,
    classes,
    suites: Object.fromEntries([...new Set(suites.map((s) => s.role))].sort(byText).map((r) => [r, suites.filter((s) => s.role === r).length])),
    modulesSha256: sha256(canonical(modules)),
    suitesSha256: sha256(canonical(suites)),
  };
}
