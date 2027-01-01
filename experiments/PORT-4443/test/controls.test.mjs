// Negative controls: each check used in this experiment must fail on a deliberately
// broken variant. A check that cannot fail proves nothing.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";
import { createEngine, createKzg, Engine, exportSnapshot } from "../src/index.mjs";
import { loadFixtures, runFixtures } from "./fixtures.mjs";
import { digest, makeBlob, path } from "./helpers.mjs";

const root = process.env.CKZG_FIXTURES;
const blobs = [0, 1, 2].map((index) => makeBlob(`control-${index}`));
let kzg;
let engine;
let snapshot;

before(async () => {
  kzg = await createKzg({ engine: "wasm", workers: 3 });
  snapshot = await exportSnapshot(kzg);
  engine = await createEngine({ snapshot });
});
after(() => kzg.close());

/** The longest time the event loop went without a turn while `work` ran. */
async function longestStall(work) {
  let longest = 0;
  let last = performance.now();
  const timer = setInterval(() => {
    longest = Math.max(longest, performance.now() - last);
    last = performance.now();
  }, 5);
  await new Promise((resolve) => setTimeout(resolve, 20));
  await work();
  await new Promise((resolve) => setTimeout(resolve, 20));
  clearInterval(timer);
  return longest;
}

// Finds a byte that matters: most of the image is curve points and roots of unity,
// and any byte whose change alters a commitment will do.
function corrupt(image) {
  const reference = engine.blobToKzgCommitment(blobs[0]);
  const module = new WebAssembly.Module(readFileSync(path("../dist/ckzg.wasm")));
  for (let offset = image.length >> 2; offset < image.length; offset += 40_009) {
    if (image[offset] === 0) continue;
    const copy = image.slice();
    copy[offset] ^= 1;
    const broken = new Engine(new WebAssembly.Instance(module, {}));
    broken.restore(copy);
    if (digest([broken.blobToKzgCommitment(blobs[0])]) !== digest([reference])) return { copy, broken };
  }
  throw new Error("no sensitive byte found");
}

test("one flipped bit in a snapshot is refused by its digest and seen by the fixtures", async () => {
  const { copy, broken } = corrupt(snapshot.image);
  await assert.rejects(createEngine({ snapshot: { image: copy, digest: snapshot.digest } }), { code: "SNAPSHOT" });
  if (!root) return;
  const suite = loadFixtures(root).filter((fixture) => fixture.suite === "blob_to_kzg_commitment");
  assert.deepEqual(await runFixtures(engine, suite), []);
  assert.notEqual((await runFixtures(broken, suite)).length, 0);
});

test("results returned in completion order would be noticed", async () => {
  const expected = digest(blobs.map((blob) => engine.blobToKzgCommitment(blob)));
  const inOrder = await kzg.createSidecar(blobs);
  assert.equal(digest(inOrder.commitments), expected);
  assert.notEqual(digest([...inOrder.commitments].reverse()), expected);
});

test("a dropped shard would be noticed", async () => {
  const [cells, proofs] = engine.computeCellsAndKzgProofs(blobs[0]);
  const commitments = Array(128).fill(engine.blobToKzgCommitment(blobs[0]));
  const tampered = proofs.with(127, proofs[0]);
  const batch = [commitments, [...Array(128).keys()], cells, tampered];
  assert.equal(await kzg.verifyCellKzgProofBatch(...batch), false);
  // The broken variant checks the first half only, and so accepts the bad proof.
  assert.equal(await kzg.verifyCellKzgProofBatch(...batch.map((column) => column.slice(0, 64))), true);
});

test("the stall probe catches synchronous work and clears the pool", async () => {
  const blocked = await longestStall(async () => engine.computeCellsAndKzgProofs(blobs[0]));
  const free = await longestStall(() => kzg.computeCellsAndKzgProofs(blobs[0]));
  assert.ok(blocked > 200, `synchronous call stalled the loop for ${blocked.toFixed(0)} ms`);
  assert.ok(free < 100, `pool call stalled the loop for ${free.toFixed(0)} ms`);
});
