/*
 * compare-clever: in-process cross-EVM benchmark runner for cleverlang/clever-evm.
 *
 * Speaks the same CLI and one-line JSON result protocol as the other runners in
 * bench/compare/runners (see bench/compare/run.mjs::runSingle):
 *
 *   compare-clever --workload W.json --engine clever|clever-jit --mode warm|cold|jit|init
 *                  --warmup N --min-samples N --max-samples N --target-ms M
 *
 * The interpreter build links clever-evm's committed drop-in C (dist/clever_evm.c).
 * The JIT build (-DCLEVER_EVM_JIT, Apple Silicon only) links the same C after
 * jit/integrate.py, plus the ARM64 Tier-2 compiler emitted by the pinned CleverLang
 * compiler and clever-evm's jit/ host. See bench/compare/build-all.sh.
 *
 * Timing:
 *   warm  transact + rollback against prestate tables loaded once (the engine's journal
 *         restores the exact prestate; tier-1 schedules and JIT images stay cached).
 *   jit   same as warm, with the native JIT admitted on first visit
 *         (CLEVER_JIT_THRESHOLD=1 unless the caller set it).
 *   cold  every sample starts from an empty code store over the same loaded state: each
 *         account's code is re-added (JUMPDEST analysis + code hash), so no bitmap or
 *         tier-1 schedule survives between samples. The re-add (code hashing included)
 *         is timed, since clever-evm has no analysis step separate from loading code.
 *   init  workspace allocation + empty table initialisation.
 *
 * Hardforks: clever-evm implements Cancun (fork 0) and Prague (fork 1) only. OSAKA
 * workloads execute under Prague rules and the result carries
 * "executed_hardfork":"PRAGUE". The harness' 0-tolerance gas/output gate still
 * disqualifies any workload whose result depends on an Osaka-only rule (CLZ,
 * EIP-7883 MODEXP pricing, P256VERIFY, ...).
 */
#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif

#include "clever_evm.h"

#include <errno.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef CLEVER_EVM_JIT
#include "jit_internal.h"
#endif

/* ------------------------------------------------------------------------- */
/* Fatal errors: the runner never fabricates a result.                        */

static const char *g_engine = "clever";
static const char *g_mode = "warm";
static const char *g_name = "";
static const char *g_fork = "";

static void json_str(FILE *f, const char *s) {
  fputc('"', f);
  for (; *s; s++) {
    unsigned char c = (unsigned char)*s;
    if (c == '"' || c == '\\') fprintf(f, "\\%c", c);
    else if (c < 0x20) fprintf(f, "\\u%04x", c);
    else fputc(c, f);
  }
  fputc('"', f);
}

/* An execution failure of the engine (reported as a result, exit 0, like the other runners). */
static void emit_failure(uint64_t gas_used, const char *fmt, ...) {
  char reason[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(reason, sizeof reason, fmt, ap);
  va_end(ap);
  printf("{\"engine\":");
  json_str(stdout, g_engine);
  printf(",\"workload\":");
  json_str(stdout, g_name);
  printf(",\"mode\":");
  json_str(stdout, g_mode);
  printf(",\"status\":\"failed\",\"hardfork\":");
  json_str(stdout, g_fork);
  printf(",\"success\":false,\"gas_used\":%" PRIu64 ",\"reason\":", gas_used);
  json_str(stdout, reason);
  printf("}\n");
  exit(0);
}

/* A harness/input error (exit 1, message on stderr). */
static void die(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "compare-clever: ");
  vfprintf(stderr, fmt, ap);
  fprintf(stderr, "\n");
  va_end(ap);
  exit(1);
}

static void *xmalloc(size_t n) {
  void *p = malloc(n ? n : 1);
  if (!p) die("out of memory (%zu bytes)", n);
  return p;
}

static void *xcalloc(size_t n, size_t sz) {
  void *p = calloc(n ? n : 1, sz ? sz : 1);
  if (!p) die("out of memory (%zu x %zu bytes)", n, sz);
  return p;
}

/* ------------------------------------------------------------------------- */
/* Minimal JSON reader for the workload schema (objects, arrays, strings,     */
/* integers, true/false/null). Strings in the workloads contain no escapes    */
/* other than the standard ones, which are decoded.                           */

typedef enum { J_NULL, J_BOOL, J_NUM, J_STR, J_ARR, J_OBJ } JKind;

typedef struct JVal {
  JKind kind;
  bool b;
  uint64_t num;
  char *str;
  size_t len;
  struct JVal *items; /* array elements or object values */
  char **keys;        /* object keys */
  size_t count;
} JVal;

typedef struct {
  const char *p;
  const char *end;
} JParser;

static void jskip(JParser *jp) {
  while (jp->p < jp->end && (*jp->p == ' ' || *jp->p == '\n' || *jp->p == '\r' || *jp->p == '\t')) jp->p++;
}

