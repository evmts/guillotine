// Runs every configuration in turn, in fresh processes, for several passes, so slow
// drift of a shared machine hits all of them alike. Fails if any output differs.
//
//   node bench/compare.mjs [--passes 3] [--configs bench/configs.json]
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { cpus } from "node:os";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { median } from "../test/helpers.mjs";
import { available } from "./backends.mjs";

const here = (name) => fileURLToPath(new URL(name, import.meta.url));
const { values } = parseArgs({
  options: {
    passes: { type: "string", default: "3" },
    configs: { type: "string", default: here("./configs.json") },
  },
});
const configs = JSON.parse(readFileSync(values.configs, "utf8"));
const whole = (value) => Math.round(value);
const results = new Map(configs.map((config) => [JSON.stringify(config), []]));

for (let pass = 0; pass < Number(values.passes); pass++) {
  for (const config of configs) {
    if (!available(config.backend)) continue;
    const run = spawnSync(process.execPath, [here("./run-one.mjs"), JSON.stringify(config)], { encoding: "utf8" });
    if (run.status !== 0) {
      console.error(`${config.backend} failed:\n${run.stderr}`);
      process.exitCode = 1;
      continue;
    }
    const line = JSON.parse(run.stdout.trim().split("\n").at(-1));
    console.log(JSON.stringify(line));
    results.get(JSON.stringify(config)).push(line);
  }
}

console.log(`\n${cpus()[0].model}, ${cpus().length} cores, Node.js ${process.version}`);
console.table(
  [...results.values()].filter((lines) => lines.length > 0).map((lines) => {
    const rounds = lines.flatMap((line) => line.roundsMs);
    return {
      backend: lines[0].backend,
      precompute: lines[0].precompute,
      "setup ms": whole(median(lines.map((line) => line.setupMs))),
      "sidecar ms": whole(median(rounds)),
      range: `${whole(Math.min(...rounds))}-${whole(Math.max(...rounds))}`,
      rounds: rounds.length,
      "http p99 ms": whole(median(lines.map((line) => line.httpP99))),
      "http max ms": whole(Math.max(...lines.map((line) => line.httpMax))),
      "rss MB": median(lines.map((line) => line.rssMB)),
    };
  }),
);
const digests = new Set([...results.values()].flat().map((line) => line.digest));
console.log(digests.size === 1 ? `all backends returned identical bytes (${[...digests][0]})` : "OUTPUTS DIFFER");
if (digests.size !== 1) process.exitCode = 1;
