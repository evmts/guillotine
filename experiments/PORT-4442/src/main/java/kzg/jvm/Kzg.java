package kzg.jvm;

/**
 * The operations of c-kzg-4844, with the argument layout of the existing Java binding: flat byte
 * arrays, big endian field elements, {@code long[]} cell indices.
 *
 * <p>Every method throws {@link KzgException} for malformed input and is safe to call from any
 * number of threads.
 */
public interface Kzg {
  int BYTES_PER_BLOB = 131072;
  int BYTES_PER_CELL = 2048;
  int BYTES_PER_POINT = 48;
  int BYTES_PER_FIELD_ELEMENT = 32;
  int CELLS_PER_EXT_BLOB = 128;

  byte[] blobToCommitment(byte[] blob);

  /** Returns {proof, y}. */
  byte[][] computeProof(byte[] blob, byte[] z);

  byte[] computeBlobProof(byte[] blob, byte[] commitment);

  boolean verifyProof(byte[] commitment, byte[] z, byte[] y, byte[] proof);

  boolean verifyBlobProof(byte[] blob, byte[] commitment, byte[] proof);

  boolean verifyBlobProofBatch(byte[] blobs, byte[] commitments, byte[] proofs, int count);

  byte[] computeCells(byte[] blob);

  /** Returns {cells, proofs}. */
  byte[][] computeCellsAndProofs(byte[] blob);

  /** Returns {cells, proofs}. */
  byte[][] recoverCellsAndProofs(long[] cellIndices, byte[] cells);

  boolean verifyCellProofBatch(byte[] commitments, long[] cellIndices, byte[] cells, byte[] proofs);
}