static void jparse(JParser *jp, JVal *out, int depth);

static char *jstring(JParser *jp, size_t *len_out) {
  if (jp->p >= jp->end || *jp->p != '"') die("workload JSON: expected string");
  jp->p++;
  const char *start = jp->p;
  size_t cap = 0;
  while (jp->p < jp->end && *jp->p != '"') {
    if (*jp->p == '\\') jp->p++;
    jp->p++;
    cap++;
  }
  if (jp->p >= jp->end) die("workload JSON: unterminated string");
  char *s = xmalloc(cap + 1);
  size_t n = 0;
  for (const char *q = start; q < jp->p; q++) {
    if (*q != '\\') {
      s[n++] = *q;
      continue;
    }
    q++;
    switch (*q) {
      case '"': s[n++] = '"'; break;
      case '\\': s[n++] = '\\'; break;
      case '/': s[n++] = '/'; break;
      case 'b': s[n++] = '\b'; break;
      case 'f': s[n++] = '\f'; break;
      case 'n': s[n++] = '\n'; break;
      case 'r': s[n++] = '\r'; break;
      case 't': s[n++] = '\t'; break;
      case 'u': {
        if (jp->end - q < 5) die("workload JSON: short \\u escape");
        char hex[5] = {q[1], q[2], q[3], q[4], 0};
        char *e;
        unsigned long cp = strtoul(hex, &e, 16);
        if (*e || cp > 0x7f) die("workload JSON: unsupported \\u escape %s", hex);
        s[n++] = (char)cp;
        q += 4;
        break;
      }
      default: die("workload JSON: bad escape");
    }
  }
  s[n] = 0;
  jp->p++;
  *len_out = n;
  return s;
}

static void jparse(JParser *jp, JVal *out, int depth) {
  if (depth > 64) die("workload JSON: nesting too deep");
  memset(out, 0, sizeof *out);
  jskip(jp);
  if (jp->p >= jp->end) die("workload JSON: unexpected end");
  char c = *jp->p;
  if (c == '{' || c == '[') {
    bool obj = c == '{';
    out->kind = obj ? J_OBJ : J_ARR;
    jp->p++;
    size_t cap = 8;
    out->items = xcalloc(cap, sizeof(JVal));
    if (obj) out->keys = xcalloc(cap, sizeof(char *));
    jskip(jp);
    if (jp->p < jp->end && *jp->p == (obj ? '}' : ']')) {
      jp->p++;
      return;
    }
    for (;;) {
      if (out->count == cap) {
        cap *= 2;
        out->items = realloc(out->items, cap * sizeof(JVal));
        if (!out->items) die("out of memory");
        if (obj) {
          out->keys = realloc(out->keys, cap * sizeof(char *));
          if (!out->keys) die("out of memory");
        }
      }
      jskip(jp);
      if (obj) {
        size_t kl;
        out->keys[out->count] = jstring(jp, &kl);
        jskip(jp);
        if (jp->p >= jp->end || *jp->p != ':') die("workload JSON: expected ':'");
        jp->p++;
      }
      jparse(jp, &out->items[out->count], depth + 1);
      out->count++;
      jskip(jp);
      if (jp->p < jp->end && *jp->p == ',') {
        jp->p++;
        continue;
      }
      if (jp->p < jp->end && *jp->p == (obj ? '}' : ']')) {
        jp->p++;
        return;
      }
      die("workload JSON: expected ',' or closing bracket");
    }
  }
  if (c == '"') {
    out->kind = J_STR;
    out->str = jstring(jp, &out->len);
    return;
  }
  if (c == 't' && jp->end - jp->p >= 4 && !memcmp(jp->p, "true", 4)) {
    out->kind = J_BOOL;
    out->b = true;
    jp->p += 4;
    return;
  }
  if (c == 'f' && jp->end - jp->p >= 5 && !memcmp(jp->p, "false", 5)) {
    out->kind = J_BOOL;
    jp->p += 5;
    return;
  }
  if (c == 'n' && jp->end - jp->p >= 4 && !memcmp(jp->p, "null", 4)) {
    out->kind = J_NULL;
    jp->p += 4;
    return;
  }
  if (c >= '0' && c <= '9') {
    uint64_t v = 0;
    while (jp->p < jp->end && *jp->p >= '0' && *jp->p <= '9') {
      uint64_t d = (uint64_t)(*jp->p - '0');
      if (v > (UINT64_MAX - d) / 10) die("workload JSON: integer overflow");
      v = v * 10 + d;
      jp->p++;
    }
    if (jp->p < jp->end && (*jp->p == '.' || *jp->p == 'e' || *jp->p == 'E')) die("workload JSON: non-integer number");
    out->kind = J_NUM;
    out->num = v;
    return;
  }
  die("workload JSON: unexpected character '%c'", c);
}

