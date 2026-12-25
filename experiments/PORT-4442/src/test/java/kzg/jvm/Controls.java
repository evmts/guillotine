package kzg.jvm;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Random;
import java.util.concurrent.CancellationException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/** Properties beyond the consensus vectors, including inputs and states that must be refused. */
public final class Controls {
  private static int checks;

  public static void main(String[] args) throws Exception {
    BytecodeKzg kzg = BytecodeKzg.mainnet();
    Samples s = new Samples(kzg, 1);
    tampering(kzg, s);
    sizes(kzg, s);
    corruptImage();
    sandbox();
    noHiddenState();
    largeBatches(kzg, s);
    concurrency(kzg, s);
    cancellation(kzg, s);
    virtualThreads(kzg, s);
    System.out.println("controls: " + checks + " checks passed");
  }

  private static void check(boolean condition, String what) {
    if (!condition) throw new AssertionError(what);
    checks++;
  }

  private static byte[] flip(byte[] value, int bit) {
    byte[] out = value.clone();
    out[bit / 8] ^= (byte) (1 << (bit % 8));
    return out;
  }

  private static boolean refuses(java.util.function.BooleanSupplier verify) {
    try {
      return !verify.getAsBoolean();
    } catch (KzgException e) {
      return e.reason() == KzgException.Reason.BAD_ARGUMENTS;
    }
  }

  private static void tampering(Kzg kzg, Samples s) {
    check(kzg.verifyBlobProof(s.blob, s.commitment, s.blobProof), "the untouched proof verifies");
    Random random = new Random(2);
    for (int i = 0; i < 40; i++) {
      byte[] blob = flip(s.blob, random.nextInt(s.blob.length * 8));
      byte[] commitment = flip(s.commitment, random.nextInt(384));
      byte[] proof = flip(s.blobProof, random.nextInt(384));
      check(refuses(() -> kzg.verifyBlobProof(blob, s.commitment, s.blobProof)), "changed blob");
      check(refuses(() -> kzg.verifyBlobProof(s.blob, commitment, s.blobProof)), "changed commitment");
      check(refuses(() -> kzg.verifyBlobProof(s.blob, s.commitment, proof)), "changed proof");
      byte[] cells = flip(s.cells, random.nextInt(s.cells.length * 8));
      check(
          refuses(() -> kzg.verifyCellProofBatch(s.commitments128, s.allIndices, cells, s.cellProofs)),
          "changed cell");
    }
    byte[] blobs = s.blobs6.clone();
    blobs[5 * Kzg.BYTES_PER_BLOB + 31] ^= 1;
    check(refuses(() -> kzg.verifyBlobProofBatch(blobs, s.commitments6, s.proofs6, 6)), "changed batch");
  }

  private static void sizes(Kzg kzg, Samples s) {
    byte[] shorter = new byte[Kzg.BYTES_PER_BLOB - 1];
    byte[] none = new byte[0];
    check(refuses(() -> kzg.blobToCommitment(shorter) != null), "short blob");
    check(refuses(() -> kzg.verifyBlobProof(s.blob, none, s.blobProof)), "empty commitment");
    check(refuses(() -> kzg.verifyBlobProofBatch(s.blobs6, s.commitments6, s.proofs6, 5)), "count too small");
    check(refuses(() -> kzg.verifyBlobProofBatch(s.blobs6, s.commitments6, s.proofs6, -1)), "negative count");
    check(refuses(() -> kzg.recoverCellsAndProofs(new long[63], new byte[63 * 2048]) != null), "63 cells");
    long[] far = s.halfIndices.clone();
    far[63] = 1L << 40;
    check(refuses(() -> kzg.recoverCellsAndProofs(far, s.halfCells) != null), "cell index above 32 bits");
  }

