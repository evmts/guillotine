/* Baseline oracle: answers adapter protocol v1 with the unmodified Zig Guillotine, through its C ABI
 * (src/evm_c_api.zig). It holds no EVM logic. Struct layouts mirror the `extern struct`s there; the
 * compile-time size checks below match the ones the Zig file pins.
 *
 *   u256.<op> a b [n]      run PUSH32 args, the opcode, MSTORE, RETURN on Osaka
 *   evm.call               fork gas value calldata code
 *   block.run              see README, "block.run words"
 *   bench <iters> <op> ... repeat the operation; answers "ok <ns> <result words>"
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct { uint8_t address[20]; const uint8_t (*topics)[32]; size_t topics_len; const uint8_t *data; size_t data_len; } LogEntry;
typedef struct { uint8_t address[20], slot[32]; } StorageAccess;
typedef struct {
  bool success; uint64_t gas_left; const uint8_t *output; size_t output_len; const char *error_message;
  const LogEntry *logs; size_t logs_len; const void *selfdestructs; size_t selfdestructs_len;
  const uint8_t (*accessed_addresses)[20]; size_t accessed_addresses_len; const StorageAccess *accessed_storage; size_t accessed_storage_len;
  uint8_t created_address[20]; bool has_created_address; const uint8_t *trace_json; size_t trace_json_len;
} EvmResult;
typedef struct { uint8_t caller[20], to[20], value[32]; const uint8_t *input; size_t input_len; uint64_t gas; uint8_t call_type; uint8_t salt[32]; } CallParams;
typedef struct { uint64_t number, timestamp, gas_limit; uint8_t coinbase[20]; uint64_t base_fee, chain_id, difficulty; uint8_t prev_randao[32]; } BlockInfo;
typedef struct {
  uint8_t tx_type, from[20], to[20]; bool has_to; uint64_t nonce; bool has_nonce; uint64_t gas_limit;
  uint8_t value[32], gas_price[32], max_fee_per_gas[32]; bool has_max_fee; uint8_t max_priority_fee_per_gas[32];
  const uint8_t *input; size_t input_len; bool disable_balance_check;
} TxParams;
typedef struct { uint8_t address[20]; const uint8_t (*keys)[32]; size_t keys_len; } AccessEntry;
typedef struct { uint64_t chain_id; uint8_t address[20]; uint64_t nonce; uint8_t y_parity, r[32], s[32]; } Authorization;
typedef struct { uint8_t address[20], balance[32]; uint64_t nonce; const uint8_t *code; size_t code_len; const uint8_t (*keys)[32], (*values)[32]; size_t slots; } AccountState;
typedef struct { const AccountState *accounts; size_t count; } StateDump;
_Static_assert(sizeof(StorageAccess) == 52, "StorageAccessRecord layout");
_Static_assert(sizeof(BlockInfo) == 104 && offsetof(BlockInfo, prev_randao) == 72, "BlockInfoFFI layout");
_Static_assert(sizeof(CallParams) == 136 && offsetof(CallParams, salt) == 97, "CallParams layout");
_Static_assert(sizeof(TxParams) == 232 && offsetof(TxParams, disable_balance_check) == 224, "TxParamsFFI layout");
_Static_assert(sizeof(EvmResult) == 144 && offsetof(EvmResult, trace_json_len) == 136, "EvmResult layout");
_Static_assert(sizeof(AccessEntry) == 40 && offsetof(AccessEntry, keys_len) == 32, "AccessListEntryFFI layout");
_Static_assert(sizeof(Authorization) == 112 && offsetof(Authorization, s) == 73, "AuthorizationFFI layout");

extern void guillotine_init(void);
extern void *guillotine_evm_create_with_fork(const BlockInfo *, uint8_t);
extern void guillotine_evm_destroy(void *);
extern bool guillotine_set_balance(void *, const uint8_t *, const uint8_t *);
extern bool guillotine_set_nonce(void *, const uint8_t *, uint64_t);
extern bool guillotine_set_code(void *, const uint8_t *, const uint8_t *, size_t);
extern bool guillotine_set_storage(void *, const uint8_t *, const uint8_t *, const uint8_t *);
extern bool guillotine_get_balance(void *, const uint8_t *, uint8_t *);
extern bool guillotine_get_nonce(void *, const uint8_t *, uint64_t *);
extern bool guillotine_get_code(void *, const uint8_t *, uint8_t **, size_t *);
extern void guillotine_free_code(uint8_t *, size_t);
extern bool guillotine_get_storage(void *, const uint8_t *, const uint8_t *, uint8_t *);
extern bool guillotine_set_blob_base_fee(void *, const uint8_t *);
extern bool guillotine_set_block_hashes(void *, const uint8_t (*)[32], size_t);
extern bool guillotine_set_blob_hashes(void *, const uint8_t (*)[32], size_t);
extern bool guillotine_set_max_fee_per_blob_gas(void *, const uint8_t *);
extern bool guillotine_set_access_list(void *, const AccessEntry *, size_t);
extern bool guillotine_set_authorization_list(void *, const Authorization *, size_t);
extern EvmResult *guillotine_simulate(void *, const CallParams *);
extern EvmResult *guillotine_execute_tx(void *, const TxParams *);
extern void guillotine_free_result(EvmResult *);
extern StateDump *guillotine_dump_state(void *);
extern void guillotine_free_state_dump(StateDump *);
extern const char *guillotine_get_last_error(void);

static void die(const char *what) {
  fprintf(stderr, "oracle: %s: %s\n", what, guillotine_get_last_error());
  exit(3);
}
#define NEED(call) do { if (!(call)) die(#call); } while (0)

/* Arena for one request; everything it holds dies with the request. */
typedef struct Chunk { struct Chunk *next; _Alignas(16) uint8_t mem[]; } Chunk;
static Chunk *arena;
static void *take(size_t n) {
  Chunk *c = calloc(1, sizeof(Chunk) + n + 1);
  if (!c) die("out of memory");
  c->next = arena;
  arena = c;
  return c->mem;
}
static void drop_arena(void) { while (arena) { Chunk *n = arena->next; free(arena); arena = n; } }