static const JVal *jget(const JVal *obj, const char *key) {
  if (obj->kind != J_OBJ) die("workload JSON: expected object for key %s", key);
  for (size_t i = 0; i < obj->count; i++)
    if (!strcmp(obj->keys[i], key)) return &obj->items[i];
  die("workload JSON: missing key %s", key);
  return NULL;
}

static const char *jstr(const JVal *obj, const char *key) {
  const JVal *v = jget(obj, key);
  if (v->kind != J_STR) die("workload JSON: %s is not a string", key);
  return v->str;
}

static uint64_t jnum(const JVal *obj, const char *key) {
  const JVal *v = jget(obj, key);
  if (v->kind != J_NUM) die("workload JSON: %s is not an integer", key);
  return v->num;
}

static const JVal *jarr(const JVal *obj, const char *key) {
  const JVal *v = jget(obj, key);
  if (v->kind != J_ARR) die("workload JSON: %s is not an array", key);
  return v;
}

/* ------------------------------------------------------------------------- */
/* Hex helpers. Words are clever-evm's 4 x u64 little-endian limbs.           */

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static const char *strip0x(const char *s) {
  return (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) ? s + 2 : s;
}

static void parse_word(const char *s, uint64_t w[4]) {
  const char *h = strip0x(s);
  size_t n = strlen(h);
  if (n > 64) die("hex word longer than 256 bits: %s", s);
  w[0] = w[1] = w[2] = w[3] = 0;
  for (size_t i = 0; i < n; i++) {
    int d = hexval(h[i]);
    if (d < 0) die("invalid hex word: %s", s);
    w[3] = (w[3] << 4) | (w[2] >> 60);
    w[2] = (w[2] << 4) | (w[1] >> 60);
    w[1] = (w[1] << 4) | (w[0] >> 60);
    w[0] = (w[0] << 4) | (uint64_t)d;
  }
}

static uint64_t parse_u64_hex(const char *s) {
  uint64_t w[4];
  parse_word(s, w);
  if (w[1] | w[2] | w[3]) die("value does not fit in 64 bits: %s", s);
  return w[0];
}

static uint8_t *parse_bytes(const char *s, size_t *len_out) {
  const char *h = strip0x(s);
  size_t n = strlen(h);
  if (n % 2) die("odd-length hex bytes");
  uint8_t *b = xmalloc(n / 2);
  for (size_t i = 0; i < n; i += 2) {
    int hi = hexval(h[i]), lo = hexval(h[i + 1]);
    if (hi < 0 || lo < 0) die("invalid hex bytes");
    b[i / 2] = (uint8_t)(hi << 4 | lo);
  }
  *len_out = n / 2;
  return b;
}

/* ------------------------------------------------------------------------- */
/* Workload model.                                                            */

typedef struct {
  uint64_t addr[4];
  uint64_t balance[4];
  uint64_t nonce;
  uint8_t *code;
  size_t code_len;
  uint64_t (*slots)[2][4];
  size_t nslots;
} Account;

typedef struct {
  Account *accounts;
  size_t naccounts;
  size_t nslots;
  uint64_t tx[32];
  uint8_t *cdata;
  size_t cdata_len;
  uint64_t env[4 * 64];
  uint64_t gas_limit;
  uint64_t fork;
  const char *executed_fork;
  size_t target_code_len;
} Workload;

/* ------------------------------------------------------------------------- */
/* clever-evm workspaces. Every buffer is host-owned (the engine never        */
/* allocates). Sizes start from clever-evm's own bench/c/txbench.c and grow   */
/* by 4x when the engine reports a host status (a workspace too small).       */

enum { CT_HDR_WORDS = 8, CT_ENT_WORDS = 8, T_ENT_WORDS = 16, T_HDR_WORDS = 8 };

typedef struct {
  uint64_t scale; /* growth factor applied to every workspace */
  uint64_t *at, *st, *tt, *ct, *ja, *jr, *fs, *ss, *logs, *bh, *out, *al;
  uint8_t *ca, *mem, *inb, *rd, *ldata;
  uint64_t atw, stw, ttw, ctw, jaw, jrw, fsw, ssw, logw, bhw;
  uint64_t cab, memb, inbb, rdb, ldb;
  uint64_t stk[4096];
  uint64_t ct0[CT_HDR_WORDS];
} Space;

static uint64_t pow2_at_least(uint64_t need, uint64_t floor) {
  uint64_t cap = floor;
  while (cap < need) {
    if (cap > (UINT64_MAX >> 2)) die("workspace size overflow");
    cap <<= 1;
  }
  return cap;
}

