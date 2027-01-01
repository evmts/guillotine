package kzg.jvm;

import java.lang.management.ManagementFactory;
import java.lang.management.ThreadMXBean;
import java.time.Duration;
import java.util.Arrays;
import java.util.concurrent.CancellationException;

/**
 * Interrupts a proof computation 20 ms after it started. Prints how long the caller stays blocked
 * and how much CPU time the process still spends afterwards on the abandoned work.
 *
 * <p>{@code Cancel <native|managed|bytecode> <trusted_setup.txt> <precompute> <rounds>}
 */
public final class Cancel {
  public static void main(String[] args) throws Exception {
    Kzg kzg = Engines.open(args[0], args[1], Integer.parseInt(args[2]));
    Samples s = new Samples(kzg, 9);
    for (int i = 0; i < 8; i++) s.run(kzg, "computeCellsAndProofs");
    int rounds = Integer.parseInt(args[3]);
    double[] blocked = new double[rounds];
    double[] wasted = new double[rounds];
    int cancelled = 0;
    for (int i = 0; i < rounds; i++) {
      long[] returned = new long[1];
      boolean[] threw = new boolean[1];
      Thread t =
          new Thread(
              () -> {
                try {
                  s.run(kzg, "computeCellsAndProofs");
                } catch (CancellationException e) {
                  threw[0] = true;
                }
                returned[0] = System.nanoTime();
              });
      t.start();
      Thread.sleep(20);
      CpuMeter meter = new CpuMeter();
      long sent = System.nanoTime();
      t.interrupt();
      while (t.isAlive()) meter.read();
      blocked[i] = (returned[0] - sent) / 1e6;
      Thread.sleep(1200); // long enough for abandoned native work to finish
      wasted[i] = meter.milliseconds();
      if (threw[0]) cancelled++;
    }
    Arrays.sort(blocked);
    Arrays.sort(wasted);
    System.out.printf(
        "%s\tcaller blocked median/max %.2f/%.2f ms\tCPU after interrupt median %.1f ms\tcancelled %d/%d%n",
        args[0], blocked[rounds / 2], blocked[rounds - 1], wasted[rounds / 2], cancelled, rounds);
    if (kzg instanceof BytecodeKzg) {
      Kzg limited = ((BytecodeKzg) kzg).withTimeLimit(Duration.ofMillis(50));
      long t0 = System.nanoTime();
      try {
        s.run(limited, "computeCellsAndProofs");
        throw new IllegalStateException("The time limit did not fire");
      } catch (CancellationException e) {
        System.out.printf("bytecode\t50 ms time limit fired after %.2f ms%n", (System.nanoTime() - t0) / 1e6);
      }
      s.run(kzg, "computeCellsAndProofs"); // the engine is still sound
    }
  }

  /** CPU time used by the other threads of this process since the meter was started. */
  private static final class CpuMeter {
    private final ThreadMXBean bean = ManagementFactory.getThreadMXBean();
    private final long[] ids = bean.getAllThreadIds();
    private final long[] first = new long[ids.length];
    private final long[] latest = new long[ids.length];

    CpuMeter() {
      read();
      System.arraycopy(latest, 0, first, 0, first.length);
    }

    /** A thread that has ended keeps its last reading. */
    void read() {
      for (int i = 0; i < ids.length; i++) {
        long t = ids[i] == Thread.currentThread().getId() ? 0 : bean.getThreadCpuTime(ids[i]);
        if (t >= 0) latest[i] = t;
      }
    }

    double milliseconds() {
      read();
      long sum = 0;
      for (int i = 0; i < ids.length; i++) sum += latest[i] - first[i];
      return sum / 1e6;
    }
  }
}
