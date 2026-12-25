// Every backend must agree with the official consensus fixtures.
//
//   CKZG_FIXTURES=<c-kzg-4844>/tests node --test test/consensus.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { createEngine, createKzg } from "../src/index.mjs";
import { loadFixtures, runFixtures } from "./fixtures.mjs";
import { loadAddon, path } from "./helpers.mjs";

const root = process.env.CKZG_FIXTURES;
const skip = root ? false : "set CKZG_FIXTURES to the tests directory of ethereum/c-kzg-4844";
const fixtures = root ? loadFixtures(root) : [];

test("the fixture set is complete", { skip }, () => {
  assert.equal(fixtures.length, 325);
});

for (const name of ["baseline", "async"]) {
  const addon = loadAddon(name);
  test(`${name}.node matches the consensus fixtures`, { skip: skip || (addon ? false : `dist/${name}.node is not built`) }, async () => {
    await addon.loadTrustedSetup(0, path("../dist/trusted_setup.txt"));
    assert.deepEqual(await runFixtures(addon, fixtures), []);
  });
}

for (const precompute of [0, 4]) {
  test(`WebAssembly pool matches the consensus fixtures, precompute ${precompute}`, { skip }, async () => {
    const kzg = await createKzg({ engine: "wasm", precompute });
    assert.deepEqual(await runFixtures(kzg, fixtures), []);
    kzg.close();
  });
}

test("synchronous WebAssembly engine matches the consensus fixtures", { skip }, async () => {
  assert.deepEqual(await runFixtures(await createEngine(), fixtures), []);
});