static void space_free(Space *s) {
  free(s->at); free(s->st); free(s->tt); free(s->ct); free(s->ja); free(s->jr); free(s->fs);
  free(s->ss); free(s->logs); free(s->bh); free(s->out); free(s->al);
  free(s->ca); free(s->mem); free(s->inb); free(s->rd); free(s->ldata);
}

static void space_alloc(Space *s, const Workload *w, uint64_t scale) {
  memset(s, 0, sizeof *s);
  s->scale = scale;
  /* Open-addressing tables at most half full for the prestate plus what the gas can add
   * (a cold slot or account costs at least 2100 gas, a transient slot 100), capped like
   * txbench.c and grown on a host status. */
  uint64_t items = w->naccounts + w->nslots;
  uint64_t gas_items = w->gas_limit / 2100;
  uint64_t cap = pow2_at_least(2 * items + 64, 64);
  uint64_t gas_cap = pow2_at_least(2 * (items + gas_items), 64);
  if (gas_cap > 8192) gas_cap = 8192;
  if (cap < gas_cap) cap = gas_cap;
  uint64_t tcap = pow2_at_least(2 * (w->gas_limit / 100), 64);
  if (tcap > 8192) tcap = 8192;
  cap *= scale;
  tcap *= scale;
  s->atw = T_HDR_WORDS + T_ENT_WORDS * cap;
  s->stw = T_HDR_WORDS + T_ENT_WORDS * cap;
  s->ttw = T_HDR_WORDS + T_ENT_WORDS * tcap;
  uint64_t code_bytes = 0;
  for (size_t i = 0; i < w->naccounts; i++) code_bytes += w->accounts[i].code_len + 33;
  /* Code entries: the prestate plus what the gas can create (a CREATE costs 32000). */
  s->ctw = CT_HDR_WORDS + CT_ENT_WORDS * pow2_at_least(2 * (w->naccounts + w->gas_limit / 32000), 64) * scale;
  s->cab = ((uint64_t)1 << 22) * scale + code_bytes;
  s->jaw = ((uint64_t)1 << 17) * scale + code_bytes / 64 + w->naccounts;
  s->jrw = ((uint64_t)1 << 22) * scale;
  s->fsw = 48 * 1030;
  s->ssw = ((uint64_t)1 << 22) * scale;
  s->memb = ((uint64_t)1 << 26) * scale;
  s->inbb = ((uint64_t)1 << 24) * scale + w->cdata_len;
  s->rdb = ((uint64_t)1 << 24) * scale;
  s->logw = 24 * ((uint64_t)1 << 16) * scale;
  s->ldb = ((uint64_t)1 << 22) * scale;
  s->bhw = 4 * 256;
  s->at = xmalloc(s->atw * 8);
  s->st = xmalloc(s->stw * 8);
  s->tt = xmalloc(s->ttw * 8);
  s->ct = xmalloc(s->ctw * 8);
  s->ja = xmalloc(s->jaw * 8);
  s->jr = xmalloc(s->jrw * 8);
  s->fs = xmalloc(s->fsw * 8);
  s->ss = xmalloc(s->ssw * 8);
  s->logs = xmalloc(s->logw * 8);
  s->bh = xcalloc(s->bhw, 8); /* BLOCKHASH of every previous block reads as zero */
  s->out = xcalloc(16, 8);
  s->al = xcalloc(1, 8);
  s->ca = xmalloc(s->cab);
  s->mem = xmalloc(s->memb);
  s->inb = xmalloc(s->inbb);
  s->rd = xmalloc(s->rdb);
  s->ldata = xmalloc(s->ldb);
}

static void space_init_tables(Space *s) {
  if (!clever_evm_table_init(s->at, s->atw) || !clever_evm_table_init(s->st, s->stw) ||
      !clever_evm_table_init(s->tt, s->ttw))
    die("clever_evm_table_init rejected a table");
  if (!clever_evm_code_init(s->ct, s->ctw)) die("clever_evm_code_init rejected a %" PRIu64 "-word code table", s->ctw);
}

/* Loads the prestate. Returns false when a table or store is full (the caller grows). */
static bool space_load(Space *s, const Workload *w) {
  space_init_tables(s);
  for (size_t i = 0; i < w->naccounts; i++) {
    const Account *a = &w->accounts[i];
    if (!clever_evm_account_put(s->at, s->atw, s->ct, s->ctw, s->ca, s->cab, s->ja, s->jaw, a->addr, 4, a->balance, 4,
                                a->nonce, a->code, a->code_len))
      return false;
    for (size_t k = 0; k < a->nslots; k++)
      if (!clever_evm_storage_put(s->at, s->atw, s->st, s->stw, a->addr, 4, a->slots[k][0], 4, a->slots[k][1], 4))
        return false;
  }
  memcpy(s->ct0, s->ct, sizeof s->ct0);
  return true;
}

