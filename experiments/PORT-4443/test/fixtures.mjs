// Runs the official consensus fixtures from ethereum/c-kzg-4844/tests against any
// object that has the c-kzg function set (synchronous or promise-returning).
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import yaml from "js-yaml";

const bytes = (hex) => new Uint8Array(Buffer.from(hex.slice(2), "hex"));
const hex = (value) => `0x${Buffer.from(value).toString("hex")}`;
const all = (values) => values.map(bytes);

const SUITES = {
  blob_to_kzg_commitment: { method: "blobToKzgCommitment", args: (i) => [bytes(i.blob)], out: hex },
  compute_kzg_proof: {
    method: "computeKzgProof",
    args: (i) => [bytes(i.blob), bytes(i.z)],
    out: (pair) => pair.map(hex),
  },
  compute_blob_kzg_proof: {
    method: "computeBlobKzgProof",
    args: (i) => [bytes(i.blob), bytes(i.commitment)],
    out: hex,
  },
  verify_kzg_proof: {
    method: "verifyKzgProof",
    args: (i) => [bytes(i.commitment), bytes(i.z), bytes(i.y), bytes(i.proof)],
  },
  verify_blob_kzg_proof: {
    method: "verifyBlobKzgProof",
    args: (i) => [bytes(i.blob), bytes(i.commitment), bytes(i.proof)],
  },
  verify_blob_kzg_proof_batch: {
    method: "verifyBlobKzgProofBatch",
    args: (i) => [all(i.blobs), all(i.commitments), all(i.proofs)],
  },
  compute_cells: { method: "computeCells", args: (i) => [bytes(i.blob)], out: (cells) => cells.map(hex) },
  compute_cells_and_kzg_proofs: {
    method: "computeCellsAndKzgProofs",
    args: (i) => [bytes(i.blob)],
    out: ([cells, proofs]) => [cells.map(hex), proofs.map(hex)],
  },
  recover_cells_and_kzg_proofs: {
    method: "recoverCellsAndKzgProofs",
    args: (i) => [i.cell_indices, all(i.cells)],
    out: ([cells, proofs]) => [cells.map(hex), proofs.map(hex)],
  },
  verify_cell_kzg_proof_batch: {
    method: "verifyCellKzgProofBatch",
    args: (i) => [all(i.commitments), i.cell_indices, all(i.cells), all(i.proofs)],
  },
};

export function loadFixtures(root) {
  return Object.entries(SUITES).flatMap(([suite, spec]) => {
    const base = join(root, suite, "kzg-mainnet");
    return readdirSync(base).map((name) => {
      const { input, output } = yaml.load(readFileSync(join(base, name, "data.yaml"), "utf8"));
      return { suite, name, input, output, ...spec };
    });
  });
}

/** Returns the names of the fixtures whose result differs from the official one. */
export async function runFixtures(kzg, fixtures) {
  const failures = [];
  await Promise.all(
    fixtures.map(async ({ name, input, output, method, args, out = (value) => value }) => {
      let actual;
      try {
        actual = out(await kzg[method](...args(input)));
      } catch {
        // The fixtures mark input that must be rejected with a null output.
        actual = null;
      }
      if (JSON.stringify(actual) !== JSON.stringify(output)) failures.push(name);
    }),
  );
  return failures;
}
