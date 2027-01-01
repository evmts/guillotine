package kzg.jvm;

import java.lang.invoke.MethodHandles;
import java.lang.invoke.VarHandle;
import java.nio.ByteOrder;
import java.util.Arrays;
import java.util.concurrent.CancellationException;
import java.util.concurrent.locks.LockSupport;

/**
 * The machine that one KZG call runs on: a private linear memory and a stack pointer.
 *
 * <p>The generated class {@code KzgCode} holds the translated c-kzg and blst functions. It touches
 * memory only through the static helpers below, so every access is bounds checked by the JVM. A
 * faulty access throws {@link IndexOutOfBoundsException} instead of killing the process.
 */
public final class Cpu {
  private static final VarHandle I16 =
      MethodHandles.byteArrayViewVarHandle(short[].class, ByteOrder.LITTLE_ENDIAN);
  private static final VarHandle I32 =
      MethodHandles.byteArrayViewVarHandle(int[].class, ByteOrder.LITTLE_ENDIAN);
  private static final VarHandle I64 =
      MethodHandles.byteArrayViewVarHandle(long[].class, ByteOrder.LITTLE_ENDIAN);

  /** Outer-loop iterations between two looks at the clock and the interrupt flag. */
  private static final int TICKS = 16;

  final byte[] mem;

  /** Mutable module global 0, the C stack pointer. */
  int g0;

  private int fuel = TICKS;

  /** {@link System#nanoTime} after which the running call gives up; {@code Long.MAX_VALUE} = never. */
  long deadline = Long.MAX_VALUE;

  /** How long a call may keep its carrier thread before it lets other virtual threads run. */
  long sliceNanos = Long.MAX_VALUE;

  private long sliceEnd = Long.MAX_VALUE;

  Cpu(byte[] mem, int stackPointer) {
    this.mem = mem;
    this.g0 = stackPointer;
  }

  void begin(long deadlineNanos, long slice) {
    deadline = deadlineNanos;
    sliceNanos = slice;
    sliceEnd = slice == Long.MAX_VALUE ? Long.MAX_VALUE : System.nanoTime() + slice;
    fuel = TICKS;
  }

  /** Called by generated code at the head of every loop that contains a call. */
  static void tick(Cpu c) {
    if (--c.fuel < 0) c.slowTick();
  }

  private void slowTick() {
    fuel = TICKS;
    if (Thread.currentThread().isInterrupted()) {
      throw new CancellationException("KZG call interrupted");
    }
    if (deadline == Long.MAX_VALUE && sliceEnd == Long.MAX_VALUE) return;
    long now = System.nanoTime();
    if (deadline != Long.MAX_VALUE && now - deadline >= 0) {
      throw new CancellationException("KZG call passed its deadline");
    }
    if (sliceEnd != Long.MAX_VALUE && now - sliceEnd >= 0) {
      // Not Thread.yield(): with more calls than carriers, a virtual thread that had been woken by a
      // timer then sometimes waited for seconds: in 6 of 9 benchmark runs, against 0 of 7 with this.
      LockSupport.parkNanos(1);
      sliceEnd = System.nanoTime() + sliceNanos;
    }
  }

  static RuntimeException trap() {
    return new IllegalStateException("The KZG module trapped");
  }

  // Memory. Argument order follows the operand stack of the source module.

  static int ld8u(int a, int off, byte[] m) {
    return m[a + off] & 0xff;
  }

  static int ld8s(int a, int off, byte[] m) {
    return m[a + off];
  }

  static int ld16u(int a, int off, byte[] m) {
    return (short) I16.get(m, a + off) & 0xffff;
  }

  static int ld16s(int a, int off, byte[] m) {
    return (short) I16.get(m, a + off);
  }

  static int ld32(int a, int off, byte[] m) {
    return (int) I32.get(m, a + off);
  }

  static long ld64(int a, int off, byte[] m) {
    return (long) I64.get(m, a + off);
  }

  static long ld8uL(int a, int off, byte[] m) {
    return m[a + off] & 0xffL;
  }

  static long ld8sL(int a, int off, byte[] m) {
    return m[a + off];
  }

