package kzg.jvm;

import java.util.Random;

/** {@code java -cp kzg-jvm.jar kzg.jvm.Demo}: the whole blob life cycle on whatever JVM this is. */
public final class Demo {
  public static void main(String[] args) {
    long start = System.nanoTime();
    Kzg kzg = BytecodeKzg.mainnet();
    byte[] blob = new byte[Kzg.BYTES_PER_BLOB];
    new Random(4844).nextBytes(blob);
    for (int i = 0; i < blob.length; i += 32) blob[i] = 0; // every element below the modulus
    byte[] commitment = kzg.blobToCommitment(blob);
    byte[] proof = kzg.computeBlobProof(blob, commitment);
    boolean good = kzg.verifyBlobProof(blob, commitment, proof);
    blob[1000] ^= 1;
    boolean tampered = kzg.verifyBlobProof(blob, commitment, proof);
    StringBuilder hex = new StringBuilder("0x");
    for (byte b : commitment) hex.append(String.format("%02x", b));
    System.out.println(
        System.getProperty("os.name") + " " + System.getProperty("os.arch") + ", Java "
            + System.getProperty("java.version"));
    System.out.println("commitment        " + hex);
    System.out.println("proof verifies    " + good);
    System.out.println("tampered verifies " + tampered);
    System.out.println("took " + (System.nanoTime() - start) / 1_000_000 + " ms, no native library");
    if (!good || tampered) System.exit(1);
  }
}