/* Cold start over the same loaded state: an empty code store (no JUMPDEST bitmaps, no
 * tier-1 schedules), then every account's code re-added, which re-runs analysis and code
 * hashing. Account and storage tables were restored by the preceding rollback; re-putting
 * an account rewrites its flags, balance, nonce and code id in place. */
static bool space_reload_code(Space *s, const Workload *w) {
  if (!clever_evm_code_init(s->ct, s->ctw)) return false;
  for (size_t i = 0; i < w->naccounts; i++) {
    const Account *a = &w->accounts[i];
    if (!clever_evm_account_put(s->at, s->atw, s->ct, s->ctw, s->ca, s->cab, s->ja, s->jaw, a->addr, 4, a->balance, 4,
                                a->nonce, a->code, a->code_len))
      return false;
  }
  memcpy(s->ct0, s->ct, sizeof s->ct0);
  return true;
}

/* ------------------------------------------------------------------------- */
/* JIT instrumentation: jit_cache.c is compiled with                          */
/* -Dclever_jit_image_build=compare_clever_jit_image_build, so every native   */
/* compilation passes through here (clever-evm sources stay unmodified).      */

#ifdef CLEVER_EVM_JIT
static uint64_t g_jit_compiles, g_jit_failures, g_jit_compile_ns_first, g_jit_compile_ns_total;
static uint64_t now_ns(void);

uint64_t compare_clever_jit_image_build(CleverJitProgram *program, const uint8_t *table, uint32_t *patches) {
  uint64_t t0 = now_ns();
  uint64_t result = clever_jit_image_build(program, table, patches);
  uint64_t dt = now_ns() - t0;
  if (!result) {
    g_jit_failures++;
    return result;
  }
  if (!g_jit_compiles) g_jit_compile_ns_first = dt;
  g_jit_compiles++;
  g_jit_compile_ns_total += dt;
  return result;
}
#endif

/* ------------------------------------------------------------------------- */

static uint64_t now_ns(void) {
#if defined(__APPLE__)
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
#endif
}

typedef struct {
  uint64_t result; /* TX_* */
  uint64_t status; /* ST_* */
  uint64_t gas;
  uint64_t out_len;
} TxOut;

static TxOut transact(Space *s, Workload *w) {
  clever_evm_transact(w->fork, w->tx, 32, w->cdata, w->cdata_len, s->al, 0, s->al, 0, w->env, 4 * 64, s->bh, s->bhw,
                      s->at, s->atw, s->st, s->stw, s->tt, s->ttw, s->ct, s->ctw, s->ca, s->cab, s->ja, s->jaw, s->jr,
                      s->jrw, s->fs, s->fsw, s->ss, s->ssw, s->stk, s->mem, s->memb, s->inb, s->inbb, s->rd, s->rdb,
                      s->logs, s->logw, s->ldata, s->ldb, s->out, 16);
  TxOut o = {s->out[0], s->out[1], s->out[2], s->out[4]};
  return o;
}

static void rollback(Space *s) {
  clever_evm_rollback(s->at, s->atw, s->st, s->stw, s->tt, s->ttw, s->jr, s->jrw);
  memcpy(s->ct, s->ct0, sizeof s->ct0);
}

enum { TX_OK = 0, TX_HOST = 64, ST_STOP = 0, ST_RETURN = 1, ST_REVERT = 2 };

static const char *tx_name(uint64_t r) {
  switch (r) {
    case 1: return "intrinsic gas or floor";
    case 2: return "nonce";
    case 3: return "insufficient funds";
    case 4: return "fee caps";
    case 5: return "sender has code";
    case 6: return "init code size";
    case 7: return "block gas";
    case 8: return "blob rules";
    case 9: return "set-code rules";
    case 64: return "host";
    default: return "unknown";
  }
}

static int cmp_u64(const void *a, const void *b) {
  uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
  return x < y ? -1 : x > y;
}

