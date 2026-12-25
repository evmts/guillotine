package kzg.build;

import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Map;

/**
 * Build step 1: {@code module.wasm} to {@code kzg/jvm/KzgCode.class} and its initial memory.
 *
 * <p>Usage: {@code Translate <module.wasm> <class directory> <memory file> [sabotaged opcode]}. The
 * last argument plants a translator bug on purpose, for the negative control.
 */
public final class Translate {
  public static void main(String[] args) throws Exception {
    byte[] module = Files.readAllBytes(Paths.get(args[0]));
    int sabotage = args.length > 3 ? Integer.decode(args[3]) : -1;
    WasmToClass.Result r = WasmToClass.translate(module, "kzg/jvm/KzgCode", true, sabotage);
    Path target = Paths.get(args[1]).resolve("kzg/jvm/KzgCode.class");
    Files.createDirectories(target.getParent());
    Files.write(target, r.classFile);
    Files.write(Paths.get(args[2]), r.memory);
    int largest = 0;
    for (Map.Entry<String, Integer> m : r.methodSizes.entrySet()) {
      largest = Math.max(largest, m.getValue());
      if (m.getValue() >= WasmToClass.HUGE_METHOD) {
        // Such a method would stay in the interpreter for ever and be about 50 times slower.
        throw new IllegalStateException(m.getKey() + " is too large to be compiled: " + m.getValue());
      }
    }
    if (r.stackPointer != 1 << 20) throw new IllegalStateException("Unexpected stack size");
    System.out.println(
        "translated " + r.methodSizes.size() + " functions, class file " + r.classFile.length
            + " bytes, largest method " + largest + " bytes");
  }
}