  static long ld16uL(int a, int off, byte[] m) {
    return (short) I16.get(m, a + off) & 0xffffL;
  }

  static long ld16sL(int a, int off, byte[] m) {
    return (short) I16.get(m, a + off);
  }

  static long ld32uL(int a, int off, byte[] m) {
    return (int) I32.get(m, a + off) & 0xffffffffL;
  }

  static long ld32sL(int a, int off, byte[] m) {
    return (int) I32.get(m, a + off);
  }

  static void st8(int a, int v, int off, byte[] m) {
    m[a + off] = (byte) v;
  }

  static void st16(int a, int v, int off, byte[] m) {
    I16.set(m, a + off, (short) v);
  }

  static void st32(int a, int v, int off, byte[] m) {
    I32.set(m, a + off, v);
  }

  static void st64(int a, long v, int off, byte[] m) {
    I64.set(m, a + off, v);
  }

  static void st8L(int a, long v, int off, byte[] m) {
    m[a + off] = (byte) v;
  }

  static void st16L(int a, long v, int off, byte[] m) {
    I16.set(m, a + off, (short) v);
  }

  static void st32L(int a, long v, int off, byte[] m) {
    I32.set(m, a + off, (int) v);
  }

  static void copy(int dst, int src, int n, byte[] m) {
    System.arraycopy(m, src, m, dst, n);
  }

  static void fill(int dst, int v, int n, byte[] m) {
    Arrays.fill(m, dst, Math.addExact(dst, n), (byte) v);
  }

  static int pages(byte[] m) {
    return m.length >>> 16;
  }

  // Comparisons and selections that are not consumed by a branch.

  static int eqz(int a) {
    return a == 0 ? 1 : 0;
  }

  static int eqz(long a) {
    return a == 0 ? 1 : 0;
  }

  static int eq(int a, int b) {
    return a == b ? 1 : 0;
  }

  static int ne(int a, int b) {
    return a != b ? 1 : 0;
  }

  static int ltS(int a, int b) {
    return a < b ? 1 : 0;
  }

  static int gtS(int a, int b) {
    return a > b ? 1 : 0;
  }

  static int leS(int a, int b) {
    return a <= b ? 1 : 0;
  }

  static int geS(int a, int b) {
    return a >= b ? 1 : 0;
  }

  static int ltU(int a, int b) {
    return a + Integer.MIN_VALUE < b + Integer.MIN_VALUE ? 1 : 0;
  }

  static int gtU(int a, int b) {
    return a + Integer.MIN_VALUE > b + Integer.MIN_VALUE ? 1 : 0;
  }

  static int leU(int a, int b) {
    return a + Integer.MIN_VALUE <= b + Integer.MIN_VALUE ? 1 : 0;
  }

  static int geU(int a, int b) {
    return a + Integer.MIN_VALUE >= b + Integer.MIN_VALUE ? 1 : 0;
  }

  static int eq(long a, long b) {
    return a == b ? 1 : 0;
  }

  static int ne(long a, long b) {
    return a != b ? 1 : 0;
  }

  static int ltS(long a, long b) {
    return a < b ? 1 : 0;
  }

  static int gtS(long a, long b) {
    return a > b ? 1 : 0;
  }

  static int leS(long a, long b) {
    return a <= b ? 1 : 0;
  }

  static int geS(long a, long b) {
    return a >= b ? 1 : 0;
  }

  static int ltU(long a, long b) {
    return a + Long.MIN_VALUE < b + Long.MIN_VALUE ? 1 : 0;
  }

  static int gtU(long a, long b) {
    return a + Long.MIN_VALUE > b + Long.MIN_VALUE ? 1 : 0;
  }

  static int leU(long a, long b) {
    return a + Long.MIN_VALUE <= b + Long.MIN_VALUE ? 1 : 0;
  }

  static int geU(long a, long b) {
    return a + Long.MIN_VALUE >= b + Long.MIN_VALUE ? 1 : 0;
  }

  static int sel(int a, int b, int c) {
    return c != 0 ? a : b;
  }

  static long sel(long a, long b, int c) {
    return c != 0 ? a : b;
  }
}
