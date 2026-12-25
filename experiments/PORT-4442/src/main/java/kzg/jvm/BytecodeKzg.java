package kzg.jvm;

import java.io.BufferedInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.invoke.MethodHandle;
import java.lang.invoke.MethodHandles;
import java.lang.invoke.MethodType;
import java.nio.file.Path;
import java.time.Duration;
import java.util.Arrays;
import java.util.concurrent.ArrayBlockingQueue;

/**
 * c-kzg-4844 and blst as ordinary JVM bytecode: no native library, no temporary files, no JNI and
 * no foreign function access.
 *
 * <p>Each call runs on its own {@link Cpu}. A call honors {@link Thread#interrupt()} and an optional
 * time limit, and gives up its carrier regularly when it runs on a virtual thread.
 */
public final class BytecodeKzg implements Kzg {
  /** Working memory of a call, on top of eight times its input. Checked by {@code Conformance}. */
  static final int WORKSPACE = 12 << 20;

  private static final long VIRTUAL_SLICE = Duration.ofMillis(1).toNanos();
  private static final int BAD_VERDICT = 100;
  private static final int GOOD_VERDICT = 101;
  private static final MethodHandle IS_VIRTUAL = findIsVirtual();

  private static final class Holder {
    static final BytecodeKzg MAINNET = open();

    private static BytecodeKzg open() {
      try (InputStream in = BytecodeKzg.class.getResourceAsStream("kzg.img")) {
        if (in == null) throw new IllegalStateException("kzg.img is missing from the class path");
        return new BytecodeKzg(Image.decode(new BufferedInputStream(in, 1 << 16)));
      } catch (IOException e) {
        throw new IllegalStateException("Cannot read the KZG image", e);
      }
    }
  }

  private interface Task<T> {
    T run(Cpu cpu);
  }

  private final Image image;
  private final ArrayBlockingQueue<Cpu> idle;
  private final long limitNanos;

  BytecodeKzg(Image image) {
    this(image, new ArrayBlockingQueue<>(Runtime.getRuntime().availableProcessors()), Long.MAX_VALUE);
  }

  private BytecodeKzg(Image image, ArrayBlockingQueue<Cpu> idle, long limitNanos) {
    this.image = image;
    this.idle = idle;
    this.limitNanos = limitNanos;
  }

  /** The engine with the mainnet trusted setup that was built into the jar. */
  public static BytecodeKzg mainnet() {
    return Holder.MAINNET;
  }

  /** Whether this engine was built with exactly the points in the given trusted setup file. */
  public boolean hasSetup(Path trustedSetup) throws IOException {
    return Arrays.equals(image.setup, TrustedSetup.read(trustedSetup).digest());
  }

  /**
   * The same engine, but every call that is still running after {@code limit} fails with {@link
   * java.util.concurrent.CancellationException}.
   */
  public BytecodeKzg withTimeLimit(Duration limit) {
    if (limit.isNegative()) throw new IllegalArgumentException("Negative time limit");
    return new BytecodeKzg(image, idle, limit.toNanos());
  }

  @Override
  public byte[] blobToCommitment(byte[] blob) {
    size("blob", blob, BYTES_PER_BLOB);
    return call(
        blob.length,
        cpu -> {
          int in = put(cpu, blob);
          int out = room(cpu, BYTES_PER_POINT);
          check(KzgCode.blob_commit(out, in, cpu));
          return take(cpu, out, BYTES_PER_POINT);
        });
  }

  @Override
  public byte[][] computeProof(byte[] blob, byte[] z) {
    size("blob", blob, BYTES_PER_BLOB);
    size("z", z, BYTES_PER_FIELD_ELEMENT);
    return call(
        blob.length,
        cpu -> {
          int in = put(cpu, blob);
          int at = put(cpu, z);
          int proof = room(cpu, BYTES_PER_POINT);
          int y = room(cpu, BYTES_PER_FIELD_ELEMENT);
          check(KzgCode.proof_at(proof, y, in, at, cpu));
          return new byte[][] {
            take(cpu, proof, BYTES_PER_POINT), take(cpu, y, BYTES_PER_FIELD_ELEMENT)
          };
        });
  }

