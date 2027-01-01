package kzg.jvm;

import java.nio.file.Paths;
import java.util.Arrays;
import java.util.Random;

/**
 * The baseline: all consensus vectors through the JNI binding. Then random inputs, valid and
 * invalid, through the JNI binding and through the bytecode engine. Both must return the same bytes
 * or reject.
 *
 * <p>{@code Differential <trusted_setup.txt> <rounds> <c-kzg-4844/tests>}
 */
public final class Differential {
  private interface Operation {
    Object apply(Kzg kzg);
  }

  public static void main(String[] args) throws Exception {
    Kzg nativeKzg = Engines.open("native", args[0], 0);
    Vectors.Report baseline = Vectors.run(nativeKzg, Vectors.load(Paths.get(args[2])));
    baseline.print("JNI binding");
    if (!baseline.failures.isEmpty()) System.exit(1);
    Kzg bytecode = BytecodeKzg.mainnet();
    Random random = new Random(4442);
    int agreed = 0;
    int rejected = 0;
    for (int round = 0; round < Integer.parseInt(args[1]); round++) {
      byte[] blob = Samples.randomBlob(random);
      if (round % 4 == 3) blob[32 * random.nextInt(4096)] = (byte) 0xff; // not a field element
      if (round % 5 == 4) Arrays.fill(blob, 0, 32 * random.nextInt(4096), (byte) 0);
      byte[] z = new byte[32];
      random.nextBytes(z);
      byte[] commitment = randomPoint(random, nativeKzg, round);
      int have = 64 + random.nextInt(65);
      long[] indices = random.longs(0, 128).distinct().limit(have).sorted().toArray();
      Operation[] operations = {
        k -> k.blobToCommitment(blob),
        k -> k.computeProof(blob, z),
        k -> k.computeBlobProof(blob, commitment),
        k -> k.verifyBlobProof(blob, commitment, commitment),
        k -> k.computeCells(blob),
        k -> {
          byte[] cells = k.computeCells(blob);
          byte[] some = new byte[indices.length * Kzg.BYTES_PER_CELL];
          for (int i = 0; i < indices.length; i++) {
            System.arraycopy(cells, (int) indices[i] * 2048, some, i * 2048, 2048);
          }
          return k.recoverCellsAndProofs(indices, some);
        }
      };
      for (int i = 0; i < operations.length; i++) {
        if (i == 5 && round % 8 != 0) continue; // slow
        Object a = result(nativeKzg, operations[i]);
        Object b = result(bytecode, operations[i]);
        if (!Arrays.deepEquals(new Object[] {a}, new Object[] {b})) {
          throw new AssertionError("Round " + round + ", operation " + i + " differs");
        }
        agreed++;
        if (a == KzgException.Reason.BAD_ARGUMENTS) rejected++;
      }
    }
    System.out.println("differential: " + agreed + " results agree, " + rejected + " of them rejections");
    if (rejected == 0 || rejected == agreed) throw new AssertionError("Inputs were not diverse");
  }

  private static byte[] randomPoint(Random random, Kzg kzg, int round) {
    byte[] bytes = new byte[48];
    random.nextBytes(bytes);
    return round % 3 == 2 ? bytes : kzg.blobToCommitment(Samples.randomBlob(random));
  }

  private static Object result(Kzg kzg, Operation operation) {
    try {
      return operation.apply(kzg);
    } catch (KzgException e) {
      return e.reason();
    }
  }
}
