package kzg.jvm;

import java.lang.reflect.Method;
import java.util.Arrays;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * A server on virtual threads. Twice as many handlers as cores wait 1 ms for a request and then
 * compute a proof; one unrelated handler sleeps 2 ms at a time. Prints how late the unrelated
 * handler wakes up. Needs Java 21.
 *
 * <p>{@code Fairness <native|managed|bytecode> <trusted_setup.txt> <precompute> <seconds>}
 */
public final class Fairness {
  public static void main(String[] args) throws Exception {
    Kzg kzg = Engines.open(args[0], args[1], Integer.parseInt(args[2]));
    Samples s = new Samples(kzg, 7);
    for (int i = 0; i < 5; i++) s.run(kzg, "computeCellsAndProofs");
    int cores = Runtime.getRuntime().availableProcessors();
    long[] idle = heartbeats(1);
    AtomicBoolean stop = new AtomicBoolean();
    AtomicInteger proofs = new AtomicInteger();
    Thread[] workers = new Thread[2 * cores];
    for (int i = 0; i < workers.length; i++) {
      workers[i] =
          virtual(
              () -> {
                while (!stop.get()) {
                  pause(1);
                  s.run(kzg, "computeCellsAndProofs");
                  proofs.incrementAndGet();
                }
              });
    }
    long start = System.nanoTime();
    Thread.sleep(500);
    long[] busy = heartbeats(Integer.parseInt(args[3]));
    // Throughput includes the calls that are still running now: with a fixed window, eight slow
    // calls that end together would count either as eight or as none.
    stop.set(true);
    for (Thread t : workers) t.join();
    double seconds = (System.nanoTime() - start) / 1e9;
    System.out.printf(
        "%s\tidle p50/max %.1f/%.1f ms\tloaded p50/p99/max %.1f/%.1f/%.1f ms (n=%d)\t%.2f blobs/s (%d in %.1f s)%n",
        args[0], at(idle, 50), at(idle, 100), at(busy, 50), at(busy, 99), at(busy, 100),
        busy.length, proofs.get() / seconds, proofs.get(), seconds);
  }

  private static double at(long[] sorted, int percentile) {
    return sorted[Math.min(sorted.length - 1, sorted.length * percentile / 100)] / 1e6;
  }

  /**
   * Lateness of each wake-up in ns, sorted. A handler that is still waiting for a carrier when the
   * time is up counts with its waiting time so far.
   */
  private static long[] heartbeats(int seconds) throws Exception {
    long[] late = new long[seconds * 1000 + 1];
    AtomicInteger n = new AtomicInteger();
    AtomicLong due = new AtomicLong(System.nanoTime());
    long end = System.nanoTime() + seconds * 1_000_000_000L;
    Thread t =
        virtual(
            () -> {
              while (System.nanoTime() < end && n.get() < late.length - 1) {
                due.set(System.nanoTime() + 2_000_000);
                pause(2);
                late[n.get()] = Math.max(0, System.nanoTime() - due.get());
                n.incrementAndGet();
              }
            });
    t.join(seconds * 1000L);
    int count = n.get();
    if (t.isAlive() && System.nanoTime() > due.get()) late[count++] = System.nanoTime() - due.get();
    long[] out = Arrays.copyOf(late, count);
    Arrays.sort(out);
    return out;
  }

  private static void pause(int milliseconds) {
    try {
      Thread.sleep(milliseconds);
    } catch (InterruptedException e) {
      throw new IllegalStateException(e);
    }
  }

  /** Thread.startVirtualThread, looked up so that this file still compiles for Java 11. */
  private static Thread virtual(Runnable body) throws Exception {
    Method start = Thread.class.getMethod("startVirtualThread", Runnable.class);
    return (Thread) start.invoke(null, body);
  }
}
