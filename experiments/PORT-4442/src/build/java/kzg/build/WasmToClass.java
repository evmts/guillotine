package kzg.build;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Translates a WebAssembly module to one JVM class of static methods, ahead of time.
 *
 * <p>It covers the integer subset that clang emits for freestanding C, and rejects anything else by
 * name. WebAssembly and the JVM are both verified stack machines, so most instructions map one to
 * one. What needs care is structured control flow, unsigned arithmetic and stack map frames.
 */
public final class WasmToClass {
  static final String CPU = "kzg/jvm/Cpu";
  private static final int I32 = 0x7f;
  private static final int I64 = 0x7e;

  /** HotSpot never compiles a method that has more bytecode than this. */
  public static final int HUGE_METHOD = 8000;

  private static final class Type {
    int[] params;
    int[] results;

    String descriptor() {
      StringBuilder sb = new StringBuilder("(");
      for (int p : params) sb.append(p == I32 ? 'I' : 'J');
      sb.append('L').append(CPU).append(";)");
      sb.append(results.length == 0 ? 'V' : results[0] == I32 ? 'I' : 'J');
      return sb.toString();
    }
  }

  public static final class Result {
    public byte[] classFile;
    public byte[] memory;
    public int stackPointer;
    public final Map<String, Integer> methodSizes = new LinkedHashMap<>();
  }

  private final byte[] in;
  private int at;
  private final List<Type> types = new ArrayList<>();
  private final List<Type> functions = new ArrayList<>();
  private final Map<Integer, String> names = new LinkedHashMap<>();
  private final List<int[]> bodies = new ArrayList<>();
  private final List<Integer> globals = new ArrayList<>();
  private final List<Boolean> globalMutable = new ArrayList<>();
  private int memoryPages;
  private final ClassWriter out;
  private final boolean ticks;

  private final int sabotage;

  private WasmToClass(byte[] module, String className, boolean ticks, int sabotage) {
    this.in = module;
    this.out = new ClassWriter(className);
    this.ticks = ticks;
    this.sabotage = sabotage;
  }

  /**
   * @param ticks whether loops that contain calls poll for cancellation and yield
   * @param sabotage opcode that is translated as its signed or unsigned twin, or -1. Only for the
   *     negative controls.
   */
  public static Result translate(byte[] module, String className, boolean ticks, int sabotage) {
    return new WasmToClass(module, className, ticks, sabotage).run();
  }

  // ---- Module decoding ------------------------------------------------------------------------

  private int u8() {
    return in[at++] & 0xff;
  }

  private int leb() {
    return (int) lebU();
  }

