package kzg.jvm;

import java.util.Arrays;
import java.util.Random;

/** One internally consistent set of inputs for every operation, from a fixed seed. */
final class Samples {
  final byte[] blob;
  final byte[] z = new byte[32];
  final byte[] commitment;
  final byte[] blobProof;
  final byte[] proof;
  final byte[] y;
  final byte[] cells;
  final byte[] cellProofs;
  final byte[] blobs6;
  final byte[] commitments6;
  final byte[] proofs6;
  final long[] halfIndices = new long[64];
  final byte[] halfCells;
  final long[] allIndices = new long[128];
  final byte[] commitments128;

  Samples(Kzg kzg, long seed) {
    blob = randomBlob(new Random(seed));
    new Random(seed + 1).nextBytes(z);
    z[0] = 0;
    commitment = kzg.blobToCommitment(blob);
    blobProof = kzg.computeBlobProof(blob, commitment);
    byte[][] opening = kzg.computeProof(blob, z);
    proof = opening[0];
    y = opening[1];
    byte[][] extended = kzg.computeCellsAndProofs(blob);
    cells = extended[0];
    cellProofs = extended[1];
    blobs6 = repeat(blob, 6);
    commitments6 = repeat(commitment, 6);
    proofs6 = repeat(blobProof, 6);
    for (int i = 0; i < 64; i++) halfIndices[i] = 64 + i;
    halfCells = Arrays.copyOfRange(cells, 64 * Kzg.BYTES_PER_CELL, 128 * Kzg.BYTES_PER_CELL);
    for (int i = 0; i < 128; i++) allIndices[i] = i;
    commitments128 = repeat(commitment, 128);
  }

  static byte[] randomBlob(Random random) {
    byte[] blob = new byte[Kzg.BYTES_PER_BLOB];
    random.nextBytes(blob);
    for (int i = 0; i < blob.length; i += 32) blob[i] = (byte) (blob[i] & 0x3f); // below the modulus
    return blob;
  }

  private static byte[] repeat(byte[] value, int times) {
    byte[] out = new byte[value.length * times];
    for (int i = 0; i < times; i++) System.arraycopy(value, 0, out, i * value.length, value.length);
    return out;
  }

  static final String[] OPERATIONS = {
    "verifyProof", "verifyBlobProof", "verifyBlobProofBatch6", "verifyCells128", "computeCells",
    "blobToCommitment", "computeBlobProof", "computeCellsAndProofs", "recoverFromHalf"
  };

  /** Runs one operation and checks its result. */
  void run(Kzg kzg, String operation) {
    boolean good;
    switch (operation) {
      case "verifyProof":
        good = kzg.verifyProof(commitment, z, y, proof);
        break;
      case "verifyBlobProof":
        good = kzg.verifyBlobProof(blob, commitment, blobProof);
        break;
      case "verifyBlobProofBatch6":
        good = kzg.verifyBlobProofBatch(blobs6, commitments6, proofs6, 6);
        break;
      case "verifyCells128":
        good = kzg.verifyCellProofBatch(commitments128, allIndices, cells, cellProofs);
        break;
      case "computeCells":
        good = Arrays.equals(cells, kzg.computeCells(blob));
        break;
      case "blobToCommitment":
        good = Arrays.equals(commitment, kzg.blobToCommitment(blob));
        break;
      case "computeBlobProof":
        good = Arrays.equals(blobProof, kzg.computeBlobProof(blob, commitment));
        break;
      case "computeCellsAndProofs":
        good = Arrays.deepEquals(new byte[][] {cells, cellProofs}, kzg.computeCellsAndProofs(blob));
        break;
      case "recoverFromHalf":
        good =
            Arrays.deepEquals(
                new byte[][] {cells, cellProofs}, kzg.recoverCellsAndProofs(halfIndices, halfCells));
        break;
      default:
        throw new IllegalArgumentException(operation);
    }
    if (!good) throw new IllegalStateException(operation + " returned a wrong result");
  }
}
