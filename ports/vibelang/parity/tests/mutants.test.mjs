import test from "node:test";
import assert from "node:assert/strict";
import { judgeSurvivors, mutantsOf, sampleMutants } from "../lib/mutants.mjs";

const changes = (s) => mutantsOf(s).map((m) => `${m.was}>${m.now}`);

test("each mutant changes one token and nothing else", () => {
  const src = 'const K = 25n\nif (a < b && c === 3n) return x * y\n';
  assert.deepEqual(changes(src), ["25n>26n", "<><=", "&&>||", "===>!==", "3n>4n", "*>+"]);
  for (const m of mutantsOf(src)) assert.equal(m.source.length - src.length, m.now.length - m.was.length);
});
test("comments, imports, declared errors and arrows are left alone; hex strings are data", () => {
  assert.deepEqual(changes('// a < 3\nimport { a } from "./1.vibe"\nexport error E { a: 1 }\nconst f = (x) => x\n'), []);
  assert.deepEqual(changes("effect function f(a: bigint): bigint!A | B {\nfunction g(a: string | null) {\n"), []);
  assert.deepEqual(changes('const S = "8fc6f667"\nconst t = "ok 1"\n'), ['"8fc6f667">"8fc6f607"']);
});
test("a limited run is the same run each time", () => {
  const all = mutantsOf("const a = 1 + 2 + 3 + 4 + 5 + 6\n");
  assert.deepEqual(sampleMutants(all, 4, 7), sampleMutants(all, 4, 7));
  assert.equal(sampleMutants(all, 4, 7).length, 4);
});
test("a survivor needs a reason, and a reason needs a survivor", () => {
  const m = (key) => ({ key });
  assert.deepEqual(judgeSurvivors([m("a"), m("b")], [m("a"), m("b"), m("c")], { a: "tie", c: "gone", d: "not tried" }), { open: [m("b")], stale: ["c"] });
});

test("reject a suite import outside the repository before copying it", async () => {
  const { plant: copyMutant } = await import("../lib/mutants.mjs");
  const fs = await import("node:fs");
  const path = await import("node:path");
  const os = await import("node:os");
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "mutation-test-"));
  try {
    const file = path.join(base, "..", "external.vibe");
    assert.throws(() => copyMutant({ sources: [file], base, dir: path.join(base, "out"), file, source: "" }), /outside the repository/);
  } finally {
    fs.rmSync(base, { recursive: true, force: true });
  }
});
