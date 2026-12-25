package kzg.jvm;

import java.lang.invoke.MethodHandles;
import java.lang.reflect.Method;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.HashMap;
import java.util.Map;
import kzg.build.WasmToClass;

/**
 * Checks the translator operator by operator on boundary values, then plants eight signedness bugs
 * and requires that each is noticed. {@code Opcodes <opcodes.wasm>}
 */
public final class Opcodes {
  private static final long[] VALUES = {
    0, 1, 2, 5, 31, 32, 33, 63, 64, 127, 128, 255, 256, 32767, 32768, 65535, 0x7fffffffL,
    0x80000000L, 0x80000001L, 0xffffffffL, 0x100000000L, 0x123456789abcdefL, Long.MAX_VALUE,
    Long.MIN_VALUE, Long.MIN_VALUE + 1, -2, -1
  };

  private final Map<String, Method> methods = new HashMap<>();
  private final Cpu cpu;
  private int checked;

  private Opcodes(byte[] wasm, int sabotage, String name) throws Exception {
    WasmToClass.Result r = WasmToClass.translate(wasm, "kzg/jvm/" + name, true, sabotage);
    Class<?> c = MethodHandles.lookup().defineClass(r.classFile);
    for (Method m : c.getDeclaredMethods()) methods.put(m.getName(), m);
    cpu = new Cpu(r.memory, r.stackPointer);
  }

  public static void main(String[] args) throws Exception {
    byte[] wasm = Files.readAllBytes(Paths.get(args[0]));
    Opcodes sound = new Opcodes(wasm, -1, "Probe");
    sound.all();
    int noticed = 0;
    int[] planted = {0x35, 0x2d, 0x49, 0x54, 0x76, 0x88, 0xad, 0x77};
    for (int opcode : planted) {
      try {
        new Opcodes(wasm, opcode, "Probe" + opcode).all();
        throw new IllegalStateException("Planted bug in opcode 0x" + Integer.toHexString(opcode) + " not noticed");
      } catch (AssertionError e) {
        noticed++;
      }
    }
    System.out.println(
        "opcodes: " + sound.checked + " results correct, " + noticed + " of " + planted.length
            + " planted bugs noticed");
  }

  private Object call(String name, Object... args) throws Exception {
    Object[] all = java.util.Arrays.copyOf(args, args.length + 1);
    all[args.length] = cpu;
    return methods.get(name).invoke(null, all);
  }

  private void expect(long expected, String name, Object... args) throws Exception {
    long actual = ((Number) call(name, args)).longValue();
    if (actual != expected) {
      throw new AssertionError(name + java.util.Arrays.toString(args) + " = " + actual + ", not " + expected);
    }
    checked++;
  }

  private void compare(String name, boolean expected, Object a, Object b) throws Exception {
    expect(expected ? 1 : 0, "value_" + name, a, b);
    expect(expected ? 1 : 0, "branch_" + name, a, b);
  }

  private void all() throws Exception {
    for (long a : VALUES) {
      for (long b : VALUES) {
        compares("64", Long.compare(a, b), Long.compareUnsigned(a, b), a, b);
        compares("32", Integer.compare((int) a, (int) b), Integer.compareUnsigned((int) a, (int) b), (int) a, (int) b);
        wide(a, b);
        narrow((int) a, (int) b);
      }
      expect((int) a & 0xffffffffL, "extend_u", (int) a);
      expect((int) a, "extend_s", (int) a);
      expect((a >>> 33) ^ (a << 7) ^ (a >> 9), "shift_constant", a);
      expect((int) a == 0 ? 1 : 0, "eqz32", (int) a);
      expect(a == 0 ? 1 : 0, "eqz64", a);
      expect(a == 0 ? 1 : 0, "branch_eqz64", a);
      expect(Integer.bitCount((int) a), "popcnt32", (int) a);
      expect(Long.bitCount(a), "popcnt64", a);
      expect((byte) a, "narrow8", (int) a);
      memory(a);
    }
    for (int n = 0; n < 60; n++) expect(control(n), "control", n);
  }

  private void compares(String bits, int signed, int unsigned, Object a, Object b) throws Exception {
    compare("eq" + bits, signed == 0, a, b);
    compare("ne" + bits, signed != 0, a, b);
    compare("lts" + bits, signed < 0, a, b);
    compare("gts" + bits, signed > 0, a, b);
    compare("les" + bits, signed <= 0, a, b);
    compare("ges" + bits, signed >= 0, a, b);
    compare("ltu" + bits, unsigned < 0, a, b);
    compare("gtu" + bits, unsigned > 0, a, b);
    compare("leu" + bits, unsigned <= 0, a, b);
    compare("geu" + bits, unsigned >= 0, a, b);
  }

  private void wide(long a, long b) throws Exception {
    expect(a + b, "add64", a, b);
    expect(a - b, "sub64", a, b);
    expect(a * b, "mul64", a, b);
    expect(a & b, "and64", a, b);
    expect(a | b, "or64", a, b);
    expect(a ^ b, "xor64", a, b);
    expect(a << b, "shl64", a, b);
    expect(a >>> b, "shru64", a, b);
    expect(a >> b, "shrs64", a, b);
    expect(Long.rotateLeft(a, (int) b), "rotl64", a, b);
    expect(Long.rotateRight(a, (int) b), "rotr64", a, b);
    expect((a & 1) != 0 ? a : b, "select64", a, b);
    if (b == 0) return;
    expect(Long.divideUnsigned(a, b), "divu64", a, b);
    expect(Long.remainderUnsigned(a, b), "remu64", a, b);
  }

  private void narrow(int a, int b) throws Exception {
    expect(a + b, "add32", a, b);
    expect(a - b, "sub32", a, b);
    expect(a * b, "mul32", a, b);
    expect(a & b, "and32", a, b);
    expect(a | b, "or32", a, b);
    expect(a ^ b, "xor32", a, b);
    expect(a << b, "shl32", a, b);
    expect(a >>> b, "shru32", a, b);
    expect(a >> b, "shrs32", a, b);
    expect(Integer.rotateLeft(a, b), "rotl32", a, b);
    expect(Integer.rotateRight(a, b), "rotr32", a, b);
    expect((a & 1) != 0 ? a : b, "select32", a, b);
    if (b == 0) return;
    expect(Integer.divideUnsigned(a, b), "divu32", a, b);
    expect(Integer.remainderUnsigned(a, b), "remu32", a, b);
  }

  private void memory(long v) throws Exception {
    long old = 0x1122334455667788L;
    long[] expected = {
      v & 0xff, (old & ~0xffL) | (v & 0xff), (old & ~0xffffL) | (v & 0xffff),
      (old & ~0xffffffffL) | (v & 0xffffffffL), (byte) v, v & 0xffff, (short) v, v & 0xffffffffL,
      (int) v, v, 99
    };
    for (int how = 0; how < expected.length; how++) expect(expected[how], "memory", 4096, v, how);
    int w = (int) v;
    int[] narrow = {
      w & 0xff, (byte) w, w & 0xffff, (short) w, (w & ~0xff) | 0xa5, (w & ~0xffff) | 0xa55a, w
    };
    for (int how = 0; how < narrow.length; how++) expect(narrow[how], "memory32", 4096, w, how);
  }

  private static int control(int n) {
    int sum = 0;
    for (int i = 0; i < n; i++) {
      for (int j = i; j < n; j++) {
        if ((i ^ j) == 5) continue;
        if (i * j > 700) return sum;
        sum += (i & 1) != 0 ? 1 + j : i;
      }
    }
    return sum;
  }
}