static char *cursor;
static const char *word(void) {
  if (!cursor || !*cursor) die("request ends early");
  char *w = cursor, *sp = strchr(cursor, ' ');
  if (sp) { *sp = 0; cursor = sp + 1; } else cursor = NULL;
  return w;
}
static int nibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  die("bad hex digit");
  return 0;
}
static uint64_t num(void) {
  const char *w = word();
  if (!*w || strlen(w) > 16) die("number too long");
  uint64_t v = 0;
  for (; *w; w++) v = v << 4 | (uint64_t)nibble(*w);
  return v;
}
typedef struct { uint8_t *p; size_t n; } Bytes;
static Bytes bytes(void) {
  const char *w = word();
  if (!strcmp(w, "-")) return (Bytes){take(1), 0};
  size_t n = strlen(w);
  if (n % 2) die("odd hex length");
  uint8_t *p = take(n / 2);
  for (size_t i = 0; i < n / 2; i++) p[i] = (uint8_t)(nibble(w[2 * i]) << 4 | nibble(w[2 * i + 1]));
  return (Bytes){p, n / 2};
}
static void fixed(uint8_t *out, size_t n) {
  Bytes b = bytes();
  if (b.n != n) die("wrong word length");
  memcpy(out, b.p, n);
}
static void put(const uint8_t *p, size_t n) {
  static const char hex[] = "0123456789abcdef";
  putchar(' ');
  if (!n) putchar('-');
  for (size_t i = 0; i < n; i++) { putchar(hex[p[i] >> 4]); putchar(hex[p[i] & 15]); }
}
static void put_num(uint64_t v) { printf(" %" PRIx64, v); }
static uint64_t now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}
static bool zero(const uint8_t *p, size_t n) { while (n) if (p[--n]) return false; return true; }

static const uint8_t CALLER[20] = {[19] = 0xca}, TARGET[20] = {[18] = 0x10, [19] = 0x01};

static void put_logs(const EvmResult *r) {
  put_num(r->logs_len);
  for (size_t i = 0; i < r->logs_len; i++) {
    put(r->logs[i].address, 20);
    put_num(r->logs[i].topics_len);
    for (size_t t = 0; t < r->logs[i].topics_len; t++) put(r->logs[i].topics[t], 32);
    put(r->logs[i].data, r->logs[i].data_len);
  }
}

