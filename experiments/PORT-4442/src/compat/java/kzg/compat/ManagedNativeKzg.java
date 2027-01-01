package kzg.compat;

import ethereum.ckzg4844.CKZG4844JNI;
import java.util.concurrent.CancellationException;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import java.util.function.Supplier;

/**
 * The best improvement found within the current stack: the same native library, plus
 *
 * <ul>
 *   <li>a fixed pool of platform threads, so that long native calls do not pin the carriers of
 *       virtual threads;
 *   <li>a read-write lock around the global trusted setup, so that closing the library while calls
 *       are running waits for them instead of freeing memory they use.
 * </ul>
 */
public final class ManagedNativeKzg extends NativeKzg implements AutoCloseable {
  private final ReentrantReadWriteLock lifecycle = new ReentrantReadWriteLock();
  private final ExecutorService pool;
  private boolean open = true;

  /** Loads the native library and the trusted setup. */
  public ManagedNativeKzg(String trustedSetupFile, int precompute, int threads) {
    CKZG4844JNI.loadNativeLibrary();
    CKZG4844JNI.loadTrustedSetup(trustedSetupFile, precompute);
    AtomicInteger n = new AtomicInteger();
    pool =
        Executors.newFixedThreadPool(
            threads,
            task -> {
              Thread t = new Thread(task, "kzg-native-" + n.incrementAndGet());
              t.setDaemon(true);
              return t;
            });
  }

  @Override
  protected <T> T call(Supplier<T> nativeCall) {
    Future<T> result = pool.submit(() -> guarded(nativeCall));
    try {
      return result.get();
    } catch (InterruptedException e) {
      // The caller is released at once. The native call itself cannot be stopped.
      result.cancel(false);
      Thread.currentThread().interrupt();
      throw new CancellationException("KZG call interrupted");
    } catch (ExecutionException e) {
      if (e.getCause() instanceof RuntimeException) throw (RuntimeException) e.getCause();
      if (e.getCause() instanceof Error) throw (Error) e.getCause();
      throw new IllegalStateException(e.getCause());
    }
  }

  private <T> T guarded(Supplier<T> nativeCall) {
    lifecycle.readLock().lock();
    try {
      if (!open) throw new IllegalStateException("The KZG library is closed");
      return super.call(nativeCall);
    } finally {
      lifecycle.readLock().unlock();
    }
  }

  @Override
  public void close() {
    lifecycle.writeLock().lock();
    try {
      if (!open) return;
      open = false;
      CKZG4844JNI.freeTrustedSetup();
    } finally {
      lifecycle.writeLock().unlock();
    }
    pool.shutdown();
  }
}
