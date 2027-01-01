// Behaviour that today's binding cannot offer: isolation, cancellation, ordering.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { after, before, test } from "node:test";
import { createEngine, createKzg, exportSnapshot, KzgError } from "../src/index.mjs";
import { digest, makeBlob, path } from "./helpers.mjs";

let kzg;
let engine;
let snapshot;
const blobs = Array.from({ length: 5 }, (_, index) => makeBlob(`pool-${index}`));

before(async () => {
  kzg = await createKzg({ engine: "wasm", workers: 3 });
  snapshot = await exportSnapshot(kzg);
  engine = await createEngine({ snapshot });
});
after(() => kzg.close());

test("a sidecar keeps blob order and equals the single-threaded result", async () => {
  const progress = [];
  const sidecar = await kzg.createSidecar(blobs, { onProgress: (finished) => progress.push(finished) });
  assert.deepEqual(progress, [1, 2, 3, 4, 5]);
  assert.equal(sidecar.cellProofs.length, 5 * 128);
  blobs.forEach((blob, index) => {
    const [, proofs] = engine.computeCellsAndKzgProofs(blob);
    assert.equal(digest([sidecar.commitments[index]]), digest([engine.blobToKzgCommitment(blob)]));
    assert.equal(digest(sidecar.cellProofs.slice(index * 128, (index + 1) * 128)), digest(proofs));
    assert.equal(sidecar.versionedHashes[index][0], 1);
  });
});

test("input is copied at the call, so later writes do not change the result", async () => {
  const blob = makeBlob("mutate");
  const expected = engine.blobToKzgCommitment(blob);
  const busy = Array.from({ length: 6 }, () => kzg.computeCells(blob));
  const pending = kzg.blobToKzgCommitment(blob);
  blob.fill(0);
  assert.deepEqual(await pending, expected);
  await Promise.all(busy);
});

test("invalid arguments reject before any worker is involved", async () => {
  await assert.rejects(kzg.blobToKzgCommitment(new Uint8Array(3)), /Expected blob to be 131072 bytes/);
  await assert.rejects(kzg.blobToKzgCommitment("0x00"), TypeError);
  await assert.rejects(kzg.verifyCellKzgProofBatch([], [1], [], []), /same length/);
  await assert.rejects(kzg.recoverCellsAndKzgProofs([0.5], [new Uint8Array(2048)]), /non-negative integer/);
});

test("a library error rejects one call and leaves the pool usable", async () => {
  const invalid = new Uint8Array(131072).fill(0xff);
  await assert.rejects(kzg.blobToKzgCommitment(invalid), (error) => error instanceof KzgError && error.code === "C_KZG_BADARGS");
  assert.equal((await kzg.blobToKzgCommitment(blobs[0])).length, 48);
});

test("sharded verification agrees with one batch, for valid, tampered and malformed cells", async () => {
  const [cells, proofs] = engine.computeCellsAndKzgProofs(blobs[0]);
  const [moreCells, moreProofs] = engine.computeCellsAndKzgProofs(blobs[1]);
  const commitments = [0, 1].flatMap((index) => Array(128).fill(engine.blobToKzgCommitment(blobs[index])));
  const indices = [...Array(128).keys(), ...Array(128).keys()];
  const batch = [commitments, indices, [...cells, ...moreCells], [...proofs, ...moreProofs]];
  assert.equal(await kzg.verifyCellKzgProofBatch(...batch), true);
  assert.equal(await kzg.verifyCellKzgProofBatch([], [], [], []), true);

  for (const position of [0, 100, 255]) {
    const tampered = batch.with(3, batch[3].with(position, batch[3][(position + 1) % 256]));
    assert.equal(engine.verifyCellKzgProofBatch(...tampered), false);
    assert.equal(await kzg.verifyCellKzgProofBatch(...tampered), false);
  }
  const malformed = batch.with(3, batch[3].with(255, new Uint8Array(48)).with(0, batch[3][1]));
  assert.throws(() => engine.verifyCellKzgProofBatch(...malformed), { code: "C_KZG_BADARGS" });
  await assert.rejects(kzg.verifyCellKzgProofBatch(...malformed), { code: "C_KZG_BADARGS" });
});

