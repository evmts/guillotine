package kzg.jvm;

import com.dylibso.chicory.compiler.MachineFactoryCompiler;
import com.dylibso.chicory.runtime.ByteArrayMemory;
import com.dylibso.chicory.runtime.Instance;
import com.dylibso.chicory.runtime.Memory;
import com.dylibso.chicory.wasm.Parser;
import java.nio.file.Paths;
import java.util.Arrays;

/**
 * The same {@code kzg.wasm} and the same memory image on Chicory, the established WebAssembly
 * runtime for the JVM. Shows what the purpose-built translator adds.
 *
 * <p>{@code ChicoryBench <kzg.wasm> <samples>}
 */
public final class ChicoryBench {
  public static void main(String[] args) throws Exception {
    Image image;
    try (var in = BytecodeKzg.class.getResourceAsStream("kzg.img")) {
      image = Image.decode(in);
    }
    Instance instance =
        Instance.builder(Parser.parse(Paths.get(args[0]).toFile()))
            .withMemoryFactory(ByteArrayMemory::new)
            .withMachineFactory(MachineFactoryCompiler::compile)
            .build();
    Memory memory = instance.memory();
    memory.grow((image.memory.length + (20 << 20)) / 65536 - memory.pages());
    memory.write(0, image.memory);
    Samples s = new Samples(BytecodeKzg.mainnet(), 4442);
    int samples = Integer.parseInt(args[1]);
    for (String op : new String[] {"verifyProof", "verifyBlobProof", "blobToCommitment"}) {
      long warm = System.nanoTime() + 6_000_000_000L;
      while (System.nanoTime() < warm) run(instance, memory, s, op, image.mark);
      double[] ms = new double[samples];
      for (int i = 0; i < samples; i++) {
        long t = System.nanoTime();
        run(instance, memory, s, op, image.mark);
        ms[i] = (System.nanoTime() - t) / 1e6;
      }
      Arrays.sort(ms);
      System.out.printf(
          "chicory\t%s\t%.3f\t%.3f\t%.3f\tn=%d%n",
          op, ms[samples / 2], ms[samples / 10], ms[samples * 9 / 10], samples);
    }
  }

  private static void run(Instance instance, Memory memory, Samples s, String op, int mark) {
    boolean good;
    switch (op) {
      case "verifyProof":
        good =
            101
                == call(
                    instance, "verify_point", put(instance, memory, s.commitment),
                    put(instance, memory, s.z), put(instance, memory, s.y),
                    put(instance, memory, s.proof));
        break;
      case "verifyBlobProof":
        good =
            101
                == call(
                    instance, "verify_blob", put(instance, memory, s.blob),
                    put(instance, memory, s.commitment), put(instance, memory, s.blobProof));
        break;
      default:
        long out = call(instance, "region_alloc", 48);
        long code = call(instance, "blob_commit", out, put(instance, memory, s.blob));
        good = code == 0 && Arrays.equals(s.commitment, memory.readBytes((int) out, 48));
    }
    if (!good) throw new IllegalStateException(op + " returned a wrong result");
    instance.export("region_reset").apply(mark);
  }

  private static long put(Instance instance, Memory memory, byte[] value) {
    long at = call(instance, "region_alloc", value.length);
    memory.write((int) at, value);
    return at;
  }

  private static long call(Instance instance, String name, long... args) {
    return instance.export(name).apply(args)[0];
  }
}
