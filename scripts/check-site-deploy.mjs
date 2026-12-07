#!/usr/bin/env node
/**
 * Pre-deploy gate for a static site directory (benchmarks.tevm.sh and any other `public/` tree).
 *
 * Why: a regex cache-buster in another lane rewrote line 4349 of `app.js` into a syntax error and
 * the broken file was deployed. The page loaded as an empty shell and nothing reported it. Run this
 * gate immediately before every `wrangler deploy` / `vercel deploy`; a non-zero exit blocks it.
 *
 * Checks (every failure is listed, exit 1 on any):
 *   js       `node --check` on every .js / .mjs / .cjs file and every inline <script> block
 *   json     every .json file parses
 *   data     `site-data.json` matches the schema below (when the file exists, or with --require-data)
 *   links    every local src= / href= / CSS url() / fetch() / new Worker() / import() target exists
 *   version  every `?v=` cache-buster token is well formed
 *   secrets  no `.env*`, private key or `.pem` file inside the deploy directory
 *   empty    index.html exists and no .js / .json / .html / .css / .wasm file is zero bytes
 *
 * Usage:
 *   node scripts/check-site-deploy.mjs <site-dir> [--ignore /api/] [--require-data] [--json]
 *   node scripts/check-site-deploy.mjs <site-dir> && npx wrangler deploy
 *
 * `--ignore <prefix>` (repeatable) skips link targets served by a Worker route instead of a file.
 * `/api/` is ignored by default.
 */
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { dirname, extname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const SKIP_DIRS = new Set(["node_modules", ".git", ".jj", ".vercel", ".wrangler"]);
const NON_EMPTY_EXT = new Set([".js", ".mjs", ".cjs", ".json", ".html", ".css", ".wasm"]);
const SECRET_FILE = /^(\.env(\..*)?|.*\.pem|id_rsa|id_ed25519|.*\.p12|\.npmrc|\.dev\.vars)$/;
const EXTERNAL = /^([a-z][a-z0-9+.-]*:|\/\/|#)/i;
const VERSION_TOKEN = /^[A-Za-z0-9._-]{1,64}$/;

/** Required shape of `site-data.json`. `[]` suffix = non-empty array of objects with those keys. */
export const SITE_DATA_SCHEMA = {
  generated_at: "iso-date",
  engines: { each: { id: "string", name: "string", family: "string" }, unique: "id" },
  presets: { each: { id: "string", label: "string", engines: "array" }, unique: "id", refs: ["engines", "engines"] },
  wasm_engines: { each: { id: "string", name: "string", wasm_bytes: "number" }, unique: "id" },
  wasm_presets: { each: { id: "string", engines: "array" }, unique: "id", refs: ["engines", "wasm_engines"] },
  workloads: { each: { name: "string", file: "string", ref_gas_used: "number", ref_output_sha256: "sha256" }, unique: "name" },
  bare_metal: { keys: ["environment", "versions", "summaries", "verification", "results"] }
};

function typeOk(value, type) {
  if (type === "string") return typeof value === "string" && value.length > 0;
  if (type === "number") return typeof value === "number" && Number.isFinite(value);
  if (type === "array") return Array.isArray(value) && value.length > 0;
  if (type === "sha256") return typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
  if (type === "iso-date") return typeof value === "string" && !Number.isNaN(Date.parse(value));
  return false;
}

/** Validate parsed site data against SITE_DATA_SCHEMA. Returns a list of error strings. */
export function validateSiteData(data, siteDir = null) {
  const errors = [];
  if (data === null || typeof data !== "object" || Array.isArray(data)) return ["top level is not an object"];
  for (const [key, rule] of Object.entries(SITE_DATA_SCHEMA)) {
    const value = data[key];
    if (value === undefined) {
      errors.push(`missing key \`${key}\``);
      continue;
    }
    if (typeof rule === "string") {
      if (!typeOk(value, rule)) errors.push(`\`${key}\` is not a valid ${rule}`);
      continue;
    }
    if (rule.keys) {
      if (typeof value !== "object" || Array.isArray(value)) {
        errors.push(`\`${key}\` is not an object`);
        continue;
      }
      for (const k of rule.keys) if (value[k] === undefined) errors.push(`\`${key}.${k}\` is missing`);
      continue;
    }
    if (!Array.isArray(value) || value.length === 0) {
      errors.push(`\`${key}\` is not a non-empty array`);
      continue;
    }
    const seen = new Set();
    value.forEach((item, i) => {
      if (item === null || typeof item !== "object") {
        errors.push(`\`${key}[${i}]\` is not an object`);
        return;
      }
      for (const [field, type] of Object.entries(rule.each)) {
        if (!typeOk(item[field], type)) errors.push(`\`${key}[${i}].${field}\` is not a valid ${type}`);
      }
      const id = item[rule.unique];
      if (seen.has(id)) errors.push(`\`${key}\` repeats ${rule.unique} "${id}"`);
      seen.add(id);
    });
    if (rule.refs) {
      const [field, targetKey] = rule.refs;
      const known = new Set((Array.isArray(data[targetKey]) ? data[targetKey] : []).map((e) => e?.id));
      value.forEach((item, i) => {
        for (const ref of Array.isArray(item?.[field]) ? item[field] : []) {
          if (!known.has(ref)) errors.push(`\`${key}[${i}].${field}\` names unknown ${targetKey} id "${ref}"`);
        }
      });
    }
  }
  if (siteDir && Array.isArray(data.workloads)) {
    for (const w of data.workloads) {
      if (typeof w?.file === "string" && !existsSync(join(siteDir, "workloads", w.file))) {
        errors.push(`workload "${w.name}" names missing file workloads/${w.file}`);
      }
    }
  }
  return errors;
}

function walk(dir, out = []) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.isDirectory()) {
      if (!SKIP_DIRS.has(entry.name)) walk(join(dir, entry.name), out);
    } else if (entry.isFile()) {
      out.push(join(dir, entry.name));
    }
  }
  return out;
}