static void *new_evm(uint64_t fork) {
  BlockInfo info = {.number = 1, .timestamp = 1, .gas_limit = 30000000, .chain_id = 1};
  void *vm = guillotine_evm_create_with_fork(&info, (uint8_t)fork);
  if (!vm) die("create");
  return vm;
}

/* `iters` equal calls on prepared state. Each is simulated, so none sees the state another one wrote. */
static void run_call(uint64_t iters, bool timed, uint64_t fork, uint64_t gas, const uint8_t *value, Bytes input, Bytes code, bool word_only) {
  void *vm = new_evm(fork);
  uint8_t rich[32] = {[8] = 1};
  NEED(guillotine_set_balance(vm, CALLER, rich));
  NEED(guillotine_set_code(vm, TARGET, code.p, code.n));
  CallParams p = {.input = input.p, .input_len = input.n, .gas = gas};
  memcpy(p.caller, CALLER, 20);
  memcpy(p.to, TARGET, 20);
  memcpy(p.value, value, 32);
  EvmResult *r = NULL;
  uint64_t start = now();
  for (uint64_t i = 0; i < iters; i++) {
    if (r) guillotine_free_result(r);
    r = guillotine_simulate(vm, &p);
    if (!r) die("call");
  }
  uint64_t ns = now() - start;
  printf("ok");
  if (timed) put_num(ns);
  if (word_only) {
    if (!r->success || r->output_len != 32) die("u256 program failed");
    put(r->output, 32);
  } else {
    put_num(r->success);
    put_num(gas - r->gas_left);
    put(r->output, r->output_len);
    put_logs(r);
  }
  guillotine_free_result(r);
  guillotine_evm_destroy(vm);
}

static void op_u256(uint64_t iters, bool timed, const char *name) {
  static const struct { const char *name; uint8_t op, arity; } T[] = {
    {"add",1,2},{"mul",2,2},{"sub",3,2},{"div",4,2},{"sdiv",5,2},{"mod",6,2},{"smod",7,2},{"addmod",8,3},{"mulmod",9,3},{"exp",10,2},{"signextend",11,2},
    {"lt",0x10,2},{"gt",0x11,2},{"slt",0x12,2},{"sgt",0x13,2},{"eq",0x14,2},{"iszero",0x15,1},{"and",0x16,2},{"or",0x17,2},{"xor",0x18,2},{"not",0x19,1},
    {"byte",0x1a,2},{"shl",0x1b,2},{"shr",0x1c,2},{"sar",0x1d,2},{"clz",0x1e,1}};
  size_t t = 0;
  while (t < sizeof T / sizeof *T && strcmp(T[t].name, name)) t++;
  if (t == sizeof T / sizeof *T) die("unknown u256 op");
  uint8_t code[128], args[3][32], none[32] = {0};
  size_t n = 0;
  for (int i = 0; i < T[t].arity; i++) fixed(args[i], 32);
  for (int i = T[t].arity - 1; i >= 0; i--) { code[n++] = 0x7f; memcpy(code + n, args[i], 32); n += 32; }
  const uint8_t tail[] = {T[t].op, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3};
  memcpy(code + n, tail, sizeof tail);
  run_call(iters, timed, 18, 1000000, none, (Bytes){none, 0}, (Bytes){code, n + sizeof tail}, true);
}

typedef struct { uint8_t addr[20], balance[32]; uint64_t nonce; Bytes code; uint64_t slots; uint8_t (*kv)[64]; } Account;
typedef struct { TxParams p; AccessEntry *al; uint64_t al_n; uint8_t (*blobs)[32]; uint64_t blobs_n; uint8_t blob_fee[32]; Authorization *auth; uint64_t auth_n; } Tx;

static int by_addr(const void *a, const void *b) { return memcmp(a, b, 20); }
static int by_access(const void *a, const void *b) { return memcmp(a, b, sizeof(StorageAccess)); }
static int by_key(const void *a, const void *b) { return memcmp(a, b, 32); }

/* Post-state, read back through the getters: every address and slot of the pre-state, of the dump and
 * of the access lists. The dump alone leaves out a contract that an internal CREATE made and that
 * nothing touched afterwards. */