  private long lebU() {
    long r = 0;
    int shift = 0;
    int b;
    do {
      b = u8();
      r |= (long) (b & 0x7f) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    return r;
  }

  private long lebS() {
    long r = 0;
    int shift = 0;
    int b;
    do {
      b = u8();
      r |= (long) (b & 0x7f) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    if (shift < 64 && (b & 0x40) != 0) r |= -1L << shift;
    return r;
  }

  private String text() {
    int n = leb();
    String s = new String(in, at, n, StandardCharsets.UTF_8);
    at += n;
    return s;
  }

  private int constant() {
    if (u8() != 0x41) throw unsupported("initializer that is not i32.const");
    int v = (int) lebS();
    if (u8() != 0x0b) throw unsupported("compound initializer");
    return v;
  }

  private static IllegalArgumentException unsupported(String what) {
    return new IllegalArgumentException("Unsupported WebAssembly: " + what);
  }

  private Result run() {
    if (in.length < 8 || in[0] != 0 || in[1] != 'a' || in[2] != 's' || in[3] != 'm' || in[4] != 1) {
      throw new IllegalArgumentException("Not a WebAssembly 1 module");
    }
    at = 8;
    Result result = new Result();
    byte[] memory = new byte[0];
    while (at < in.length) {
      int id = u8();
      int size = leb();
      int end = at + size;
      if (end > in.length || size < 0) throw new IllegalArgumentException("Truncated module");
      switch (id) {
        case 0:
          if (text().equals("name")) debugNames(end);
          break;
        case 4: // a table without elements; call_indirect itself is rejected
        case 12: // data count
          break;
        case 1:
          for (int n = leb(); n > 0; n--) {
            if (u8() != 0x60) throw unsupported("type form");
            Type t = new Type();
            t.params = valueTypes();
            t.results = valueTypes();
            if (t.results.length > 1) throw unsupported("multiple results");
            types.add(t);
          }
          break;
        case 2:
          int imports = leb();
          if (imports != 0) {
            throw unsupported("import " + text() + "." + text() + " (the module must be closed)");
          }
          break;
        case 3:
          for (int n = leb(); n > 0; n--) functions.add(types.get(leb()));
          break;
        case 5:
          if (leb() != 1) throw unsupported("more than one memory");
          int flags = u8();
          if ((flags & ~1) != 0) throw unsupported("shared or 64-bit memory");
          memoryPages = leb();
          if ((flags & 1) != 0) leb();
          memory = new byte[Math.multiplyExact(memoryPages, 65536)];
          break;
        case 6:
          for (int n = leb(); n > 0; n--) {
            if (u8() != I32) throw unsupported("global that is not i32");
            globalMutable.add(u8() == 1);
            globals.add(constant());
          }
          break;
        case 7:
          for (int n = leb(); n > 0; n--) {
            String name = text();
            int kind = u8();
            int i = leb();
            if (kind == 0) names.put(i, name);
          }
          break;
        case 10:
          for (int n = leb(); n > 0; n--) {
            int length = leb();
            bodies.add(new int[] {at, at + length});
            at += length;
          }
          break;
        case 11:
          for (int n = leb(); n > 0; n--) {
            if (leb() != 0) throw unsupported("passive data segment");
            int offset = constant();
            int length = leb();
            System.arraycopy(in, at, memory, offset, length);
            at += length;
          }
          break;
        default:
          throw unsupported("section " + id + " (element segments and start functions are not needed here)");
      }
      at = end;
    }
    for (int i = 1; i < globals.size(); i++) {
      if (globalMutable.get(i)) throw unsupported("second mutable global");
    }
    for (int i = 0; i < bodies.size(); i++) {
      result.methodSizes.put(methodName(i), new Body(i).translate());
    }
    result.classFile = out.toBytes();
    result.memory = memory;
    result.stackPointer = globals.get(0);
    return result;
  }

  /** Keeps C function names, so that Java stack traces and profilers show them. */
  private void debugNames(int end) {
    while (at < end) {
      int kind = u8();
      int size = leb();
      int next = at + size;
      if (kind == 1) {
        for (int n = leb(); n > 0; n--) {
          int i = leb();
          String name = text().replaceAll("[^A-Za-z0-9_]", "_");
          if (!names.containsKey(i)) names.put(i, "c_" + name + "_" + i);
        }
      }
      at = next;
    }
  }

  private int[] valueTypes() {
    int[] t = new int[leb()];
    for (int i = 0; i < t.length; i++) {
      t[i] = u8();
      if (t[i] != I32 && t[i] != I64) throw unsupported("value type 0x" + Integer.toHexString(t[i]));
    }
    return t;
  }

  private String methodName(int i) {
    String n = names.get(i);
    return n != null ? n : "f" + i;
  }

  // ---- Function bodies ------------------------------------------------------------------------

  private static final class Label {
    int position = -1;
    boolean used;
    final List<int[]> patches = new ArrayList<>(); // {instruction start, operand offset, width}
  }

  private static final class Block {
    boolean loop;
    int height;
    int result; // 0, I32 or I64
    Label target; // where a branch to this block goes
    Label otherwise; // start of the else part, if still unbound
    boolean deadOnEntry;
  }

  /** Comparison whose 0/1 result has not been materialized, waiting to be fused with a branch. */
  private enum Cmp {
    NONE, EQZ, EQ, NE, LTS, LTU, GTS, GTU, LES, LEU, GES, GEU
  }

  private final class Body {
    private final int id;
    private final Type type;
    private final int[] range;
    private byte[] code = new byte[1024];
    private int size;
    private final List<Integer> stack = new ArrayList<>();
    private int width;
    private int maxStack;
    private final List<Block> blocks = new ArrayList<>();
    private int[] localTypes;
    private int[] slots;
    private int cpuSlot;
    private int memSlot;
    private int tempSlot;
    private int maxLocals;
    private boolean dead;
    private Cmp pending = Cmp.NONE;
    private boolean pendingWide;
    private final ByteArrayOutputStream frames = new ByteArrayOutputStream();
    private int frameCount;
    private int lastFrame = -1;
    private final Set<Integer> loopsWithCalls = new HashSet<>();

    Body(int id) {
      this.id = id;
      this.type = functions.get(id);
      this.range = bodies.get(id);
    }

    int translate() {
      findLoopsWithCalls();
      at = range[0];
      List<Integer> all = new ArrayList<>();
      for (int p : type.params) all.add(p);
      int params = all.size();
      for (int n = leb(); n > 0; n--) {
        int count = leb();
        int t = u8();
        if (t != I32 && t != I64) throw unsupported("local type 0x" + Integer.toHexString(t));
        for (int i = 0; i < count; i++) all.add(t);
      }
      localTypes = all.stream().mapToInt(Integer::intValue).toArray();
      slots = new int[localTypes.length];
      int slot = 0;
      for (int i = 0; i < params; i++) {
        slots[i] = slot;
        slot += words(localTypes[i]);
      }
      cpuSlot = slot++;
      memSlot = slot++;
      for (int i = params; i < localTypes.length; i++) {
        slots[i] = slot;
        slot += words(localTypes[i]);
      }
      tempSlot = slot;
      maxLocals = slot + 2;

      var(0x19, cpuSlot);
      push(1);
      op(0xb4);
      u2(out.fieldRef(CPU, "mem", "[B"));
      var(0x3a, memSlot);
      pop(1);
      for (int i = params; i < localTypes.length; i++) {
        boolean wide = localTypes[i] == I64;
        op(wide ? 0x09 : 0x03);
        push(words(localTypes[i]));
        var(wide ? 0x37 : 0x36, slots[i]);
        pop(words(localTypes[i]));
      }

      Block outer = new Block();
      outer.result = type.results.length == 0 ? 0 : type.results[0];
      outer.target = new Label();
      blocks.add(outer);
      while (!blocks.isEmpty()) instruction();
      if (at != range[1]) throw new IllegalArgumentException("Function " + id + " has trailing bytes");
      if (size >= 65536) throw unsupported("function " + methodName(id) + " of " + size + " bytes");
      out.method(
          methodName(id),
          type.descriptor(),
          maxStack,
          maxLocals,
          Arrays.copyOf(code, size),
          frames.toByteArray(),
          frameCount);
      return size;
    }

    /** Leaf loops stay free of polling; they are short and hot. */
    private void findLoopsWithCalls() {
      if (!ticks) return;
      at = range[0];
      for (int n = leb(); n > 0; n--) {
        leb();
        u8();
      }
      List<Integer> open = new ArrayList<>();
      while (at < range[1]) {
        int start = at;
        int o = u8();
        if (o == 0x02 || o == 0x03 || o == 0x04) {
          open.add(o == 0x03 ? start : -1);
          u8();
        } else if (o == 0x0b) {
          if (!open.isEmpty()) open.remove(open.size() - 1);
        } else {
          if (o == 0x10) loopsWithCalls.addAll(open);
          skipOperands(o);
        }
      }
    }

    private void skipOperands(int o) {
      if (o == 0x0e) {
        for (int n = leb(); n >= 0; n--) leb();
      } else if (o == 0x0c || o == 0x0d || o == 0x10 || (o >= 0x20 && o <= 0x24)) {
        leb();
      } else if (o >= 0x28 && o <= 0x3e) {
        leb();
        leb();
      } else if (o == 0x3f || o == 0x40) {
        u8();
      } else if (o == 0x41 || o == 0x42) {
        lebS();
      } else if (o == 0xfc) {
        int sub = leb();
        if (sub == 10) at += 2;
        else if (sub == 11) at += 1;
        else throw unsupported("opcode 0xfc " + sub);
      }
    }

    // Emission helpers.

    private int words(int t) {
      return t == I64 ? 2 : t == 0 ? 0 : 1;
    }

    private void op(int b) {
      if (size == code.length) code = Arrays.copyOf(code, size * 2);
      code[size++] = (byte) b;
    }

    private void u2(int v) {
      op(v >> 8);
      op(v);
    }

    private void u4(int v) {
      u2(v >>> 16);
      u2(v);
    }

    private void push(int words) {
      width += words;
      maxStack = Math.max(maxStack, width);
    }

    private void pop(int words) {
      width -= words;
      if (width < 0) throw new IllegalStateException("stack underflow in function " + id);
    }

    private void pushType(int t) {
      stack.add(t);
      push(words(t));
    }

    private int popType() {
      int t = stack.remove(stack.size() - 1);
      pop(words(t));
      return t;
    }

    private void popType(int expected) {
      if (popType() != expected) throw new IllegalStateException("type error in function " + id);
    }

    private void var(int opcode, int slot) {
      if (slot > 255) {
        op(0xc4);
        op(opcode);
        u2(slot);
      } else {
        op(opcode);
        op(slot);
      }
    }

    private void loadLocal(int i) {
      boolean wide = localTypes[i] == I64;
      if (slots[i] < 4) op((wide ? 0x1e : 0x1a) + slots[i]);
      else var(wide ? 0x16 : 0x15, slots[i]);
      pushType(localTypes[i]);
    }

    private void storeLocal(int i) {
      boolean wide = localTypes[i] == I64;
      popType(localTypes[i]);
      if (slots[i] < 4) op((wide ? 0x3f : 0x3b) + slots[i]);
      else var(wide ? 0x37 : 0x36, slots[i]);
    }

    /** Pushes an int constant without tracking it on the typed stack. */
    private void rawInt(int v) {
      if (v >= -1 && v <= 5) {
        op(0x03 + v);
      } else if (v == (byte) v) {
        op(0x10);
        op(v);
      } else if (v == (short) v) {
        op(0x11);
        u2(v);
      } else {
        int c = out.intConst(v);
        if (c < 256) {
          op(0x12);
          op(c);
        } else {
          op(0x13);
          u2(c);
        }
      }
      push(1);
    }

    private void rawLong(long v) {
      if (v == 0 || v == 1) {
        op(0x09 + (int) v);
      } else {
        op(0x14);
        u2(out.longConst(v));
      }
      push(2);
    }

    private void invoke(String owner, String name, String descriptor) {
      op(0xb8);
      u2(out.methodRef(owner, name, descriptor));
    }

    private void jump(int opcode, Label target) {
      int start = size;
      op(opcode);
      target.used = true;
      target.patches.add(new int[] {start, size, 2});
      u2(0);
      if (target.position >= 0) patch(target);
    }

    private void patch(Label label) {
      for (int[] p : label.patches) {
        int distance = label.position - p[0];
        if (p[2] == 2) {
          if (distance != (short) distance) {
            throw unsupported("branch of " + distance + " bytes in function " + methodName(id));
          }
          code[p[1]] = (byte) (distance >> 8);
          code[p[1] + 1] = (byte) distance;
        } else {
          for (int i = 0; i < 4; i++) code[p[1] + i] = (byte) (distance >> (24 - 8 * i));
        }
      }
      label.patches.clear();
    }

    private void bind(Label label) {
      label.position = size;
      patch(label);
      frame();
    }

    private void frameU2(int v) {
      frames.write(v >> 8);
      frames.write(v);
    }

    private void frameType(int t) {
      frames.write(t == I64 ? 4 : 1);
    }

    private void frame() {
      if (lastFrame == size) return; // Two labels at one place share a frame.
      int delta = size - lastFrame - 1;
      boolean first = frameCount == 0;
      lastFrame = size;
      frameCount++;
      if (!first && stack.isEmpty()) {
        frames.write(251);
        frameU2(delta);
        return;
      }
      if (!first && stack.size() == 1) {
        frames.write(247);
        frameU2(delta);
        frameType(stack.get(0));
        return;
      }
      frames.write(255);
      frameU2(delta);
      int params = type.params.length;
      frameU2(localTypes.length + 2);
      for (int i = 0; i < params; i++) frameType(localTypes[i]);
      frames.write(7);
      frameU2(out.classRef(CPU));
      frames.write(7);
      frameU2(out.classRef("[B"));
      for (int i = params; i < localTypes.length; i++) frameType(localTypes[i]);
      frameU2(stack.size());
      for (int t : stack) frameType(t);
    }

    // Comparisons.

    private void compare(Cmp cmp, boolean wide) {
      popType(wide ? I64 : I32);
      if (cmp != Cmp.EQZ) popType(wide ? I64 : I32);
      pending = cmp;
      pendingWide = wide;
      stack.add(I32); // accounted for when it is materialized
    }

    /** Turns a waiting comparison into a 0/1 int on the operand stack. */
    private void settle() {
      if (pending == Cmp.NONE) return;
      Cmp cmp = pending;
      pending = Cmp.NONE;
      String t = pendingWide ? "J" : "I";
      String name =
          new String[] {"", "eqz", "eq", "ne", "ltS", "ltU", "gtS", "gtU", "leS", "leU", "geS", "geU"}
              [cmp.ordinal()];
      invoke(CPU, name, "(" + (cmp == Cmp.EQZ ? t : t + t) + ")I");
      push(1);
    }

    private Cmp inverse(Cmp cmp) {
      switch (cmp) {
        case EQ: return Cmp.NE;
        case NE: return Cmp.EQ;
        case LTS: return Cmp.GES;
        case GES: return Cmp.LTS;
        case LTU: return Cmp.GEU;
        case GEU: return Cmp.LTU;
        case GTS: return Cmp.LES;
        case LES: return Cmp.GTS;
        case GTU: return Cmp.LEU;
        case LEU: return Cmp.GTU;
        default: throw new IllegalStateException();
      }
    }

    /** Consumes the condition on top of the stack and jumps when it is (or is not) non-zero. */
    private void branchIf(boolean whenTrue, Label target) {
      Cmp cmp = pending;
      if (cmp == Cmp.NONE) {
        popType(I32);
        jump(whenTrue ? 0x9a : 0x99, target);
        return;
      }
      pending = Cmp.NONE;
      stack.remove(stack.size() - 1);
      // ifeq ifne iflt ifge ifgt ifle = 0x99..0x9e; if_icmp* = 0x9f..0xa4
      int code;
      switch (cmp) {
        case EQZ:
        case EQ:
          code = 0;
          break;
        case NE:
          code = 1;
          break;
        case LTS:
        case LTU:
          code = 2;
          break;
        case GES:
        case GEU:
          code = 3;
          break;
        case GTS:
        case GTU:
          code = 4;
          break;
        default:
          code = 5;
      }
      if (!whenTrue) code ^= 1;
      boolean unsigned = cmp == Cmp.LTU || cmp == Cmp.GTU || cmp == Cmp.LEU || cmp == Cmp.GEU;
      if (cmp == Cmp.EQZ) {
        if (pendingWide) {
          op(0x09);
          push(4);
          pop(4);
          op(0x94);
        }
        jump(0x99 + code, target);
      } else if (unsigned) {
        invoke(
            pendingWide ? "java/lang/Long" : "java/lang/Integer",
            "compareUnsigned",
            pendingWide ? "(JJ)I" : "(II)I");
        jump(0x99 + code, target);
      } else if (pendingWide) {
        op(0x94);
        jump(0x99 + code, target);
      } else {
        jump(0x9f + code, target);
      }
    }

    // Control flow.

    private Block blockAt(int depth) {
      return blocks.get(blocks.size() - 1 - depth);
    }

    private int surplus(Block b) {
      int carried = b.loop || b.result == 0 ? 0 : 1;
      return stack.size() - b.height - carried;
    }

    /** Emits an unconditional branch. The typed stack is left as it was. */
    private void branch(int depth) {
      Block b = blockAt(depth);
      boolean outermost = depth == blocks.size() - 1;
      if (outermost) {
        op(b.result == 0 ? 0xb1 : b.result == I32 ? 0xac : 0xad);
        return;
      }
      if (surplus(b) > 0) {
        boolean carries = !b.loop && b.result != 0;
        int top = stack.size() - 1;
        if (carries) var(b.result == I64 ? 0x37 : 0x36, tempSlot);
        for (int i = carries ? top - 1 : top; i >= b.height; i--) op(stack.get(i) == I64 ? 0x58 : 0x57);
        if (carries) var(b.result == I64 ? 0x16 : 0x15, tempSlot);
        maxStack = Math.max(maxStack, width + 2);
      }
      jump(0xa7, b.target);
    }

    private void open(int o) {
      int t = u8();
      if (t != 0x40 && t != I32 && t != I64) throw unsupported("block type " + t);
      Block b = new Block();
      b.loop = o == 0x03;
      b.result = t == 0x40 ? 0 : t;
      b.target = new Label();
      b.deadOnEntry = dead;
      if (!dead && o == 0x04) {
        b.otherwise = new Label();
        branchIf(false, b.otherwise);
      }
      b.height = stack.size();
      blocks.add(b);
    }

    private void reset(Block b) {
      while (stack.size() > b.height) popType();
    }

    private void otherwise() {
      Block b = blockAt(0);
      if (b.deadOnEntry) return;
      if (!dead) jump(0xa7, b.target);
      reset(b);
      bind(b.otherwise);
      b.otherwise = null;
      dead = false;
    }

    private void close() {
      Block b = blockAt(0);
      boolean outermost = blocks.size() == 1;
      if (outermost) {
        if (!dead) branch(0);
        blocks.remove(0);
        return;
      }
      blocks.remove(blocks.size() - 1);
      if (b.deadOnEntry) return;
      if (b.otherwise != null) { // an if without else
        if (dead) reset(b);
        bind(b.otherwise);
        dead = false;
      }
      if (!b.loop && b.target.used) {
        if (dead) {
          reset(b);
          if (b.result != 0) pushType(b.result);
        }
        bind(b.target);
        dead = false;
      }
    }

    private void table() {
      int n = leb();
      int[] targets = new int[n + 1];
      for (int i = 0; i <= n; i++) targets[i] = leb();
      if (dead) return;
      popType(I32);
      for (int t : targets) {
        if (t == blocks.size() - 1 || surplus(blockAt(t)) != 0) {
          throw unsupported("br_table that unwinds the stack");
        }
      }
      int start = size;
      op(0xaa);
      while (size % 4 != 0) op(0);
      wide(blockAt(targets[n]).target, start);
      u4(0);
      u4(n - 1);
      for (int i = 0; i < n; i++) wide(blockAt(targets[i]).target, start);
      dead = true;
    }

    private void wide(Label target, int start) {
      target.used = true;
      target.patches.add(new int[] {start, size, 4});
      u4(0);
      if (target.position >= 0) patch(target);
    }

    private void instruction() {
      int start = at;
      int o = u8();
      // A waiting comparison survives only into an instruction that can absorb it.
      if (!dead && pending != Cmp.NONE && o != 0x0d && o != 0x04) {
        if (o == 0x45 && pending != Cmp.EQZ) {
          pending = inverse(pending);
          return;
        }
        settle();
      }
      switch (o) {
        case 0x00:
          if (dead) return;
          invoke(CPU, "trap", "()Ljava/lang/RuntimeException;");
          push(1);
          op(0xbf);
          pop(1);
          dead = true;
          return;
        case 0x01:
          return;
        case 0x02:
        case 0x04:
          open(o);
          return;
        case 0x03:
          open(o);
          if (!dead) {
            bind(blockAt(0).target);
            if (loopsWithCalls.contains(start)) {
              var(0x19, cpuSlot);
              push(1);
              invoke(CPU, "tick", "(L" + CPU + ";)V");
              pop(1);
            }
          }
          return;
        case 0x05:
          otherwise();
          return;
        case 0x0b:
          close();
          return;
        case 0x0c:
          {
            int depth = leb();
            if (!dead) branch(depth);
            dead = true;
            return;
          }
        case 0x0d:
          conditional(leb());
          return;
        case 0x0e:
          table();
          return;
        case 0x0f:
          if (!dead) branch(blocks.size() - 1);
          dead = true;
          return;
        default:
          if (dead) skipOperands(o);
          else plain(o);
      }
    }

    private void conditional(int depth) {
      if (dead) return;
      Block b = blockAt(depth);
      boolean outermost = depth == blocks.size() - 1;
      int height = stack.size();
      int carried = b.loop || b.result == 0 ? 0 : 1;
      if (!outermost && height - 1 - b.height - carried == 0) {
        branchIf(true, b.target);
        return;
      }
      Label skip = new Label();
      branchIf(false, skip);
      branch(depth);
      bind(skip);
    }

    private void binary(int opcode, int t) {
      popType(t);
      popType(t);
      op(opcode);
      pushType(t);
    }

    private void shift(int opcode, boolean wide) {
      if (wide) {
        op(0x88); // l2i
        popType(I64);
      } else {
        popType(I32);
      }
      op(opcode);
    }

    private void helper(String owner, String name, String descriptor, int arguments, int result) {
      for (int i = 0; i < arguments; i++) popType();
      invoke(owner, name, descriptor);
      if (result != 0) pushType(result);
    }

    private void load(String name, int result) {
      leb();
      int offset = leb();
      popType(I32);
      push(1);
      rawInt(offset);
      var(0x19, memSlot);
      push(1);
      invoke(CPU, name, "(II[B)" + (result == I64 ? "J" : "I"));
      pop(3);
      pushType(result);
    }

    private void store(String name, int value) {
      leb();
      int offset = leb();
      rawInt(offset);
      var(0x19, memSlot);
      push(1);
      invoke(CPU, name, "(I" + (value == I64 ? "J" : "I") + "I[B)V");
      pop(2);
      popType(value);
      popType(I32);
    }

    private void memorySize() {
      if (u8() != 0) throw unsupported("memory index");
      var(0x19, memSlot);
      push(1);
      invoke(CPU, "pages", "([B)I");
      pop(1);
      pushType(I32);
    }

    /** The most tempting mistakes in this kind of translator are about signedness. */
    private int twin(int o) {
      switch (o) {
        case 0x35: return 0x34; // i64.load32_u -> i64.load32_s
        case 0x2d: return 0x2c; // i32.load8_u -> i32.load8_s
        case 0x49: return 0x48; // i32.lt_u -> i32.lt_s
        case 0x54: return 0x53; // i64.lt_u -> i64.lt_s
        case 0x76: return 0x75; // i32.shr_u -> i32.shr_s
        case 0x88: return 0x87; // i64.shr_u -> i64.shr_s
        case 0xad: return 0xac; // i64.extend_i32_u -> i64.extend_i32_s
        case 0x77: return 0x78; // i32.rotl -> i32.rotr
        default: throw unsupported("sabotage of opcode 0x" + Integer.toHexString(o));
      }
    }

    private void plain(int opcode) {
      final int o = opcode == sabotage ? twin(opcode) : opcode;
      final String integer = "java/lang/Integer";
      final String longs = "java/lang/Long";
      switch (o) {
        case 0x10:
          {
            int f = leb();
            Type t = functions.get(f);
            var(0x19, cpuSlot);
            push(1);
            invoke(out.name, methodName(f), t.descriptor());
            pop(1);
            for (int i = t.params.length - 1; i >= 0; i--) popType(t.params[i]);
            if (t.results.length == 1) pushType(t.results[0]);
            return;
          }
        case 0x1a:
          op(popType() == I64 ? 0x58 : 0x57);
          return;
        case 0x1b:
          {
            popType(I32);
            int t = popType();
            popType(t);
            invoke(CPU, "sel", t == I64 ? "(JJI)J" : "(III)I");
            pushType(t);
            return;
          }
        case 0x20:
          loadLocal(leb());
          return;
        case 0x21:
          storeLocal(leb());
          return;
        case 0x22:
          {
            int i = leb();
            boolean wide = localTypes[i] == I64;
            op(wide ? 0x5c : 0x59);
            pushType(localTypes[i]);
            storeLocal(i);
            return;
          }
        case 0x23:
          {
            int g = leb();
            if (!globalMutable.get(g)) {
              rawInt(globals.get(g));
              pop(1);
            } else {
              var(0x19, cpuSlot);
              op(0xb4);
              u2(out.fieldRef(CPU, "g0", "I"));
            }
            pushType(I32);
            return;
          }
        case 0x24:
          leb();
          popType(I32);
          push(1);
          var(0x19, cpuSlot);
          push(1);
          op(0x5f);
          op(0xb5);
          u2(out.fieldRef(CPU, "g0", "I"));
          pop(2);
          return;
        case 0x28: load("ld32", I32); return;
        case 0x29: load("ld64", I64); return;
        case 0x2c: load("ld8s", I32); return;
        case 0x2d: load("ld8u", I32); return;
        case 0x2e: load("ld16s", I32); return;
        case 0x2f: load("ld16u", I32); return;
        case 0x30: load("ld8sL", I64); return;
        case 0x31: load("ld8uL", I64); return;
        case 0x32: load("ld16sL", I64); return;
        case 0x33: load("ld16uL", I64); return;
        case 0x34: load("ld32sL", I64); return;
        case 0x35: load("ld32uL", I64); return;
        case 0x36: store("st32", I32); return;
        case 0x37: store("st64", I64); return;
        case 0x3a: store("st8", I32); return;
        case 0x3b: store("st16", I32); return;
        case 0x3c: store("st8L", I64); return;
        case 0x3d: store("st16L", I64); return;
        case 0x3e: store("st32L", I64); return;
        case 0x3f: memorySize(); return;
        case 0x41:
          rawInt((int) lebS());
          pop(1);
          pushType(I32);
          return;
        case 0x42:
          {
            long v = lebS();
            int next = in[at] & 0xff;
            if (next == sabotage) next = twin(next);
            if (next >= 0x86 && next <= 0x88) { // a constant shift count needs no long
              at++;
              rawInt((int) v);
              pop(1);
              op(next == 0x86 ? 0x79 : next == 0x87 ? 0x7b : 0x7d);
              return;
            }
            rawLong(v);
            pop(2);
            pushType(I64);
            return;
          }
        case 0x45: compare(Cmp.EQZ, false); return;
        case 0x46: compare(Cmp.EQ, false); return;
        case 0x47: compare(Cmp.NE, false); return;
        case 0x48: compare(Cmp.LTS, false); return;
        case 0x49: compare(Cmp.LTU, false); return;
        case 0x4a: compare(Cmp.GTS, false); return;
        case 0x4b: compare(Cmp.GTU, false); return;
        case 0x4c: compare(Cmp.LES, false); return;
        case 0x4d: compare(Cmp.LEU, false); return;
        case 0x4e: compare(Cmp.GES, false); return;
        case 0x4f: compare(Cmp.GEU, false); return;
        case 0x50: compare(Cmp.EQZ, true); return;
        case 0x51: compare(Cmp.EQ, true); return;
        case 0x52: compare(Cmp.NE, true); return;
        case 0x53: compare(Cmp.LTS, true); return;
        case 0x54: compare(Cmp.LTU, true); return;
        case 0x55: compare(Cmp.GTS, true); return;
        case 0x56: compare(Cmp.GTU, true); return;
        case 0x57: compare(Cmp.LES, true); return;
        case 0x58: compare(Cmp.LEU, true); return;
        case 0x59: compare(Cmp.GES, true); return;
        case 0x5a: compare(Cmp.GEU, true); return;
        case 0x67: helper(integer, "numberOfLeadingZeros", "(I)I", 1, I32); return;
        case 0x68: helper(integer, "numberOfTrailingZeros", "(I)I", 1, I32); return;
        case 0x69: helper(integer, "bitCount", "(I)I", 1, I32); return;
        case 0x6a: binary(0x60, I32); return;
        case 0x6b: binary(0x64, I32); return;
        case 0x6c: binary(0x68, I32); return;
        case 0x6e: helper(integer, "divideUnsigned", "(II)I", 2, I32); return;
        case 0x70: helper(integer, "remainderUnsigned", "(II)I", 2, I32); return;
        case 0x71: binary(0x7e, I32); return;
        case 0x72: binary(0x80, I32); return;
        case 0x73: binary(0x82, I32); return;
        case 0x74: shift(0x78, false); return;
        case 0x75: shift(0x7a, false); return;
        case 0x76: shift(0x7c, false); return;
        case 0x77: helper(integer, "rotateLeft", "(II)I", 2, I32); return;
        case 0x78: helper(integer, "rotateRight", "(II)I", 2, I32); return;
        case 0x79: wideCount("numberOfLeadingZeros"); return;
        case 0x7a: wideCount("numberOfTrailingZeros"); return;
        case 0x7b: wideCount("bitCount"); return;
        case 0x7c: binary(0x61, I64); return;
        case 0x7d: binary(0x65, I64); return;
        case 0x7e: binary(0x69, I64); return;
        case 0x80: helper(longs, "divideUnsigned", "(JJ)J", 2, I64); return;
        case 0x82: helper(longs, "remainderUnsigned", "(JJ)J", 2, I64); return;
        case 0x83: binary(0x7f, I64); return;
        case 0x84: binary(0x81, I64); return;
        case 0x85: binary(0x83, I64); return;
        case 0x86: shift(0x79, true); return;
        case 0x87: shift(0x7b, true); return;
        case 0x88: shift(0x7d, true); return;
        case 0x89: rotate("rotateLeft"); return;
        case 0x8a: rotate("rotateRight"); return;
        case 0xa7: convert(I64, I32, 0x88); return;
        case 0xac: convert(I32, I64, 0x85); return;
        case 0xad:
          convert(I32, I64, 0x85);
          rawLong(0xffffffffL);
          pop(2);
          op(0x7f);
          return;
        case 0xc0: convert(I32, I32, 0x91); return;
        case 0xc1: convert(I32, I32, 0x93); return;
        case 0xc2: convert(I64, I64, 0x88, 0x91, 0x85); return;
        case 0xc3: convert(I64, I64, 0x88, 0x93, 0x85); return;
        case 0xc4: convert(I64, I64, 0x88, 0x85); return;
        case 0xfc:
          {
            int sub = leb();
            if (sub == 10) at += 2;
            else if (sub == 11) at += 1;
            else throw unsupported("opcode 0xfc " + sub);
            var(0x19, memSlot);
            push(1);
            invoke(CPU, sub == 10 ? "copy" : "fill", "(III[B)V");
            pop(1);
            popType(I32);
            popType(I32);
            popType(I32);
            return;
          }
        default:
          throw unsupported("opcode 0x" + Integer.toHexString(o) + " in " + methodName(id));
      }
    }

    private void wideCount(String name) {
      helper("java/lang/Long", name, "(J)I", 1, I32);
      convert(I32, I64, 0x85);
    }

    private void rotate(String name) {
      op(0x88);
      popType(I64);
      pushType(I32);
      helper("java/lang/Long", name, "(JI)J", 2, I64);
    }

    private void convert(int from, int to, int... opcodes) {
      popType(from);
      for (int c : opcodes) op(c);
      pushType(to);
    }
  }
}