test("aborting stops a running proof and a queued one, and the pool recovers", async () => {
  const single = await createKzg({ engine: "wasm", workers: 1, snapshot });
  const controller = new AbortController();
  const running = single.computeCellsAndKzgProofs(blobs[0], { signal: controller.signal });
  const queued = single.computeCellsAndKzgProofs(blobs[1], { signal: controller.signal });
  const survivor = single.blobToKzgCommitment(blobs[2]);
  setTimeout(() => controller.abort(), 50);
  const start = performance.now();
  await assert.rejects(running, { name: "AbortError" });
  await assert.rejects(queued, { name: "AbortError" });
  assert.ok(performance.now() - start < 1000, "the caller is released at once");
  assert.deepEqual(await survivor, engine.blobToKzgCommitment(blobs[2]));
  single.close();
});

test("an urgent verification overtakes queued bulk work", async () => {
  const single = await createKzg({ engine: "wasm", workers: 1, snapshot });
  const order = [];
  const bulk = [0, 1, 2].map((index) => single.computeCells(blobs[index]).then(() => order.push(`bulk${index}`)));
  const urgent = single.blobToKzgCommitment(blobs[0]).then(() => order.push("urgent"));
  await Promise.all([...bulk, urgent]);
  assert.deepEqual(order, ["bulk0", "urgent", "bulk1", "bulk2"]);
  single.close();
});

test("bulk work is not starved by a stream of urgent calls", async () => {
  const single = await createKzg({ engine: "wasm", workers: 1, snapshot });
  const order = [];
  const [cells, proofs] = engine.computeCellsAndKzgProofs(blobs[0]);
  const commitment = engine.blobToKzgCommitment(blobs[0]);
  const verify = () => single.verifyCellKzgProofBatch([commitment], [0], [cells[0]], [proofs[0]]).then(() => order.push("urgent"));
  const first = verify();
  const bulk = single.computeCells(blobs[0]).then(() => order.push("bulk"));
  await Promise.all([first, bulk, ...Array.from({ length: 30 }, verify)]);
  assert.ok(order.indexOf("bulk") <= 10, `bulk finished at position ${order.indexOf("bulk")}`);
  single.close();
});

test("closing rejects outstanding work and later calls", async () => {
  const single = await createKzg({ engine: "wasm", workers: 1, snapshot });
  const pending = [single.computeCells(blobs[0]), single.computeCells(blobs[1])];
  single.close();
  for (const call of pending) await assert.rejects(call, { code: "POOL_CLOSED" });
  await assert.rejects(single.computeCells(blobs[0]), { code: "POOL_CLOSED" });
});

test("an idle pool does not keep the process alive", () => {
  const script = `
    import { createKzg } from ${JSON.stringify(new URL("../src/index.mjs", import.meta.url).href)};
    const kzg = await createKzg({ engine: "wasm", workers: 1 });
    await kzg.blobToKzgCommitment(new Uint8Array(131072));
    console.log("done");`;
  const run = spawnSync(process.execPath, ["--input-type=module", "-e", script], { timeout: 60_000, encoding: "utf8" });
  assert.equal(run.stdout.trim(), "done", run.stderr);
  assert.equal(run.signal, null);
  assert.equal(run.status, 0);
});

test("the published files need no native addon and no install script", async () => {
  const { default: manifest } = await import(path("../package.json"), { with: { type: "json" } });
  assert.ok(!["preinstall", "install", "postinstall", "prepare"].some((name) => name in manifest.scripts));
  assert.equal(manifest.dependencies, undefined);
  assert.ok(manifest.files.every((file) => !file.endsWith(".node")));
});