static void put_state(void *vm, const Account *pre, uint64_t pre_n, EvmResult *const *res, uint64_t res_n) {
  StateDump *d = guillotine_dump_state(vm);
  if (!d) die("dump");
  size_t extra = 0, reads = 0;
  for (uint64_t i = 0; i < res_n; i++) if (res[i]) { extra += res[i]->accessed_addresses_len + 1; reads += res[i]->accessed_storage_len; }
  StorageAccess *read = take(reads * sizeof *read);
  uint8_t (*addrs)[20] = take((pre_n + d->count + extra) * 20);
  size_t n = 0, kept = 0;
  for (uint64_t i = 0; i < pre_n; i++) memcpy(addrs[n++], pre[i].addr, 20);
  for (size_t i = 0; i < d->count; i++) memcpy(addrs[n++], d->accounts[i].address, 20);
  for (uint64_t i = 0; i < res_n; i++) if (res[i]) {
    for (size_t k = 0; k < res[i]->accessed_addresses_len; k++) memcpy(addrs[n++], res[i]->accessed_addresses[k], 20);
    if (res[i]->has_created_address) memcpy(addrs[n++], res[i]->created_address, 20);
  }
  qsort(addrs, n, 20, by_addr);
  for (size_t i = 0; i < n; i++) if (!i || memcmp(addrs[i], addrs[i - 1], 20)) memmove(addrs[kept++], addrs[i], 20);
  struct { uint8_t balance[32]; uint64_t nonce; uint8_t *code; size_t code_n; } *a = take(kept * sizeof *a);
  size_t live = 0, m_read = 0;
  for (uint64_t i = 0; i < res_n; i++) if (res[i]) for (size_t k = 0; k < res[i]->accessed_storage_len; k++) read[m_read++] = res[i]->accessed_storage[k];
  qsort(read, reads, sizeof *read, by_access);
  size_t at_read = 0;
  for (size_t i = 0; i < kept; i++) {
    NEED(guillotine_get_balance(vm, addrs[i], a[i].balance));
    NEED(guillotine_get_nonce(vm, addrs[i], &a[i].nonce));
    NEED(guillotine_get_code(vm, addrs[i], &a[i].code, &a[i].code_n));
    live += !zero(a[i].balance, 32) || a[i].nonce || a[i].code_n;
  }
  put_num(live);
  for (size_t i = 0; i < kept; i++) {
    if (!zero(a[i].balance, 32) || a[i].nonce || a[i].code_n) {
      put(addrs[i], 20);
      put(a[i].balance, 32);
      put_num(a[i].nonce);
      put(a[i].code, a[i].code_n);
      size_t cap = 0, m = 0, live_slots = 0;
      for (uint64_t j = 0; j < pre_n; j++) if (!memcmp(pre[j].addr, addrs[i], 20)) cap += pre[j].slots;
      for (size_t j = 0; j < d->count; j++) if (!memcmp(d->accounts[j].address, addrs[i], 20)) cap += d->accounts[j].slots;
      while (at_read < reads && memcmp(read[at_read].address, addrs[i], 20) < 0) at_read++;
      size_t to_read = at_read;
      while (to_read < reads && !memcmp(read[to_read].address, addrs[i], 20)) to_read++;
      cap += to_read - at_read;
      uint8_t (*kv)[64] = take(cap * 64);
      for (; at_read < to_read; at_read++) memcpy(kv[m++], read[at_read].slot, 32);
      for (uint64_t j = 0; j < pre_n; j++) if (!memcmp(pre[j].addr, addrs[i], 20)) for (uint64_t k = 0; k < pre[j].slots; k++) memcpy(kv[m++], pre[j].kv[k], 32);
      for (size_t j = 0; j < d->count; j++) if (!memcmp(d->accounts[j].address, addrs[i], 20)) for (size_t k = 0; k < d->accounts[j].slots; k++) memcpy(kv[m++], d->accounts[j].keys[k], 32);
      qsort(kv, m, 64, by_key);
      size_t u = 0;
      for (size_t k = 0; k < m; k++) if (!u || memcmp(kv[k], kv[u - 1], 32)) memmove(kv[u++], kv[k], 32);
      for (size_t k = 0; k < u; k++) { NEED(guillotine_get_storage(vm, addrs[i], kv[k], kv[k] + 32)); live_slots += !zero(kv[k] + 32, 32); }
      put_num(live_slots);
      for (size_t k = 0; k < u; k++) if (!zero(kv[k] + 32, 32)) { put(kv[k], 32); put(kv[k] + 32, 32); }
    }
    if (a[i].code_n) guillotine_free_code(a[i].code, a[i].code_n);
  }
  guillotine_free_state_dump(d);
}