  @Override
  public byte[] computeBlobProof(byte[] blob, byte[] commitment) {
    size("blob", blob, BYTES_PER_BLOB);
    size("commitment", commitment, BYTES_PER_POINT);
    return call(
        blob.length,
        cpu -> {
          int in = put(cpu, blob);
          int c = put(cpu, commitment);
          int proof = room(cpu, BYTES_PER_POINT);
          check(KzgCode.blob_proof(proof, in, c, cpu));
          return take(cpu, proof, BYTES_PER_POINT);
        });
  }

  @Override
  public boolean verifyProof(byte[] commitment, byte[] z, byte[] y, byte[] proof) {
    size("commitment", commitment, BYTES_PER_POINT);
    size("z", z, BYTES_PER_FIELD_ELEMENT);
    size("y", y, BYTES_PER_FIELD_ELEMENT);
    size("proof", proof, BYTES_PER_POINT);
    return call(
        0,
        cpu ->
            verdict(
                KzgCode.verify_point(
                    put(cpu, commitment), put(cpu, z), put(cpu, y), put(cpu, proof), cpu)));
  }

  @Override
  public boolean verifyBlobProof(byte[] blob, byte[] commitment, byte[] proof) {
    size("blob", blob, BYTES_PER_BLOB);
    size("commitment", commitment, BYTES_PER_POINT);
    size("proof", proof, BYTES_PER_POINT);
    return call(
        blob.length,
        cpu ->
            verdict(
                KzgCode.verify_blob(put(cpu, blob), put(cpu, commitment), put(cpu, proof), cpu)));
  }

  @Override
  public boolean verifyBlobProofBatch(byte[] blobs, byte[] commitments, byte[] proofs, int count) {
    size("blobs", blobs, (long) count * BYTES_PER_BLOB);
    size("commitments", commitments, (long) count * BYTES_PER_POINT);
    size("proofs", proofs, (long) count * BYTES_PER_POINT);
    return call(
        blobs.length,
        cpu ->
            verdict(
                KzgCode.verify_blobs(
                    put(cpu, blobs), put(cpu, commitments), put(cpu, proofs), count, cpu)));
  }

