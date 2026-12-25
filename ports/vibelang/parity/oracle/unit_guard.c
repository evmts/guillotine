/* Runs one call of a baseline function so that a panic, a trap or a hang becomes an answer. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <unistd.h>

/* Which edges of the baseline one call took. The compiler calls these hooks at every edge. */
static uint8_t taken[1 << 20];
static uint32_t edges;
volatile int unit_watching;
/* The compiler also records stack depth, which nothing here reads. */
_Thread_local uintptr_t __sancov_lowest_stack;

void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
  for (uint32_t *g = start; g < stop; g++)
    if (*g == 0 && edges + 1 < sizeof taken) *g = ++edges;
}
void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
  if (unit_watching) taken[*guard] = 1;
}
/* A digest of the set, cleared for the next call. */
uint64_t unit_edges(void) {
  uint64_t h = 1469598103934665603u;
  for (uint32_t i = 1; i <= edges; i++)
    if (taken[i]) { h = (h ^ i) * 1099511628211u; taken[i] = 0; }
  return h;
}

static sigjmp_buf back;
static volatile sig_atomic_t inside;

static void on_signal(int number) {
  if (!inside) _exit(4);
  siglongjmp(back, number == SIGALRM ? 2 : 1);
}

/* Called by the Zig panic handler. Outside a guarded call a panic is the oracle's own fault. */
_Noreturn void unit_raise(void) {
  if (!inside) _exit(4);
  siglongjmp(back, 1);
}

/* The calls get random arguments, so none may reach a file, a process or the network. Everything
 * but memory, signals, the clock and the pipes that are already open answers EPERM from here on. */
static int confine(void) {
  static const int allowed[] = {SYS_read, SYS_write, SYS_exit, SYS_exit_group, SYS_mmap, SYS_munmap, SYS_mremap, SYS_madvise, SYS_mprotect, SYS_brk, SYS_rt_sigaction,
    SYS_rt_sigprocmask, SYS_rt_sigreturn, SYS_sigaltstack, SYS_setitimer, SYS_clock_gettime, SYS_futex, SYS_getrandom, SYS_getpid, SYS_gettid, SYS_tgkill};
  enum { N = sizeof allowed / sizeof *allowed };
  struct sock_filter code[N + 3];
  code[0] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr));
  for (int i = 0; i < N; i++) code[i + 1] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (unsigned)allowed[i], (unsigned char)(N - i), 0);
  code[N + 1] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM);
  code[N + 2] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  struct sock_fprog program = {.len = N + 3, .filter = code};
  return prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) == 0;
}

int unit_guard_init(void) {
  static char stack[1 << 16];
  stack_t alternate = {.ss_sp = stack, .ss_size = sizeof stack};
  struct sigaction action = {.sa_handler = on_signal, .sa_flags = SA_ONSTACK};
  if (sigaltstack(&alternate, NULL)) return 0;
  const int numbers[] = {SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP, SIGABRT, SIGALRM};
  for (size_t i = 0; i < sizeof numbers / sizeof *numbers; i++)
    if (sigaction(numbers[i], &action, NULL)) return 0;
  /* Random lengths may ask for any amount. Past this the allocator refuses, as the function expects. */
  const struct rlimit memory = {.rlim_cur = 2ull << 30, .rlim_max = 2ull << 30};
  return setrlimit(RLIMIT_DATA, &memory) == 0 && confine();
}

/* 0: returned, 1: panicked or trapped, 2: still running after two seconds. */
int unit_guard(void (*call)(void *), void *context) {
  const struct itimerval limit = {.it_value = {.tv_sec = 2}}, off = {0};
  int why = sigsetjmp(back, 1);
  if (why == 0) {
    inside = 1;
    setitimer(ITIMER_REAL, &limit, NULL);
    call(context);
  }
  setitimer(ITIMER_REAL, &off, NULL);
  inside = 0;
  unit_watching = 0;
  return why;
}
