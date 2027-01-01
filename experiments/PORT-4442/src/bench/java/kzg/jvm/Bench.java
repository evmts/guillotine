package kzg.jvm;

import java.util.Arrays;

/**
 * Latency of every operation on one thread, native binding and bytecode engine in turns, so that
 * other load on the machine hits both alike. Prints median, p10 and p90 in ms and the ratio of the
 * medians. {@code Bench <trusted_setup.txt> <precompute of the native binding> <samples>}
 */
public final class Bench {
  public static void main(String[] args) {
    Kzg[] engines = {
      Engines.open("native", args[0], Integer.parseInt(args[1])), BytecodeKzg.mainnet()
    };
    int samples = Integer.parseInt(args[2]);
    Samples s = new Samples(engines[0], 4442);
    System.out.println("operation\tnative p50 (p10-p90)\tbytecode p50 (p10-p90)\tratio\tn");
    for (String op : Samples.OPERATIONS) {
      for (Kzg kzg : engines) {
        long warm = System.nanoTime() + 2_500_000_000L;
        for (int i = 0; i < 4 || System.nanoTime() < warm; i++) s.run(kzg, op);
      }
      double[][] ms = new double[engines.length][samples];
      for (int i = 0; i < samples; i++) {
        for (int e = 0; e < engines.length; e++) {
          long t = System.nanoTime();
          s.run(engines[e], op);
          ms[e][i] = (System.nanoTime() - t) / 1e6;
        }
      }
      StringBuilder line = new StringBuilder(op);
      for (double[] m : ms) {
        Arrays.sort(m);
        line.append(
            String.format("\t%.2f (%.2f-%.2f)", m[samples / 2], m[samples / 10], m[samples * 9 / 10]));
      }
      System.out.printf("%s\t%.1f\t%d%n", line, ms[1][samples / 2] / ms[0][samples / 2], samples);
    }
  }
}