static void emit_success(const Workload *w, uint64_t gas, const uint8_t *output, uint64_t out_len, bool jit_compiled,
                         double compile_ns, bool have_compile, size_t warmup_runs, uint64_t *samples, size_t n) {
  uint64_t *sorted = xmalloc(n * sizeof *sorted);
  memcpy(sorted, samples, n * sizeof *sorted);
  qsort(sorted, n, sizeof *sorted, cmp_u64);
  double median = (n % 2) ? (double)sorted[n / 2] : ((double)sorted[n / 2 - 1] + (double)sorted[n / 2]) / 2.0;
  long double sum = 0;
  for (size_t i = 0; i < n; i++) sum += sorted[i];
  double mean = (double)(sum / n);
  double p25 = (double)sorted[n / 4];
  double p75 = (double)sorted[(n * 3) / 4];
  size_t p95_idx = ((n * 95 + 99) / 100) - 1;
  if (p95_idx > n - 1) p95_idx = n - 1;
  double mgas = median > 0 ? ((double)gas * 1000.0) / median : 0.0;

  printf("{\"engine\":");
  json_str(stdout, g_engine);
  printf(",\"workload\":");
  json_str(stdout, g_name);
  printf(",\"mode\":");
  json_str(stdout, g_mode);
  printf(",\"status\":\"ok\",\"hardfork\":");
  json_str(stdout, g_fork);
  printf(",\"executed_hardfork\":");
  json_str(stdout, w ? w->executed_fork : g_fork);
  printf(",\"success\":true,\"gas_used\":%" PRIu64 ",\"output_hex\":\"0x", gas);
  for (uint64_t i = 0; i < out_len; i++) printf("%02x", output[i]);
  printf("\",\"jit_compiled\":%s,\"compile_ns\":", jit_compiled ? "true" : "false");
  if (have_compile) printf("%.2f", compile_ns);
  else printf("null");
  printf(",\"warmup_runs\":%zu,\"sample_count\":%zu,\"median_ns\":%.2f,\"mean_ns\":%.2f,\"min_ns\":%.2f,"
         "\"max_ns\":%.2f,\"p25_ns\":%.2f,\"p75_ns\":%.2f,\"iqr_ns\":%.2f,\"p95_ns\":%.2f,\"mgas_per_sec\":%.2f,"
         "\"samples_ns\":[",
         warmup_runs, n, median, mean, (double)sorted[0], (double)sorted[n - 1], p25, p75, p75 - p25,
         (double)sorted[p95_idx], mgas);
  for (size_t i = 0; i < n; i++) printf(i ? ",%" PRIu64 : "%" PRIu64, samples[i]);
  printf("]}\n");
  free(sorted);
}

static Workload load_workload(const JVal *root) {
  Workload w;
  memset(&w, 0, sizeof w);
  const JVal *accts = jarr(root, "accounts");
  w.naccounts = accts->count;
  w.accounts = xcalloc(w.naccounts, sizeof(Account));
  for (size_t i = 0; i < accts->count; i++) {
    const JVal *a = &accts->items[i];
    Account *A = &w.accounts[i];
    parse_word(jstr(a, "address"), A->addr);
    if (A->addr[2] >> 32 || A->addr[3]) die("account address longer than 20 bytes");
    parse_word(jstr(a, "balance"), A->balance);
    A->nonce = jnum(a, "nonce");
    A->code = parse_bytes(jstr(a, "code"), &A->code_len);
    const JVal *storage = jarr(a, "storage");
    A->nslots = storage->count;
    A->slots = xcalloc(A->nslots ? A->nslots : 1, sizeof *A->slots);
    for (size_t k = 0; k < storage->count; k++) {
      const JVal *kv = &storage->items[k];
      if (kv->kind != J_ARR || kv->count != 2 || kv->items[0].kind != J_STR || kv->items[1].kind != J_STR)
        die("storage entry must be [key, value]");
      parse_word(kv->items[0].str, A->slots[k][0]);
      parse_word(kv->items[1].str, A->slots[k][1]);
    }
    w.nslots += A->nslots;
  }

  /* Block environment: ENV_* words of src/vm/interp.clvr. ADDRESS, CALLER, CALLVALUE and
   * ORIGIN are written by the engine; GASPRICE is computed from the transaction. */
  const JVal *b = jget(root, "block");
  uint64_t word[4];
  parse_word(jstr(b, "coinbase"), word);
  memcpy(w.env + 4 * 5, word, 32);
  parse_word(jstr(b, "timestamp"), word);
  memcpy(w.env + 4 * 6, word, 32);
  parse_word(jstr(b, "number"), word);
  memcpy(w.env + 4 * 7, word, 32);
  parse_word(jstr(b, "prevrandao"), word);
  memcpy(w.env + 4 * 8, word, 32);
  parse_word(jstr(b, "gas_limit"), word);
  memcpy(w.env + 4 * 9, word, 32);
  parse_word(jstr(b, "chain_id"), word);
  memcpy(w.env + 4 * 10, word, 32);
  parse_word(jstr(b, "basefee"), word);
  memcpy(w.env + 4 * 11, word, 32);
  w.env[4 * 12] = 1; /* BLOBBASEFEE: the minimum, as the evmone/revm runners use */

  /* Transaction: a legacy (type 0) call. Layout per src/vm/world.clvr::evmTransact. */
  const JVal *t = jget(root, "tx");
  if (jarr(t, "access_list")->count) emit_failure(0, "access lists are not encoded by this runner");
  const char *to = jstr(t, "to");
  if (!strip0x(to)[0]) emit_failure(0, "contract-creation transactions are not encoded by this runner");
  w.gas_limit = parse_u64_hex(jstr(t, "gas_limit"));
  w.tx[0] = 0;
  w.tx[1] = w.gas_limit;
  w.tx[2] = 0;
  w.tx[3] = jnum(t, "nonce");
  parse_word(jstr(t, "caller"), w.tx + 4);
  parse_word(to, w.tx + 8);
  parse_word(jstr(t, "value"), w.tx + 12);
  parse_word(jstr(t, "gas_price"), w.tx + 16);
  w.tx[30] = 0; /* bit 0 clear: the nonce is checked */
  w.cdata = parse_bytes(jstr(t, "input"), &w.cdata_len);

  for (size_t i = 0; i < w.naccounts; i++)
    if (!memcmp(w.accounts[i].addr, w.tx + 8, 32)) w.target_code_len = w.accounts[i].code_len;
  return w;
}

