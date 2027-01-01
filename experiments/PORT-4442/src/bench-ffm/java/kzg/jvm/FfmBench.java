package kzg.jvm;

import static java.lang.foreign.ValueLayout.ADDRESS;
import static java.lang.foreign.ValueLayout.JAVA_BYTE;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

import ethereum.ckzg4844.CKZG4844JNI;
import java.lang.foreign.Arena;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.SymbolLookup;
import java.lang.invoke.MethodHandle;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Arrays;

/**
 * How much could the Foreign Function and Memory API save? Calls the same native library with
 * inputs and outputs that already live outside the heap, so nothing is copied, and compares that
 * with JNI. Needs Java 21 with {@code --enable-preview}, or a rebuild on Java 22 or later.
 *
 * <p>{@code FfmBench <libckzg4844jni.so> <trusted_setup.txt> <samples>}
 */
public final class FfmBench {
  public static void main(String[] args) throws Throwable {
    CKZG4844JNI.loadNativeLibrary();
    CKZG4844JNI.loadTrustedSetup(args[1], 0);
    Samples s = new Samples(Engines.open("bytecode", args[1], 0), 4442);
    try (Arena arena = Arena.ofConfined()) {
      SymbolLookup lib = SymbolLookup.libraryLookup(Paths.get(args[0]), arena);
      Linker linker = Linker.nativeLinker();
      MethodHandle load =
          linker.downcallHandle(
              lib.find("load_trusted_setup").orElseThrow(),
              FunctionDescriptor.of(
                  JAVA_INT, ADDRESS, ADDRESS, JAVA_LONG, ADDRESS, JAVA_LONG, ADDRESS, JAVA_LONG, JAVA_LONG));
      MethodHandle cells =
          linker.downcallHandle(
              lib.find("compute_cells_and_kzg_proofs").orElseThrow(),
              FunctionDescriptor.of(JAVA_INT, ADDRESS, ADDRESS, ADDRESS, ADDRESS));
      MethodHandle verify =
          linker.downcallHandle(
              lib.find("verify_blob_kzg_proof").orElseThrow(),
              FunctionDescriptor.of(JAVA_INT, ADDRESS, ADDRESS, ADDRESS, ADDRESS, ADDRESS));
      String[] words = Files.readString(Paths.get(args[1])).trim().split("\\s+");
      MemorySegment lagrange = points(arena, words, 2, 4096, 48);
      MemorySegment g2 = points(arena, words, 4098, 65, 96);
      MemorySegment monomial = points(arena, words, 4163, 4096, 48);
      MemorySegment settings = arena.allocate(256, 16);
      int code =
          (int) load.invokeExact(
              settings, monomial, monomial.byteSize(), lagrange, lagrange.byteSize(), g2, g2.byteSize(), 0L);
      if (code != 0) throw new IllegalStateException("load_trusted_setup returned " + code);
      MemorySegment blob = copy(arena, s.blob);
      MemorySegment commitment = copy(arena, s.commitment);
      MemorySegment proof = copy(arena, s.blobProof);
      MemorySegment out = arena.allocate(s.cells.length, 16);
      MemorySegment ok = arena.allocate(1);
      int samples = Integer.parseInt(args[2]);
      double[][] ms = new double[4][samples];
      // Interleaved, so that both see the same machine load.
      for (int i = -200; i < samples; i++) {
        long t0 = System.nanoTime();
        byte[] viaJni = CKZG4844JNI.computeCells(s.blob);
        long t1 = System.nanoTime();
        int c1 = (int) cells.invokeExact(out, MemorySegment.NULL, blob, settings);
        long t2 = System.nanoTime();
        boolean good = CKZG4844JNI.verifyBlobKzgProof(s.blob, s.commitment, s.blobProof);
        long t3 = System.nanoTime();
        int c2 = (int) verify.invokeExact(ok, blob, commitment, proof, settings);
        long t4 = System.nanoTime();
        if (c1 != 0 || c2 != 0 || !good || ok.get(JAVA_BYTE, 0) != 1 || viaJni[1] != s.cells[1]) {
          throw new IllegalStateException("Wrong result");
        }
        if (i >= 0) {
          ms[0][i] = (t1 - t0) / 1e6;
          ms[1][i] = (t2 - t1) / 1e6;
          ms[2][i] = (t3 - t2) / 1e6;
          ms[3][i] = (t4 - t3) / 1e6;
        }
      }
      if (!Arrays.equals(out.toArray(JAVA_BYTE), s.cells)) throw new IllegalStateException("Wrong cells");
      String[] names = {
        "computeCells jni", "computeCells ffm off-heap", "verifyBlobProof jni", "verifyBlobProof ffm off-heap"
      };
      for (int k = 0; k < 4; k++) {
        Arrays.sort(ms[k]);
        System.out.printf(
            "%s\t%.4f\t%.4f\t%.4f\tn=%d%n",
            names[k], ms[k][samples / 2], ms[k][samples / 10], ms[k][samples * 9 / 10], samples);
      }
    }
  }

  private static MemorySegment copy(Arena arena, byte[] value) {
    MemorySegment m = arena.allocate(value.length, 16);
    MemorySegment.copy(value, 0, m, JAVA_BYTE, 0, value.length);
    return m;
  }

  private static MemorySegment points(Arena arena, String[] words, int first, int count, int size) {
    byte[] all = new byte[count * size];
    for (int i = 0; i < count; i++) {
      byte[] p = Fixture.hex("0x" + words[first + i]);
      System.arraycopy(p, 0, all, i * size, size);
    }
    return copy(arena, all);
  }
}
