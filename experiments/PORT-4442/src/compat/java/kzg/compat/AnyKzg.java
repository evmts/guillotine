package kzg.compat;

import ethereum.ckzg4844.CKZG4844JNI;
import java.io.IOException;
import java.nio.file.Paths;
import kzg.jvm.BytecodeKzg;
import kzg.jvm.Kzg;

/** Native speed where the native library loads, the bytecode engine everywhere else. */
public final class AnyKzg {
  private AnyKzg() {}

  /**
   * Falls back only if the library itself cannot be loaded, and only if the bytecode engine was
   * built with the same trusted setup. A bad setup file is an error with either engine.
   */
  public static Kzg open(String trustedSetupFile, int precompute) throws IOException {
    try {
      CKZG4844JNI.loadNativeLibrary();
    } catch (LinkageError | RuntimeException e) {
      BytecodeKzg fallback = BytecodeKzg.mainnet();
      if (!fallback.hasSetup(Paths.get(trustedSetupFile))) {
        throw new IOException(
            "The native library is unavailable and " + trustedSetupFile
                + " is not the setup built into the bytecode engine", e);
      }
      System.err.println("KZG: native library unavailable, using JVM bytecode. " + e);
      return fallback;
    }
    int threads = Runtime.getRuntime().availableProcessors();
    return new ManagedNativeKzg(trustedSetupFile, precompute, threads);
  }
}