int main(int argc, char **argv) {
  const char *workload_path = NULL;
  size_t warmup = 20, min_samples = 15, max_samples = 200;
  uint64_t target_ms = 1500;
  for (int i = 1; i < argc; i++) {
    const char *a = argv[i];
    if (i + 1 >= argc) die("missing value for %s", a);
    const char *v = argv[++i];
    char *end;
    errno = 0;
    if (!strcmp(a, "--workload")) workload_path = v;
    else if (!strcmp(a, "--engine")) g_engine = v;
    else if (!strcmp(a, "--mode")) g_mode = v;
    else {
      unsigned long long n = strtoull(v, &end, 10);
      if (*end || errno || !*v) die("invalid number for %s: %s", a, v);
      if (!strcmp(a, "--warmup")) warmup = (size_t)n;
      else if (!strcmp(a, "--min-samples")) min_samples = (size_t)n;
      else if (!strcmp(a, "--max-samples")) max_samples = (size_t)n;
      else if (!strcmp(a, "--target-ms")) target_ms = n;
      else die("unknown arg: %s", a);
    }
  }
  if (!workload_path) die("--workload required");
  if (min_samples == 0 || max_samples < min_samples) die("need 0 < --min-samples <= --max-samples");
#ifdef CLEVER_EVM_JIT
  const char *expected_engine = "clever-jit";
#else
  const char *expected_engine = "clever";
#endif
  if (strcmp(g_engine, expected_engine)) die("this binary runs --engine %s, not %s", expected_engine, g_engine);
  bool is_cold = !strcmp(g_mode, "cold"), is_init = !strcmp(g_mode, "init"), is_jit = !strcmp(g_mode, "jit");
  if (!is_cold && !is_init && !is_jit && strcmp(g_mode, "warm")) die("unknown mode: %s", g_mode);
#ifdef CLEVER_EVM_JIT
  if (!is_jit) die("the JIT build only runs --mode jit");
  /* Admit on first visit, as clever-evm's own JIT benchmark does; never override the caller. */
  if (setenv("CLEVER_JIT_THRESHOLD", "1", 0)) die("setenv failed");
#else
  if (is_jit) die("the interpreter build does not run --mode jit");
#endif

  FILE *f = fopen(workload_path, "rb");
  if (!f) die("cannot open %s", workload_path);
  if (fseek(f, 0, SEEK_END)) die("cannot seek %s", workload_path);
  long flen = ftell(f);
  if (flen < 0 || fseek(f, 0, SEEK_SET)) die("cannot size %s", workload_path);
  char *text = xmalloc((size_t)flen);
  if (fread(text, 1, (size_t)flen, f) != (size_t)flen) die("cannot read %s", workload_path);
  fclose(f);
  JParser jp = {text, text + flen};
  JVal root;
  jparse(&jp, &root, 0);
  g_name = jstr(&root, "name");
  g_fork = jstr(&root, "hardfork");

  uint64_t fork;
  const char *executed;
  if (!strcmp(g_fork, "CANCUN")) fork = 0, executed = "CANCUN";
  else if (!strcmp(g_fork, "PRAGUE")) fork = 1, executed = "PRAGUE";
  else if (!strcmp(g_fork, "OSAKA")) fork = 1, executed = "PRAGUE";
  else {
    printf("{\"engine\":");
    json_str(stdout, g_engine);
    printf(",\"workload\":");
    json_str(stdout, g_name);
    printf(",\"mode\":");
    json_str(stdout, g_mode);
    printf(",\"status\":\"unsupported_hardfork\",\"hardfork\":");
    json_str(stdout, g_fork);
    printf(",\"success\":false,\"gas_used\":0,\"reason\":\"clever-evm implements CANCUN and PRAGUE only\"}\n");
    return 0;
  }

  if (is_init) {
    Workload empty;
    memset(&empty, 0, sizeof empty);
    empty.executed_fork = executed;
    size_t w_runs = warmup < 20 ? warmup : 20;
    for (size_t i = 0; i < w_runs; i++) {
      Space s;
      space_alloc(&s, &empty, 1);
      space_init_tables(&s);
      space_free(&s);
    }
    uint64_t *samples = xmalloc(max_samples * sizeof *samples);
    size_t n = 0;
    uint64_t elapsed = 0, target = target_ms * UINT64_C(1000000);
    while (n < max_samples && !(n >= min_samples && elapsed >= target)) {
      uint64_t t0 = now_ns();
      Space s;
      space_alloc(&s, &empty, 1);
      space_init_tables(&s);
      uint64_t dt = now_ns() - t0;
      space_free(&s);
      samples[n++] = dt;
      elapsed += dt;
    }
    emit_success(&empty, 0, NULL, 0, false, 0, false, w_runs, samples, n);
    return 0;
  }

  Workload w = load_workload(&root);
  w.fork = fork;
  w.executed_fork = executed;

  /* Preflight: load and run once, growing every workspace on a host status (the engine's
   * documented contract: a host status says nothing about the EVM, retry with more room). */
  Space s;
  TxOut ref;
  uint64_t scale = 1;
  uint64_t preflight_ns = 0;
  for (;;) {
    space_alloc(&s, &w, scale);
    uint64_t t0 = now_ns();
    bool loaded = space_load(&s, &w);
    if (loaded) {
      ref = transact(&s, &w);
      preflight_ns = now_ns() - t0;
      if (ref.result != TX_HOST) break;
    }
    space_free(&s);
    if (scale >= 64) {
      emit_failure(0, loaded ? "host status %" PRIu64 " persists with 64x workspaces" : "prestate does not fit 64x tables",
                   loaded ? ref.status : 0);
    }
    scale *= 4;
  }
  if (ref.result != TX_OK) emit_failure(0, "transaction rejected: %s (TX %" PRIu64 ")", tx_name(ref.result), ref.result);
  if (ref.status > ST_RETURN)
    emit_failure(ref.gas, ref.status == ST_REVERT ? "execution reverted" : "exceptional halt (status %" PRIu64 ")",
                 ref.status);
  uint8_t *ref_out = xmalloc(ref.out_len);
  memcpy(ref_out, s.rd, ref.out_len);
  rollback(&s);

  size_t budget_warmup = warmup;
  if (preflight_ns > 0) {
    uint64_t cap = UINT64_C(500000000) / preflight_ns;
    if (cap < 2) cap = 2;
    if (budget_warmup > cap) budget_warmup = (size_t)cap;
  }

  /* One sample. Every sample must reproduce the preflight's status, gas and output. */
#define RUN_SAMPLE(dt_out, what)                                                                          \
  do {                                                                                                    \
    uint64_t t0_ = now_ns();                                                                              \
    if (is_cold && !space_reload_code(&s, &w)) emit_failure(0, what ": code store reload failed");          \
    TxOut o_ = transact(&s, &w);                                                                          \
    rollback(&s);                                                                                         \
    (dt_out) = now_ns() - t0_;                                                                            \
    if (o_.result != ref.result || o_.status != ref.status || o_.gas != ref.gas || o_.out_len != ref.out_len || \
        memcmp(s.rd, ref_out, ref.out_len))                                                               \
      emit_failure(o_.gas, what " non-determinism (gas %" PRIu64 " vs %" PRIu64 ")", o_.gas, ref.gas);    \
  } while (0)

  for (size_t i = 0; i < budget_warmup; i++) {
    uint64_t dt;
    RUN_SAMPLE(dt, "warmup");
    (void)dt;
  }

  uint64_t *samples = xmalloc(max_samples * sizeof *samples);
  size_t n = 0;
  uint64_t elapsed = 0, target = target_ms * UINT64_C(1000000);
  while (n < max_samples && !(n >= min_samples && elapsed >= target)) {
    uint64_t dt;
    RUN_SAMPLE(dt, "sample");
    samples[n++] = dt;
    elapsed += dt;
  }
#undef RUN_SAMPLE

  bool jit_compiled = false;
  bool have_compile = false;
  double compile_ns = 0;
#ifdef CLEVER_EVM_JIT
  /* Native when the target's code compiled and nothing failed to compile. Code larger
   * than the JIT's MAX_CODE is never admitted and runs on the interpreter. */
  jit_compiled = g_jit_compiles > 0 && g_jit_failures == 0 && w.target_code_len > 0 && w.target_code_len <= MAX_CODE;
  if (g_jit_compiles) {
    have_compile = true;
    compile_ns = (double)g_jit_compile_ns_total;
  }
#endif
  emit_success(&w, ref.gas, ref_out, ref.out_len, jit_compiled, compile_ns, have_compile, budget_warmup, samples, n);
  return 0;
}