  private static void corruptImage() throws IOException {
    byte[] packed;
    try (InputStream in = BytecodeKzg.class.getResourceAsStream("kzg.img")) {
      packed = in.readAllBytes();
    }
    Image good = Image.decode(new ByteArrayInputStream(packed));
    byte[] memory = good.memory.clone();
    memory[memory.length / 2] ^= 1;
    byte[] forged = new Image(memory, good.stackPointer, good.mark, good.setup).encode();
    System.arraycopy(packed, 48, forged, 48, 32); // keep the digest of the good image
    byte[] otherSetup = packed.clone();
    otherSetup[16] ^= 1;
    for (byte[] bad : new byte[][] {forged, otherSetup, Arrays.copyOf(packed, packed.length - 100), new byte[64]}) {
      boolean refused = false;
      try {
        Image.decode(new ByteArrayInputStream(bad));
      } catch (IOException e) {
        refused = true;
      }
      check(refused, "corrupt image");
    }
  }

  /** What would be a wild pointer in native code ends as an exception on one machine. */
  private static void sandbox() throws IOException {
    Image image = image();
    for (int wild : new int[] {-16, Integer.MAX_VALUE - 64, 0x7000_0000}) {
      boolean contained = false;
      try {
        KzgCode.blob_commit(16, wild, image.boot(1 << 22));
      } catch (IndexOutOfBoundsException e) {
        contained = true;
      }
      check(contained, "wild read at " + wild);
    }
  }

  private static Image image() throws IOException {
    try (InputStream in = BytecodeKzg.class.getResourceAsStream("kzg.img")) {
      return Image.decode(in);
    }
  }

  /**
   * Machines are reused, so a call must leave nothing behind below its region except dead stack
   * frames and the allocator position.
   */
  private static void noHiddenState() throws IOException {
    Image image = image();
    Cpu cpu = image.boot(BytecodeKzg.WORKSPACE);
    byte[] blob = Samples.randomBlob(new Random(3));
    int in = KzgCode.region_alloc(blob.length, cpu);
    System.arraycopy(blob, 0, cpu.mem, in, blob.length);
    int out = KzgCode.region_alloc(Kzg.CELLS_PER_EXT_BLOB * (2048 + 48), cpu);
    check(KzgCode.blob_commit(out, in, cpu) == 0, "commit");
    check(KzgCode.blob_proof(out + 48, in, out, cpu) == 0, "proof");
    check(KzgCode.verify_blob(in, out, out + 48, cpu) == 101, "verify");
    check(KzgCode.cells(out, out + 128 * 2048, in, cpu) == 0, "cells");
    check(cpu.g0 == image.stackPointer, "stack pointer restored");
    KzgCode.region_reset(image.mark, cpu);
    int stack = image.stackPointer;
    check(
        Arrays.equals(cpu.mem, stack, image.mark, image.memory, stack, image.mark),
        "constants and trusted setup unchanged");
  }

  private static void largeBatches(Kzg kzg, Samples s) {
    int n = 48;
    byte[] blobs = new byte[n * Kzg.BYTES_PER_BLOB];
    byte[] commitments = new byte[n * 48];
    byte[] proofs = new byte[n * 48];
    for (int i = 0; i < n; i++) {
      System.arraycopy(s.blob, 0, blobs, i * Kzg.BYTES_PER_BLOB, Kzg.BYTES_PER_BLOB);
      System.arraycopy(s.commitment, 0, commitments, i * 48, 48);
      System.arraycopy(s.blobProof, 0, proofs, i * 48, 48);
    }
    check(kzg.verifyBlobProofBatch(blobs, commitments, proofs, n), n + " blobs in one batch");
    int m = 32 * 128;
    byte[] cells = new byte[m * Kzg.BYTES_PER_CELL];
    byte[] cellCommitments = new byte[m * 48];
    byte[] cellProofs = new byte[m * 48];
    long[] indices = new long[m];
    for (int i = 0; i < 32; i++) {
      System.arraycopy(s.cells, 0, cells, i * s.cells.length, s.cells.length);
      System.arraycopy(s.cellProofs, 0, cellProofs, i * s.cellProofs.length, s.cellProofs.length);
      System.arraycopy(s.commitments128, 0, cellCommitments, i * 128 * 48, 128 * 48);
      System.arraycopy(s.allIndices, 0, indices, i * 128, 128);
    }
    check(kzg.verifyCellProofBatch(cellCommitments, indices, cells, cellProofs), m + " cells in one batch");
  }

