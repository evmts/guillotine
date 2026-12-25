// A small Zig lexer and declaration scanner. It reads tokens, not text, so a `test` inside a comment
// or a string is never counted. It lists tests, `pub` and `export` declarations (qualified by their
// container), and file imports. It does not evaluate comptime code: a declaration that only a
// comptime expression creates is invisible to it, and the README says so.

const ID = /[A-Za-z_][A-Za-z0-9_]*/y;
const NUM = /[0-9][A-Za-z0-9_]*(?:\.[0-9][A-Za-z0-9_]*)?/y;

/** Tokenize Zig source. Throws on an unterminated literal: a file we cannot read is never counted as empty. */
export function tokenize(src) {
  const out = [];
  let i = 0;
  const n = src.length;
  while (i < n) {
    const c = src[i];
    if (c === " " || c === "\t" || c === "\n" || c === "\r" || c === "\uFEFF") { i++; continue; }
    if (c === "/" && src[i + 1] === "/") {
      const e = src.indexOf("\n", i);
      i = e < 0 ? n : e;
      continue;
    }
    if (c === "\\" && src[i + 1] === "\\") {
      const e = src.indexOf("\n", i);
      const end = e < 0 ? n : e;
      out.push({ k: "str", v: src.slice(i + 2, end), at: i });
      i = end;
      continue;
    }
    if (c === '"' || (c === "@" && src[i + 1] === '"')) {
      const start = c === "@" ? i + 1 : i;
      const e = closing(src, start, '"');
      out.push({ k: c === "@" ? "id" : "str", v: src.slice(start + 1, e), at: i });
      i = e + 1;
      continue;
    }
    if (c === "'") {
      const e = closing(src, i, "'");
      out.push({ k: "chr", v: src.slice(i + 1, e), at: i });
      i = e + 1;
      continue;
    }
    if (c === "@") {
      ID.lastIndex = i + 1;
      const m = ID.exec(src);
      if (!m) throw new Error(`stray @ at offset ${i}`);
      out.push({ k: "builtin", v: m[0], at: i });
      i = ID.lastIndex;
      continue;
    }
    ID.lastIndex = i;
    const id = ID.exec(src);
    if (id) { out.push({ k: "id", v: id[0], at: i }); i = ID.lastIndex; continue; }
    NUM.lastIndex = i;
    const num = NUM.exec(src);
    if (num) { out.push({ k: "num", v: num[0], at: i }); i = NUM.lastIndex; continue; }
    out.push({ k: "p", v: c, at: i });
    i++;
  }
  return out;
}

function closing(src, start, quote) {
  for (let i = start + 1; i < src.length; i++) {
    if (src[i] === "\\") i++;
    else if (src[i] === quote) return i;
    else if (src[i] === "\n") break;
  }
  throw new Error(`unterminated ${quote} literal at offset ${start}`);
}

const CONTAINERS = new Set(["struct", "union", "enum", "opaque"]);

