package kzg.jvm;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.List;
import java.util.Locale;
import kzg.compat.AnyKzg;

/**
 * Native-first loading on a CPU without a binary. The fallback must never answer for a trusted setup
 * that it does not hold. {@code Fallback <trusted_setup.txt> <scratch directory>}
 */
public final class Fallback {
  public static void main(String[] args) throws Exception {
    System.setProperty("os.arch", "riscv64"); // the binding looks for lib/riscv64/
    Path mainnet = Paths.get(args[0]);
    Path scratch = Files.createDirectories(Paths.get(args[1]));
    List<String> lines = Files.readAllLines(mainnet);

    Kzg kzg = AnyKzg.open(args[0], 0);
    if (!(kzg instanceof BytecodeKzg)) throw new AssertionError("The library loaded after all");
    Samples s = new Samples(kzg, 3);
    if (!kzg.verifyBlobProof(s.blob, s.commitment, s.blobProof)) throw new AssertionError("Proof rejected");

    // The same points, written differently, are the same setup.
    Path spelled = scratch.resolve("same_setup.txt");
    Files.writeString(spelled, String.join(" \r\n", lines).toUpperCase(Locale.ROOT) + "\n\n");
    AnyKzg.open(spelled.toString(), 0);

    // Another setup, a damaged one and a missing one are refused.
    String swapped = lines.get(2);
    lines.set(2, lines.get(3));
    lines.set(3, swapped);
    Path other = scratch.resolve("other_setup.txt");
    Files.write(other, lines);
    refused(other);
    lines.set(9, "zz" + lines.get(9).substring(2));
    Path damaged = scratch.resolve("damaged_setup.txt");
    Files.write(damaged, lines);
    refused(damaged);
    refused(scratch.resolve("no_such_setup.txt"));
    System.out.println("fallback: used for the same setup, refused for 3 others");
  }

  private static void refused(Path setup) {
    try {
      AnyKzg.open(setup.toString(), 0);
    } catch (IOException e) {
      return;
    }
    throw new AssertionError("Accepted " + setup);
  }
}