  private static void concurrency(Kzg kzg, Samples s) throws InterruptedException {
    AtomicInteger good = new AtomicInteger();
    Thread[] threads = new Thread[6];
    for (int i = 0; i < threads.length; i++) {
      int offset = i;
      threads[i] =
          new Thread(
              () -> {
                for (int j = 0; j < 14; j++) {
                  String op = Samples.OPERATIONS[(j + offset) % 7];
                  s.run(kzg, op);
                  good.incrementAndGet();
                }
              });
      threads[i].start();
    }
    for (Thread t : threads) t.join();
    check(good.get() == 6 * 14, "concurrent calls");
  }

  private static void cancellation(BytecodeKzg kzg, Samples s) {
    Thread.currentThread().interrupt();
    boolean cancelled = false;
    try {
      kzg.blobToCommitment(s.blob);
    } catch (CancellationException e) {
      cancelled = true;
    }
    check(cancelled, "an interrupted thread does not start a long call");
    check(Thread.interrupted(), "the interrupt flag is kept");
    s.run(kzg, "blobToCommitment");
    checks++;
  }

  /**
   * Twice as many proof computations as carriers must not starve a virtual thread that sleeps. A
   * failure is real, but a pass proves little: with Thread.yield() in {@link Cpu} starvation came
   * and went from run to run, and this check has passed with it. The Fairness benchmark shows more.
   */
  private static void virtualThreads(BytecodeKzg kzg, Samples s) throws Exception {
    Method start;
    try {
      start = Thread.class.getMethod("startVirtualThread", Runnable.class);
    } catch (NoSuchMethodException e) {
      System.out.println("controls: virtual threads skipped, Java " + System.getProperty("java.version"));
      return;
    }
    for (int round = 0; round < 5; round++) {
      long gap = longestGap(kzg, s, start);
      check(gap < 1000, "a virtual thread that sleeps 2 ms at a time had to wait " + gap + " ms");
    }
  }

  private static long longestGap(BytecodeKzg kzg, Samples s, Method start) throws Exception {
    AtomicBoolean stop = new AtomicBoolean();
    AtomicLong last = new AtomicLong();
    AtomicLong longest = new AtomicLong();
    Runnable compute =
        () -> {
          try {
            while (true) {
              sleep(1);
              s.run(kzg, "computeCellsAndProofs");
            }
          } catch (CancellationException e) {
            if (!stop.get()) throw e;
          }
        };
    Runnable sleeper =
        () -> {
          try {
            while (true) {
              sleep(2);
              long now = System.nanoTime();
              longest.accumulateAndGet(now - last.getAndSet(now), Math::max);
            }
          } catch (CancellationException e) {
            if (!stop.get()) throw e;
          }
        };
    List<Thread> threads = new ArrayList<>();
    for (int i = 0; i < 2 * Runtime.getRuntime().availableProcessors(); i++) {
      threads.add((Thread) start.invoke(null, compute));
    }
    sleep(500);
    last.set(System.nanoTime());
    threads.add((Thread) start.invoke(null, sleeper));
    sleep(4000);
    long open = System.nanoTime() - last.get(); // still waiting
    stop.set(true);
    for (Thread t : threads) t.interrupt();
    for (Thread t : threads) t.join();
    return Math.max(open, longest.get()) / 1_000_000;
  }

  private static void sleep(int milliseconds) {
    try {
      Thread.sleep(milliseconds);
    } catch (InterruptedException e) {
      throw new CancellationException("stopped");
    }
  }
}
