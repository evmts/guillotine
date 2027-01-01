package kzg.jvm;

import ethereum.ckzg4844.CKZG4844JNI;
import kzg.compat.ManagedNativeKzg;
import kzg.compat.NativeKzg;

final class Engines {
  private Engines() {}

  static Kzg open(String name, String trustedSetup, int precompute) {
    switch (name) {
      case "native":
        CKZG4844JNI.loadNativeLibrary();
        CKZG4844JNI.loadTrustedSetup(trustedSetup, precompute);
        return new NativeKzg();
      case "managed":
        return new ManagedNativeKzg(trustedSetup, precompute, Runtime.getRuntime().availableProcessors());
      case "bytecode":
        return BytecodeKzg.mainnet();
      default:
        throw new IllegalArgumentException(name);
    }
  }
}
