// Measures one backend in its own process and prints one JSON line.
//
//   node bench/run-one.mjs '{"backend":"pool","blobs":6,"rounds":3,"precompute":0,"workers":4}'
//
// While the sidecar is built, an HTTP server in the same process answers a steady
// stream of requests. Their latency is what the application's users feel.
import { fork } from "node:child_process";
import { createServer } from "node:http";
import { loadavg } from "node:os";
import { digest, makeBlob, median } from "../test/helpers.mjs";
import { backends } from "./backends.mjs";

const options = { blobs: 6, rounds: 3, precompute: 0, workers: 4, ...JSON.parse(process.argv[2] ?? "{}") };
const round = (value) => Math.round(value * 10) / 10;

const blobs = Array.from({ length: options.blobs }, (_, index) => makeBlob(`bench-${index}`));
const loadBefore = loadavg()[0];

const start = performance.now();
const backend = await backends[options.backend](options);
const setupMs = performance.now() - start;

// The client is a separate process, so a blocked server cannot also block the clock.
const server = createServer((request, response) => response.end("ok"));
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const client = fork(new URL("./http-client.mjs", import.meta.url), [String(server.address().port)]);
await new Promise((resolve) => client.once("message", resolve));

await backend.sidecar(blobs.slice(0, 1)); // warm-up; the pool still starts its other workers in round one
const totals = [];
const latencies = [];
let result;
for (let index = 0; index < options.rounds; index++) {
  client.send("start");
  await new Promise((resolve) => setTimeout(resolve, 50));
  const begin = performance.now();
  result = await backend.sidecar(blobs);
  totals.push(performance.now() - begin);
  const samples = await new Promise((resolve) => {
    client.once("message", resolve);
    client.send("stop");
  });
  latencies.push(...samples);
}
latencies.sort((a, b) => a - b);

console.log(
  JSON.stringify({
    ...options,
    setupMs: round(setupMs),
    medianMs: round(median(totals)),
    roundsMs: totals.map(round),
    httpRequests: latencies.length,
    httpP50: round(latencies[Math.floor(latencies.length * 0.5)]),
    httpP99: round(latencies[Math.floor(latencies.length * 0.99)]),
    httpMax: round(latencies.at(-1)),
    rssMB: Math.round(process.memoryUsage().rss / 1e6),
    digest: digest([...result.commitments, ...result.cellProofs]).slice(0, 16),
    load: [round(loadBefore), round(loadavg()[0])],
  }),
);
backend.close();
client.kill();
server.close();
process.exit(0);
