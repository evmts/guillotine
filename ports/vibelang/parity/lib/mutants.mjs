// How much a differential corpus can see. Each mutant is the port with one token changed, compiled
// ahead of time like the port. A mutant that still equals the baseline shows a rule no case tests.
import fs from "node:fs";
import path from "node:path";
import { random } from "./ops.mjs";

const SWAPS = [["<=", "<"], [">=", ">"], ["===", "!=="], ["!==", "==="], ["&&", "||"], ["||", "&&"], ["+", "-"], ["-", "+"], ["*", "+"], ["/", "*"], ["%", "/"], ["<<", ">>"], [">>", "<<"], ["&", "|"], ["|", "&"], ["^", "&"], ["<", "<="], [">", ">="], ["true", "false"], ["false", "true"]];
const TOKEN = /("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|\/\/[^\n]*|\/\*[\s\S]*?\*\/|\/(?![\s/*])(?:[^/\\\n]|\\.)+\/(?=[.\w]))|\b(\d+)(n?)\b|(=>|\+\+|--|[+\-*/%&|^]=)|(<=|>=|===|!==|&&|\|\||<<|>>)|(?<= )([+\-*/%&|^<>])(?= )|\b(true|false)\b/g;

/** Every single-token change of `source` outside comments, imports and type positions. */
export function mutantsOf(source) {
  const out = [];
  const add = (at, was, now) => {
    const line = source.slice(0, at).split("\n").length, text = source.split("\n")[line - 1];
    if (/^\s*(import|export (type|error)|type|error)\b/.test(text)) return;
    // `A | B` after a result type lists errors; it is no expression.
    if ((was === "|" || was === "&") && /\)\s*:[^{]*!/.test(text)) return;
    if (was === "|" && /^\| (null|undefined|string|number|bigint|boolean)\b/.test(source.slice(at))) return;
    out.push({ line, was, now, key: `${was} -> ${now} in ${text.trim()}`, source: source.slice(0, at) + now + source.slice(at + was.length) });
  };
  for (const m of source.matchAll(TOKEN)) {
    if (m[1]) {
      const hex = /^["']([0-9a-f]{8,})["']$/.exec(m[1]);
      if (hex) add(m.index, m[1], m[1].slice(0, -3) + (m[1].at(-3) === "0" ? "1" : "0") + m[1].slice(-2));
    } else if (m[2]) add(m.index, m[0], `${BigInt(m[2]) + 1n}${m[3]}`);
    else if (m[4]) continue;
    else { const was = m[5] ?? m[6] ?? m[7]; add(m.index, was, SWAPS.find(([a]) => a === was)[1]); }
  }
  return out;
}

/**
 * Survivors against `<implementation>.equivalent.json`, which gives the reason why a change alters
 * nothing. An entry that names no survivor is out of date and counts as a problem too.
 */
export function judgeSurvivors(survivors, tried, known) {
  const open = survivors.filter((m) => !known[m.key]);
  const stale = Object.keys(known).filter((k) => tried.some((m) => m.key === k) && !survivors.some((m) => m.key === k));
  return { open, stale };
}

/** A seeded sample, so that a limited run is the same run next time. */
export function sampleMutants(all, limit, seed) {
  if (all.length <= limit) return all;
  const r = random(seed);
  return all.map((m) => [r.u64(), m]).sort((a, b) => (a[0] < b[0] ? -1 : 1)).slice(0, limit).map((x) => x[1]);
}

/** Copy a candidate's sources to `dir`, keeping their relative places, with `file` replaced. */
export function plant({ sources, base, dir, file, source }) {
  fs.rmSync(dir, { recursive: true, force: true });
  for (const s of sources) {
    const relative = path.relative(base, s);
    if (relative === ".." || relative.startsWith(".." + path.sep) || path.isAbsolute(relative)) {
      throw new Error("mutation source outside the repository");
    }
    const to = path.join(dir, relative);
    fs.mkdirSync(path.dirname(to), { recursive: true });
    fs.writeFileSync(to, s === file ? source : fs.readFileSync(s));
  }
}