static void op_block(uint64_t iters, bool timed) {
  uint64_t fork = num();
  BlockInfo info = {0};
  info.number = num();
  info.timestamp = num();
  info.gas_limit = num();
  fixed(info.coinbase, 20);
  info.base_fee = num();
  info.chain_id = num();
  fixed(info.prev_randao, 32);
  uint8_t blob_base[32];
  fixed(blob_base, 32);
  uint64_t hashes_n = num();
  uint8_t (*hashes)[32] = take(hashes_n * 32);
  for (uint64_t i = 0; i < hashes_n; i++) fixed(hashes[i], 32);
  uint64_t acc_n = num();
  Account *acc = take(acc_n * sizeof *acc);
  for (uint64_t i = 0; i < acc_n; i++) {
    fixed(acc[i].addr, 20);
    fixed(acc[i].balance, 32);
    acc[i].nonce = num();
    acc[i].code = bytes();
    acc[i].slots = num();
    acc[i].kv = take(acc[i].slots * 64);
    for (uint64_t k = 0; k < acc[i].slots; k++) { fixed(acc[i].kv[k], 32); fixed(acc[i].kv[k] + 32, 32); }
  }
  uint64_t tx_n = num();
  Tx *tx = take(tx_n * sizeof *tx);
  for (uint64_t i = 0; i < tx_n; i++) {
    TxParams *p = &tx[i].p;
    p->tx_type = (uint8_t)num();
    fixed(p->from, 20);
    Bytes to = bytes();
    if (to.n && to.n != 20) die("bad recipient");
    p->has_to = to.n == 20;
    if (p->has_to) memcpy(p->to, to.p, 20);
    p->nonce = num();
    p->has_nonce = true;
    p->gas_limit = num();
    fixed(p->value, 32);
    fixed(p->gas_price, 32);
    Bytes fee = bytes();
    p->has_max_fee = fee.n == 32;
    if (p->has_max_fee) memcpy(p->max_fee_per_gas, fee.p, 32);
    fixed(p->max_priority_fee_per_gas, 32);
    Bytes in = bytes();
    p->input = in.p;
    p->input_len = in.n;
    tx[i].al_n = num();
    tx[i].al = take(tx[i].al_n * sizeof(AccessEntry));
    for (uint64_t k = 0; k < tx[i].al_n; k++) {
      fixed(tx[i].al[k].address, 20);
      tx[i].al[k].keys_len = num();
      uint8_t (*keys)[32] = take(tx[i].al[k].keys_len * 32);
      for (size_t q = 0; q < tx[i].al[k].keys_len; q++) fixed(keys[q], 32);
      tx[i].al[k].keys = (const uint8_t (*)[32])keys;
    }
    tx[i].blobs_n = num();
    tx[i].blobs = take(tx[i].blobs_n * 32);
    for (uint64_t k = 0; k < tx[i].blobs_n; k++) fixed(tx[i].blobs[k], 32);
    fixed(tx[i].blob_fee, 32);
    tx[i].auth_n = num();
    tx[i].auth = take(tx[i].auth_n * sizeof(Authorization));
    for (uint64_t k = 0; k < tx[i].auth_n; k++) {
      Authorization *au = &tx[i].auth[k];
      au->chain_id = num();
      fixed(au->address, 20);
      au->nonce = num();
      au->y_parity = (uint8_t)num();
      fixed(au->r, 32);
      fixed(au->s, 32);
    }
  }
  EvmResult **res = take(tx_n * sizeof *res);
  uint64_t ns = 0;
  void *vm = NULL;
  /* Each iteration replays the block on fresh state. Building and freeing that state is not timed. */
  for (uint64_t it = 0; it < iters; it++) {
    if (vm) {
      for (uint64_t i = 0; i < tx_n; i++) if (res[i]) guillotine_free_result(res[i]);
      guillotine_evm_destroy(vm);
    }
    vm = guillotine_evm_create_with_fork(&info, (uint8_t)fork);
    if (!vm) die("create");
    NEED(guillotine_set_blob_base_fee(vm, blob_base));
    NEED(guillotine_set_block_hashes(vm, (const uint8_t (*)[32])hashes, hashes_n));
    for (uint64_t i = 0; i < acc_n; i++) {
      NEED(guillotine_set_balance(vm, acc[i].addr, acc[i].balance));
      NEED(guillotine_set_nonce(vm, acc[i].addr, acc[i].nonce));
      if (acc[i].code.n) NEED(guillotine_set_code(vm, acc[i].addr, acc[i].code.p, acc[i].code.n));
      for (uint64_t k = 0; k < acc[i].slots; k++) NEED(guillotine_set_storage(vm, acc[i].addr, acc[i].kv[k], acc[i].kv[k] + 32));
    }
    uint64_t start = now();
    for (uint64_t i = 0; i < tx_n; i++) {
      NEED(guillotine_set_access_list(vm, tx[i].al, tx[i].al_n));
      NEED(guillotine_set_blob_hashes(vm, (const uint8_t (*)[32])tx[i].blobs, tx[i].blobs_n));
      NEED(guillotine_set_max_fee_per_blob_gas(vm, tx[i].blob_fee));
      NEED(guillotine_set_authorization_list(vm, tx[i].auth, tx[i].auth_n));
      res[i] = guillotine_execute_tx(vm, &tx[i].p);
    }
    ns += now() - start;
  }
  printf("ok");
  if (timed) put_num(ns);
  put_num(tx_n);
  for (uint64_t i = 0; i < tx_n; i++) {
    /* 1 success, 0 reverted or halted, 2 rejected before execution (no gas, no output, no logs). */
    if (!res[i]) { printf(" 2 0 - 0"); continue; }
    put_num(res[i]->success);
    put_num(tx[i].p.gas_limit - res[i]->gas_left);
    put(res[i]->output, res[i]->output_len);
    put_logs(res[i]);
  }
  put_state(vm, acc, acc_n, res, tx_n);
  for (uint64_t i = 0; i < tx_n; i++) if (res[i]) guillotine_free_result(res[i]);
  guillotine_evm_destroy(vm);
}