function nodeCheck(source, asModule) {
  const args = asModule ? ["--input-type=module", "--check", "-"] : ["--check", "-"];
  const res = spawnSync(process.execPath, args, { input: source, encoding: "utf8" });
  if (res.status === 0) return null;
  const lines = (res.stderr || "").split("\n").filter(Boolean);
  const where = lines.find((l) => /^\[stdin\]:\d+/.test(l)) ?? "";
  const what = lines.find((l) => /Error/.test(l)) ?? lines.at(-1) ?? "syntax error";
  return `${where.replace("[stdin]", "line ")} ${what}`.trim();
}

// The browser's classic Script grammar: no top-level `return`, no `import` / `export`.
// (`node --check` on a .js file wraps it as CommonJS and accepts a top-level `return`.)
function scriptCheck(source) {
  try {
    new vm.Script(source, { filename: "script.js" });
    return null;
  } catch (e) {
    const line = /script\.js:(\d+)/.exec(String(e.stack))?.[1];
    return `line :${line ?? "?"} ${e.name}: ${e.message}`;
  }
}

/**
 * Syntax-check JavaScript text. `kind`: "module" (loaded by <script type="module"> or import),
 * "script" (loaded by a classic <script src>), or "auto" for a file nothing declares (either grammar).
 */
export function checkJsSource(source, kind = "auto") {
  if (kind === "module") return nodeCheck(source, true);
  const asScript = scriptCheck(source);
  if (asScript === null || kind === "script") return asScript;
  return nodeCheck(source, true) === null ? null : asScript;
}

