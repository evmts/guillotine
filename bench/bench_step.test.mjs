// Static checks of the benchmark build wiring. These read the source text; they
// do not evaluate the Zig build graph. Run: node --test bench/bench_step.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

const read = (name) => readFileSync(join(import.meta.dirname, name), "utf8");
const source = read("bench_step.zig");

test("bench-chains reaches every chain only through the ordered runs", () => {
  const steps = [...source.matchAll(/chains_bench_step\.dependOn\((.*)\);/g)].map((match) => match[1]);
  assert.deepEqual(steps, ["orderChainRuns(b, repository, chain_exes.items, chain_bridges.items)"]);
  const chains = [...source.matchAll(/const (\w+)_bench_step = b\.step\("bench-chain-/g)].map((match) => match[1]);
  assert.ok(chains.length > 0);
  for (const exe of [...chains.map((name) => `${name}_bench_exe`), "chain_exe"]) {
    assert.ok(source.includes(`chain_exes.append(b.allocator, ${exe})`), `${exe} is missing from bench-chains`);
  }
});

test("every benchmark run step forwards command-line arguments", () => {
  const runs = [...source.matchAll(/(\w+)\.has_side_effects = true;/g)].map((match) => match[1]);
  assert.ok(runs.includes("chain_run"));
  for (const run of runs) {
    assert.ok(source.includes(` ${run}.addPassthruArgs();`), `${run} drops arguments`);
  }
});

test("the manifest minimum matches the documented Zig version", () => {
  const documented = read("README.md").match(/with Zig (\d+\.\d+\.\d+)/)?.[1];
  assert.ok(documented);
  assert.equal(read("build.zig.zon").match(/\.minimum_zig_version = "([^"]+)"/)?.[1], documented);
});
