package kzg.jvm;

import java.nio.file.Paths;
import java.util.List;

/** {@code Conformance <c-kzg-4844/tests>}: all consensus vectors, on the bytecode engine. */
public final class Conformance {
  public static void main(String[] args) throws Exception {
    List<Fixture> fixtures = Vectors.load(Paths.get(args[0]));
    long start = System.nanoTime();
    Vectors.Report report = Vectors.run(BytecodeKzg.mainnet(), fixtures);
    report.print(
        "bytecode engine on Java " + System.getProperty("java.version") + ", "
            + (System.nanoTime() - start) / 1_000_000 + " ms");
    if (!report.failures.isEmpty()) System.exit(1);
  }
}
