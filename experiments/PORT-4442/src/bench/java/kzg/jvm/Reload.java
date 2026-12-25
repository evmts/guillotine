package kzg.jvm;

import ethereum.ckzg4844.CKZG4844JNI;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import kzg.compat.ManagedNativeKzg;

/**
 * Closes and reopens the library while other threads verify blobs, as an application restart inside
 * one JVM does. Every call must either succeed or throw; the process must survive.
 *
 * <p>{@code Reload <native|managed|bytecode> <trusted_setup.txt> <rounds>}
 */
public final class Reload {
  private static volatile Kzg current;

  public static void main(String[] args) throws Exception {
    current = Engines.open(args[0], args[1], 0);
    Samples s = new Samples(current, 11);
    AtomicBoolean stop = new AtomicBoolean();
    AtomicInteger verified = new AtomicInteger();
    AtomicInteger refused = new AtomicInteger();
    AtomicInteger wrong = new AtomicInteger();
    Thread[] callers = new Thread[2];
    for (int i = 0; i < callers.length; i++) {
      callers[i] =
          new Thread(
              () -> {
                while (!stop.get()) {
                  try {
                    if (current.verifyBlobProof(s.blob, s.commitment, s.blobProof)) verified.incrementAndGet();
                    else wrong.incrementAndGet();
                  } catch (RuntimeException e) {
                    refused.incrementAndGet();
                    Thread.yield();
                  }
                }
              });
      callers[i].start();
    }
    for (int i = 0; i < Integer.parseInt(args[2]); i++) {
      Thread.sleep(50);
      if (args[0].equals("native")) {
        CKZG4844JNI.freeTrustedSetup();
        CKZG4844JNI.loadTrustedSetup(args[1], 0);
      } else if (args[0].equals("managed")) {
        ((ManagedNativeKzg) current).close();
        current = Engines.open("managed", args[1], 0);
      }
    }
    stop.set(true);
    for (Thread t : callers) t.join();
    System.out.printf(
        "%s\tsurvived\tverified %d\trefused with an exception %d\twrong results %d%n",
        args[0], verified.get(), refused.get(), wrong.get());
    if (wrong.get() != 0) System.exit(1);
  }
}