int main(void) {
  static char out[1 << 16];
  setvbuf(stdout, out, _IOFBF, sizeof out);
  guillotine_init();
  printf("vibelang-parity 1 guillotine-zig ");
  const char *names = "add mul sub div sdiv mod smod addmod mulmod exp signextend lt gt slt sgt eq iszero and or xor not byte shl shr sar clz";
  char list[256];
  snprintf(list, sizeof list, "%s", names);
  for (char *s = strtok(list, " "); s; s = strtok(NULL, " ")) printf("u256.%s,", s);
  printf("evm.call,block.run,bench\n");
  char *line = NULL;
  size_t cap = 0;
  ssize_t n;
  uint64_t count = 0;
  while ((n = getline(&line, &cap, stdin)) > 0) {
    if (line[n - 1] == '\n') line[n - 1] = 0;
    cursor = line;
    printf("%s ", word());
    const char *op = word();
    uint64_t iters = 1;
    bool timed = !strcmp(op, "bench");
    if (timed) { iters = num(); op = word(); if (!iters) die("zero iterations"); }
    if (!strncmp(op, "u256.", 5)) op_u256(iters, timed, op + 5);
    else if (!strcmp(op, "evm.call")) {
      uint64_t fork = num(), gas = num();
      uint8_t value[32];
      fixed(value, 32);
      Bytes input = bytes(), code = bytes();
      run_call(iters, timed, fork, gas, value, input, code, false);
    } else if (!strcmp(op, "block.run")) op_block(iters, timed);
    else die("unknown op");
    if (cursor) die("trailing words");
    putchar('\n');
    drop_arena();
    count++;
  }
  free(line);
  printf("end %" PRIu64 "\n", count);
  return 0;
}
