package kzg.compat;

import ethereum.ckzg4844.CKZG4844JNI;
import ethereum.ckzg4844.CKZGException;
import ethereum.ckzg4844.CellsAndProofs;
import ethereum.ckzg4844.ProofAndY;
import java.util.function.Supplier;
import kzg.jvm.Kzg;
import kzg.jvm.KzgException;

/** Today's JNI binding, unchanged, behind the common interface. The baseline of the comparison. */
public class NativeKzg implements Kzg {
  /** Every native call goes through here, so that a subclass can decide where it runs. */
  protected <T> T call(Supplier<T> nativeCall) {
    try {
      return nativeCall.get();
    } catch (CKZGException e) {
      KzgException.Reason reason =
          e.getError() == CKZGException.CKZGError.C_KZG_BADARGS
              ? KzgException.Reason.BAD_ARGUMENTS
              : KzgException.Reason.INTERNAL;
      throw new KzgException(reason, e.getMessage());
    }
  }

  @Override
  public byte[] blobToCommitment(byte[] blob) {
    return call(() -> CKZG4844JNI.blobToKzgCommitment(blob));
  }

  @Override
  public byte[][] computeProof(byte[] blob, byte[] z) {
    ProofAndY p = call(() -> CKZG4844JNI.computeKzgProof(blob, z));
    return new byte[][] {p.getProof(), p.getY()};
  }

  @Override
  public byte[] computeBlobProof(byte[] blob, byte[] commitment) {
    return call(() -> CKZG4844JNI.computeBlobKzgProof(blob, commitment));
  }

  @Override
  public boolean verifyProof(byte[] commitment, byte[] z, byte[] y, byte[] proof) {
    return call(() -> CKZG4844JNI.verifyKzgProof(commitment, z, y, proof));
  }

  @Override
  public boolean verifyBlobProof(byte[] blob, byte[] commitment, byte[] proof) {
    return call(() -> CKZG4844JNI.verifyBlobKzgProof(blob, commitment, proof));
  }

  @Override
  public boolean verifyBlobProofBatch(byte[] blobs, byte[] commitments, byte[] proofs, int count) {
    return call(() -> CKZG4844JNI.verifyBlobKzgProofBatch(blobs, commitments, proofs, count));
  }

  @Override
  public byte[] computeCells(byte[] blob) {
    return call(() -> CKZG4844JNI.computeCells(blob));
  }

  @Override
  public byte[][] computeCellsAndProofs(byte[] blob) {
    return split(call(() -> CKZG4844JNI.computeCellsAndKzgProofs(blob)));
  }

  @Override
  public byte[][] recoverCellsAndProofs(long[] cellIndices, byte[] cells) {
    return split(call(() -> CKZG4844JNI.recoverCellsAndKzgProofs(cellIndices, cells)));
  }

  @Override
  public boolean verifyCellProofBatch(
      byte[] commitments, long[] cellIndices, byte[] cells, byte[] proofs) {
    return call(() -> CKZG4844JNI.verifyCellKzgProofBatch(commitments, cellIndices, cells, proofs));
  }

  private static byte[][] split(CellsAndProofs c) {
    return new byte[][] {c.getCells(), c.getProofs()};
  }
}
