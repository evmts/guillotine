package kzg.jvm;

import ethereum.ckzg4844.CKZG4844JNI;
import java.util.List;
import java.util.stream.Collectors;
import java.nio.file.Paths;
import kzg.compat.AnyKzg;
import kzg.compat.NativeKzg;

/**
 * What a short-lived process does: open the library and verify one blob from the consensus vectors.
 *
 * <p>{@code FirstCall <native|bytecode|any> <trusted_setup.txt> <c-kzg-4844/tests>}
 */
public final class FirstCall {
  private static final String VECTOR = "verify_blob_kzg_proof/kzg-mainnet/verify_blob_kzg_proof_case_correct_proof_3";

  public static void main(String[] args) throws Exception {
    List<Fixture> vectors =
        Vectors.load(Paths.get(args[2], "verify_blob_kzg_proof")).stream()
            .filter(f -> f.path.toString().contains(VECTOR) && Boolean.TRUE.equals(f.output))
            .limit(1)
            .collect(Collectors.toList());
    if (vectors.size() != 1) throw new IllegalStateException("Vector not found");
    long start = System.nanoTime();
    Kzg kzg;
    switch (args[0]) {
      case "native":
        CKZG4844JNI.loadNativeLibrary();
        CKZG4844JNI.loadTrustedSetup(args[1], 0);
        kzg = new NativeKzg();
        break;
      case "bytecode":
        kzg = BytecodeKzg.mainnet();
        break;
      default:
        kzg = AnyKzg.open(args[1], 0);
    }
    long opened = System.nanoTime();
    Vectors.Report report = Vectors.run(kzg, vectors);
    long done = System.nanoTime();
    System.out.printf(
        "%s open_ms=%.1f first_verify_ms=%.1f verified=%b%n",
        kzg.getClass().getSimpleName(), (opened - start) / 1e6, (done - opened) / 1e6, report.failures.isEmpty());
    if (!report.failures.isEmpty()) System.exit(1);
  }
}