function stripQuery(target) {
  return target.replace(/[?#].*$/, "");
}

function resolveTarget(siteDir, fromFile, target) {
  const clean = decodeURI(stripQuery(target));
  if (clean === "" || clean === "/") return join(siteDir, "index.html");
  return clean.startsWith("/") ? join(siteDir, clean) : resolve(dirname(fromFile), clean);
}

function targetExists(path) {
  if (existsSync(path)) {
    return statSync(path).isFile() || existsSync(join(path, "index.html"));
  }
  return extname(path) === "" && existsSync(`${path}.html`);
}

// Yields { target, base }. base "file": the URL resolves against the file that names it (HTML
// attributes, CSS url(), import specifiers). base "doc": it resolves against the page that runs the
// script (fetch, Worker), which this gate takes to be the site root.
function* localRefs(text, ext) {
  const patterns = [];
  if (ext === ".html") {
    patterns.push([/<(?:script|img|link|source|iframe|a|video|audio)\b[^>]*?\b(?:src|href)\s*=\s*["']([^"']+)["']/gi, "file"]);
  }
  if (ext === ".css" || ext === ".html") patterns.push([/url\(\s*["']?([^"')]+)["']?\s*\)/gi, "file"]);
  if (ext === ".js" || ext === ".mjs" || ext === ".html") {
    const base = ext === ".html" ? "file" : "doc";
    patterns.push([/\bfetch\(\s*["'`]([^"'`$]+)["'`]/g, base]);
    patterns.push([/new\s+(?:Shared)?Worker\(\s*["'`]([^"'`$]+)["'`]/g, base]);
    patterns.push([/\b(?:import|importScripts)\(\s*["'`]([^"'`$]+)["'`]/g, "file"]);
  }
  if (ext === ".js" || ext === ".mjs") {
    // Static imports and re-exports with a relative or absolute specifier (bare names need an import map).
    patterns.push([/(?:^|[;\n}])\s*(?:import|export)\b[^'"`;()]*?\bfrom\s*["'](\.{0,2}\/[^"']+)["']/g, "file"]);
    patterns.push([/(?:^|[;\n}])\s*import\s*["'](\.{0,2}\/[^"']+)["']/g, "file"]);
  }
  for (const [re, base] of patterns) {
    for (const m of text.matchAll(re)) yield { target: m[1].trim(), base };
  }
}

/** Run every check on `siteDir`. Returns { ok, failures: [{check, file, message}], stats }. */
export function checkSite(siteDir, options = {}) {
  const root = resolve(siteDir);
  const ignore = ["/api/", ...(options.ignore ?? [])];
  const failures = [];
  const stats = { js: 0, inlineScripts: 0, json: 0, links: 0, files: 0 };
  const fail = (check, file, message) => failures.push({ check, file: relative(root, file) || ".", message });

  if (!existsSync(root) || !statSync(root).isDirectory()) {
    return { ok: false, failures: [{ check: "empty", file: siteDir, message: "site directory does not exist" }], stats };
  }
  if (!existsSync(join(root, "index.html"))) fail("empty", join(root, "index.html"), "index.html is missing");

  const files = walk(root);
  stats.files = files.length;
  const moduleScripts = new Set();
  const classicScripts = new Set();
  const htmlFiles = files.filter((f) => extname(f) === ".html");
  for (const file of htmlFiles) {
    const html = readFileSync(file, "utf8");
    for (const m of html.matchAll(/<script\b([^>]*)>/gi)) {
      const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1]);
      if (!src || EXTERNAL.test(src[1])) continue;
      const type = /type\s*=\s*["']([^"']+)["']/i.exec(m[1])?.[1]?.toLowerCase() ?? "text/javascript";
      if (type === "module") moduleScripts.add(resolveTarget(root, file, src[1]));
      else if (type.includes("javascript")) classicScripts.add(resolveTarget(root, file, src[1]));
    }
  }

  for (const file of files) {
    const name = file.split("/").at(-1);
    const ext = extname(file).toLowerCase();
    const size = statSync(file).size;
    if (SECRET_FILE.test(name)) {
      fail("secrets", file, "secret-bearing file inside the deploy directory; move it out or delete it");
      continue;
    }
    if (NON_EMPTY_EXT.has(ext) && size === 0) fail("empty", file, "file is zero bytes");
    if (ext === ".wasm") {
      const magic = readFileSync(file).subarray(0, 4);
      if (size > 0 && !(magic[0] === 0 && magic[1] === 0x61 && magic[2] === 0x73 && magic[3] === 0x6d)) {
        fail("empty", file, "not a WebAssembly binary (bad magic)");
      }
      continue;
    }
    if (![".js", ".mjs", ".cjs", ".json", ".html", ".css"].includes(ext)) continue;
    const text = readFileSync(file, "utf8");

    if (ext === ".js" || ext === ".mjs" || ext === ".cjs") {
      stats.js += 1;
      // A file loaded both ways must satisfy the stricter classic grammar.
      const kind = classicScripts.has(file) ? "script" : ext === ".mjs" || moduleScripts.has(file) ? "module" : "auto";
      const err = checkJsSource(text, kind);
      if (err) fail("js", file, err);
    }
    if (ext === ".json") {
      stats.json += 1;
      let parsed;
      try {
        parsed = JSON.parse(text);
      } catch (e) {
        fail("json", file, `invalid JSON: ${e.message}`);
        continue;
      }
      if (name === "site-data.json" && dirname(file) === root) {
        for (const message of validateSiteData(parsed, root)) fail("data", file, message);
      }
      continue;
    }
    if (ext === ".html") {
      for (const m of text.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
        const [, attrs, body] = m;
        if (/\bsrc\s*=/.test(attrs) || body.trim() === "") continue;
        const type = /type\s*=\s*["']([^"']+)["']/i.exec(attrs)?.[1]?.toLowerCase() ?? "text/javascript";
        if (type.endsWith("json")) {
          try {
            JSON.parse(body);
          } catch (e) {
            fail("json", file, `inline <script type="${type}"> is invalid JSON: ${e.message}`);
          }
          continue;
        }
        if (type !== "module" && !type.includes("javascript")) continue;
        stats.inlineScripts += 1;
        const err = checkJsSource(body, type === "module" ? "module" : "script");
        if (err) fail("js", file, `inline <script>: ${err}`);
      }
    }
    for (const { target, base } of localRefs(text, ext)) {
      if (EXTERNAL.test(target) || target.startsWith("data:") || ignore.some((p) => target.startsWith(p))) continue;
      stats.links += 1;
      const version = /[?&]v=([^&#]*)/.exec(target);
      if (version && !VERSION_TOKEN.test(version[1])) {
        fail("version", file, `malformed cache-buster in "${target}"`);
      }
      let path;
      try {
        path = resolveTarget(root, base === "doc" ? join(root, "index.html") : file, target);
      } catch {
        fail("links", file, `unparseable link "${target}"`);
        continue;
      }
      if (!path.startsWith(root)) fail("links", file, `"${target}" points outside the site directory`);
      else if (!targetExists(path)) fail("links", file, `"${target}" does not exist in the site directory`);
    }
  }
  if (options.requireData && !existsSync(join(root, "site-data.json"))) {
    fail("data", join(root, "site-data.json"), "site-data.json is missing");
  }
  return { ok: failures.length === 0, failures, stats };
}

function main(argv) {
  const opts = { ignore: [], requireData: false };
  let dir = null;
  let json = false;
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--ignore") opts.ignore.push(argv[++i]);
    else if (a === "--require-data") opts.requireData = true;
    else if (a === "--json") json = true;
    else if (a === "--help" || a === "-h") {
      console.log("Usage: node scripts/check-site-deploy.mjs <site-dir> [--ignore PREFIX]... [--require-data] [--json]");
      return 0;
    } else if (dir === null) dir = a;
    else {
      console.error(`check-site-deploy: unexpected argument ${a}`);
      return 2;
    }
  }
  if (dir === null) {
    console.error("check-site-deploy: missing <site-dir>");
    return 2;
  }
  const report = checkSite(dir, opts);
  if (json) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    for (const f of report.failures) console.error(`  [FAIL] ${f.check.padEnd(7)} ${f.file}: ${f.message}`);
    const s = report.stats;
    const summary = `${s.files} files, ${s.js} JS + ${s.inlineScripts} inline scripts, ${s.json} JSON, ${s.links} local links`;
    if (report.ok) console.log(`check-site-deploy: OK (${summary})`);
    else console.error(`check-site-deploy: DEPLOY BLOCKED, ${report.failures.length} failure(s) (${summary})`);
  }
  return report.ok ? 0 : 1;
}

// Compare real paths: through a symlink (/tmp -> /private/tmp) a plain string compare is false,
// and a gate that silently exits 0 without checking is worse than no gate.
function isMain() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  process.exit(main(process.argv.slice(2)));
}