/** Scan one Zig file: { tests, api, exports, imports, codeLines }. */
export function scan(src) {
  const t = tokenize(src);
  const tests = [];
  const api = [];
  const exports = [];
  const imports = new Set();
  // Each frame: { kind: "container"|"fn"|"block", name, open }. `open` is false under a private declaration.
  const stack = [{ kind: "container", name: "", open: true }];
  let pending = null;
  const top = () => stack[stack.length - 1];
  const qualify = (name) => [...stack.map((f) => f.name).filter(Boolean), name].join(".");

  for (let i = 0; i < t.length; i++) {
    const x = t[i];
    if (x.k === "builtin" && x.v === "import" && t[i + 1]?.v === "(" && t[i + 2]?.k === "str") imports.add(t[i + 2].v);
    if (x.k === "p") {
      if (x.v === "{") {
        const parent = top();
        stack.push(pending ?? { kind: "block", name: "", open: false });
        // A type function `fn List(T) type { return struct {` exposes the struct under its own name.
        if (stack[stack.length - 1].kind === "block" && parent.kind === "container") stack[stack.length - 1].open = false;
        pending = null;
      } else if (x.v === "}") {
        if (stack.length === 1) throw new Error(`unbalanced } at offset ${x.at}`);
        stack.pop();
      } else if (x.v === ";" && pending?.kind !== "container") pending = null;
      continue;
    }
    if (x.k !== "id") continue;
    const here = top();
    if (CONTAINERS.has(x.v)) {
      const label = containerLabel(t, i, here);
      if (label) pending = label;
      continue;
    }
    if (here.kind !== "container") continue;
    if (x.v === "test" && (t[i + 1]?.k === "str" || t[i + 1]?.k === "id" || t[i + 1]?.v === "{")) {
      const named = t[i + 1].v !== "{";
      tests.push(qualify(named ? t[i + 1].v : "<anonymous>"));
      pending = { kind: "block", name: "", open: false };
      if (named) i++;
      continue;
    }
    if (x.v === "fn" && t[i + 1]?.k === "id") {
      const mods = modifiers(t, i);
      const name = t[i + 1].v;
      if (mods.has("export")) exports.push(name);
      const open = here.open && (mods.has("pub") || mods.has("export"));
      if (open) api.push(`fn ${qualify(name)}`);
      const body = bodyStart(t, i + 2);
      if (body < 0) continue;
      const typeFn = t[body - 1]?.k === "id" && t[body - 1].v === "type";
      for (let j = i; j < body; j++) if (t[j].k === "builtin" && t[j].v === "import" && t[j + 2]?.k === "str") imports.add(t[j + 2].v);
      pending = { kind: "fn", name: typeFn ? `${name}()` : "", open: open && typeFn };
      i = body - 1;
      continue;
    }
    if ((x.v === "const" || x.v === "var") && t[i + 1]?.k === "id") {
      const mods = modifiers(t, i);
      const name = t[i + 1].v;
      if (mods.has("export")) exports.push(name);
      if (here.open && (mods.has("pub") || mods.has("export"))) api.push(`${x.v} ${qualify(name)}`);
      i++;
    }
  }
  if (stack.length !== 1) throw new Error("unbalanced { at end of file");
  return { tests, api, exports, imports: [...imports].sort(), codeLines: codeLines(src, t) };
}

/** The frame a `struct {` opens: named by its `const`, or by the type function that returns it. */
function containerLabel(t, i, here) {
  let j = i + 1;
  if (t[j]?.v === "(") j = matchParen(t, j) + 1;
  if (t[j]?.v !== "{") return null;
  let b = i - 1;
  while (t[b]?.k === "id" && (t[b].v === "packed" || t[b].v === "extern")) b--;
  if (t[b]?.v === "return" && here.kind === "fn") return { kind: "container", name: "", open: here.open };
  if (t[b]?.v === "=") {
    for (let k = b - 1; k >= 0 && t[k].v !== ";" && t[k].v !== "{" && t[k].v !== "}"; k--) {
      if ((t[k].v === "const" || t[k].v === "var") && t[k + 1]?.k === "id")
        return { kind: "container", name: t[k + 1].v, open: here.open && here.kind === "container" && modifiers(t, k).has("pub") };
    }
  }
  return { kind: "container", name: "<anonymous>", open: false };
}

function modifiers(t, i) {
  const mods = new Set();
  for (let b = i - 1; b >= 0; b--) {
    if (t[b].k === "str" && t[b - 1]?.v === "extern") continue;
    if (t[b].k !== "id" || !["pub", "export", "extern", "inline", "noinline", "threadlocal", "comptime"].includes(t[b].v)) break;
    mods.add(t[b].v);
  }
  return mods;
}

function matchParen(t, i) {
  let d = 0;
  for (; i < t.length; i++) {
    if (t[i].k !== "p") continue;
    if (t[i].v === "(") d++;
    else if (t[i].v === ")" && --d === 0) return i;
  }
  throw new Error("unbalanced (");
}

/** Index of the `{` that opens a function body, or -1 for a bodiless declaration. */
function bodyStart(t, i) {
  if (t[i]?.v !== "(") return -1;
  for (let j = matchParen(t, i) + 1; j < t.length; j++) {
    if (t[j].k === "p" && t[j].v === "(") { j = matchParen(t, j); continue; }
    if (t[j].k === "p" && t[j].v === ";") return -1;
    if (t[j].k !== "p" || t[j].v !== "{") continue;
    // `error{A,B}!T` and `struct { ... }` in a return type are not the body.
    let b = j - 1;
    if (t[b].k === "p" && t[b].v === ")") return j;
    if (t[b].v === "error" || CONTAINERS.has(t[b].v)) {
      let d = 0;
      for (; j < t.length; j++) {
        if (t[j].k === "p" && t[j].v === "{") d++;
        else if (t[j].k === "p" && t[j].v === "}" && --d === 0) break;
      }
      continue;
    }
    return j;
  }
  return -1;
}

function codeLines(src, t) {
  const lines = new Set();
  let line = 0, at = 0;
  for (const x of t) {
    while (at < x.at) if (src[at++] === "\n") line++;
    lines.add(line);
  }
  return lines.size;
}