  @Override
  public byte[] computeCells(byte[] blob) {
    size("blob", blob, BYTES_PER_BLOB);
    return call(
        blob.length,
        cpu -> {
          int in = put(cpu, blob);
          int cells = room(cpu, CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
          check(KzgCode.cells(cells, 0, in, cpu));
          return take(cpu, cells, CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
        });
  }

  @Override
  public byte[][] computeCellsAndProofs(byte[] blob) {
    size("blob", blob, BYTES_PER_BLOB);
    return call(
        blob.length,
        cpu -> {
          int in = put(cpu, blob);
          int cells = room(cpu, CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
          int proofs = room(cpu, CELLS_PER_EXT_BLOB * BYTES_PER_POINT);
          check(KzgCode.cells(cells, proofs, in, cpu));
          return extended(cpu, cells, proofs);
        });
  }

  @Override
  public byte[][] recoverCellsAndProofs(long[] cellIndices, byte[] cells) {
    size("cells", cells, (long) cellIndices.length * BYTES_PER_CELL);
    return call(
        cells.length,
        cpu -> {
          int indices = put(cpu, cellIndices);
          int in = put(cpu, cells);
          int all = room(cpu, CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
          int proofs = room(cpu, CELLS_PER_EXT_BLOB * BYTES_PER_POINT);
          check(KzgCode.recover(all, proofs, indices, in, cellIndices.length, cpu));
          return extended(cpu, all, proofs);
        });
  }

  @Override
  public boolean verifyCellProofBatch(
      byte[] commitments, long[] cellIndices, byte[] cells, byte[] proofs) {
    int count = cellIndices.length;
    size("commitments", commitments, (long) count * BYTES_PER_POINT);
    size("cells", cells, (long) count * BYTES_PER_CELL);
    size("proofs", proofs, (long) count * BYTES_PER_POINT);
    return call(
        cells.length,
        cpu ->
            verdict(
                KzgCode.verify_cells(
                    put(cpu, commitments),
                    put(cpu, cellIndices),
                    put(cpu, cells),
                    put(cpu, proofs),
                    count,
                    cpu)));
  }

  // ---- Machinery ------------------------------------------------------------------------------

  private <T> T call(int inputSize, Task<T> task) {
    long workspace = WORKSPACE + 8L * inputSize;
    if (workspace > Integer.MAX_VALUE - 8 - image.memory.length) {
      throw new KzgException(KzgException.Reason.OUT_OF_MEMORY, "Batch too large; split it");
    }
    boolean standard = inputSize <= BYTES_PER_BLOB * 2;
    if (standard) workspace = WORKSPACE + 16L * BYTES_PER_BLOB;
    Cpu cpu = standard ? idle.poll() : null;
    if (cpu == null) cpu = image.boot((int) workspace);
    long deadline = limitNanos == Long.MAX_VALUE ? Long.MAX_VALUE : System.nanoTime() + limitNanos;
    cpu.begin(deadline, onVirtualThread() ? VIRTUAL_SLICE : Long.MAX_VALUE);
    // A machine that trapped or was cancelled is dropped, never reused.
    boolean reusable = false;
    try {
      T result = task.run(cpu);
      reusable = standard;
      return result;
    } catch (KzgException e) {
      reusable = standard;
      throw e;
    } catch (IndexOutOfBoundsException e) {
      throw new IllegalStateException("The KZG module accessed memory outside its sandbox", e);
    } finally {
      if (reusable) {
        KzgCode.region_reset(image.mark, cpu);
        cpu.g0 = image.stackPointer;
        idle.offer(cpu);
      }
    }
  }

  private static MethodHandle findIsVirtual() {
    try {
      return MethodHandles.publicLookup()
          .findVirtual(Thread.class, "isVirtual", MethodType.methodType(boolean.class));
    } catch (NoSuchMethodException | IllegalAccessException e) {
      return null; // Before Java 21
    }
  }

  private static boolean onVirtualThread() {
    if (IS_VIRTUAL == null) return false;
    try {
      return (boolean) IS_VIRTUAL.invokeExact(Thread.currentThread());
    } catch (Throwable e) {
      throw new IllegalStateException(e);
    }
  }

  private static void size(String what, byte[] value, long expected) {
    if (value.length != expected) {
      throw new KzgException(
          KzgException.Reason.BAD_ARGUMENTS,
          "Invalid " + what + " size. Expected " + expected + " bytes but got " + value.length + ".");
    }
  }

  private static int room(Cpu cpu, int size) {
    int at = KzgCode.region_alloc(size, cpu);
    if (at == 0) throw KzgException.ofCode(3);
    return at;
  }

  private static int put(Cpu cpu, byte[] value) {
    int at = room(cpu, value.length);
    System.arraycopy(value, 0, cpu.mem, at, value.length);
    return at;
  }

  private static int put(Cpu cpu, long[] value) {
    int at = room(cpu, Math.multiplyExact(value.length, 8));
    for (int i = 0; i < value.length; i++) Cpu.st64(at, value[i], 8 * i, cpu.mem);
    return at;
  }

  private static byte[] take(Cpu cpu, int at, int size) {
    return Arrays.copyOfRange(cpu.mem, at, at + size);
  }

  private static byte[][] extended(Cpu cpu, int cells, int proofs) {
    return new byte[][] {
      take(cpu, cells, CELLS_PER_EXT_BLOB * BYTES_PER_CELL),
      take(cpu, proofs, CELLS_PER_EXT_BLOB * BYTES_PER_POINT)
    };
  }

  private static void check(int code) {
    if (code != 0) throw KzgException.ofCode(code);
  }

  private static boolean verdict(int code) {
    if (code == GOOD_VERDICT) return true;
    if (code == BAD_VERDICT) return false;
    throw KzgException.ofCode(code);
  }
}
