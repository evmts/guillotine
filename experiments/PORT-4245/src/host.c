/* Non-blocking host state for GuillotineHostVTable (sdks/c/include/guillotine.h).
 *
 * A read never waits and never calls JavaScript. It answers from two sorted
 * tables, in this order of preference, and logs whether the answer was a guess:
 *   CONFIRMED    value fetched for this block
 *   SPECULATIVE  guess: the value at an earlier block
 *   no entry     guess: for a slot, the value a similar run saw at the same
 *                position (see Group), else zero; for an account, empty
 * A run that logged no guess read only confirmed state, so its result is exact.
 *
 * The engine may move a deep call chain to another thread, which is why this is
 * C: the calls of one handle never overlap, and no JavaScript runs inside them.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { CONFIRMED = 1, SPECULATIVE = 2 };
enum { READ_ACCOUNT = 0, READ_SLOT = 1 };

typedef struct {
	uint8_t address[20];
	uint8_t status;
	uint8_t exists;
	uint8_t pad[2];
	uint8_t balance[32];
	uint64_t nonce;
	uint32_t code_offset;
	uint32_t code_len;
} Account; /* 72 bytes */

typedef struct {
	uint8_t address[20];
	uint8_t key[32];
	uint8_t value[32];
	uint8_t status;
	uint8_t pad[3];
} Slot; /* 88 bytes */

typedef struct {
	uint8_t kind;
	uint8_t address[20];
	uint8_t key[32];
	uint8_t guessed;
	uint8_t pad[2];
} Read; /* 56 bytes */

/* The slot values of one contract in an earlier run of the same entry point, in
 * the order it read them. The n-th slot read here takes the n-th value: another
 * user's balance is a better guess for a balance than zero. */
typedef struct {
	uint8_t address[20];
	uint32_t offset;
	uint32_t count;
	uint32_t used;
} Group; /* 32 bytes */

typedef struct {
	const Account *accounts;
	size_t accounts_len;
	const Slot *slots;
	size_t slots_len;
	const uint8_t *code;
	Group *groups;
	size_t groups_len;
	const uint8_t (*values)[32];
	Read *log;
	size_t log_len;
	size_t log_cap;
	bool failed;
} Host;

typedef struct {
	uint8_t balance[32];
	uint64_t nonce;
	bool exists;
} HostAccount;

typedef struct {
	bool (*get_account)(void *, const uint8_t *, HostAccount *);
	bool (*get_storage)(void *, const uint8_t *, const uint8_t *, uint8_t *);
	size_t (*get_code)(void *, const uint8_t *, uint8_t *, size_t);
} VTable;

static int by_address(const void *key, const void *entry) { return memcmp(key, entry, 20); }
static int by_slot(const void *key, const void *entry) { return memcmp(key, entry, 52); }

static bool record(Host *h, uint8_t kind, const uint8_t *address, const uint8_t *key, bool guessed) {
	Read r;
	memset(&r, 0, sizeof r);
	r.kind = kind;
	memcpy(r.address, address, 20);
	if (key) memcpy(r.key, key, 32);
	r.guessed = guessed;
	/* A loop over one slot must not grow the log. */
	if (h->log_len && memcmp(&h->log[h->log_len - 1], &r, sizeof r) == 0) return true;
	if (h->log_len == h->log_cap) {
		size_t cap = h->log_cap ? h->log_cap * 2 : 256;
		Read *grown = realloc(h->log, cap * sizeof r);
		if (!grown) {
			h->failed = true;
			return false;
		}
		h->log = grown;
		h->log_cap = cap;
	}
	h->log[h->log_len++] = r;
	return true;
}

static const Account *find(Host *h, const uint8_t *address, bool *ok) {
	const Account *a = h->accounts_len ? bsearch(address, h->accounts, h->accounts_len, sizeof(Account), by_address) : NULL;
	*ok = record(h, READ_ACCOUNT, address, NULL, !a || a->status != CONFIRMED);
	return a;
}

static bool get_account(void *ctx, const uint8_t *address, HostAccount *out) {
	bool ok;
	const Account *a = find(ctx, address, &ok);
	memset(out, 0, sizeof *out);
	if (a) {
		memcpy(out->balance, a->balance, 32);
		out->nonce = a->nonce;
		out->exists = a->exists != 0;
	}
	return ok;
}

static bool get_storage(void *ctx, const uint8_t *address, const uint8_t *key, uint8_t *value) {
	Host *h = ctx;
	uint8_t id[52];
	memcpy(id, address, 20);
	memcpy(id + 20, key, 32);
	const Slot *s = h->slots_len ? bsearch(id, h->slots, h->slots_len, sizeof(Slot), by_slot) : NULL;
	Group *g = h->groups_len ? bsearch(address, h->groups, h->groups_len, sizeof(Group), by_address) : NULL;
	const uint8_t *similar = g && g->used < g->count ? h->values[g->offset + g->used++] : NULL;
	if (s) memcpy(value, s->value, 32);
	else if (similar) memcpy(value, similar, 32);
	else memset(value, 0, 32);
	return record(h, READ_SLOT, address, key, !s || s->status != CONFIRMED);
}

static size_t get_code(void *ctx, const uint8_t *address, uint8_t *buf, size_t len) {
	Host *h = ctx;
	bool ok;
	const Account *a = find(h, address, &ok);
	if (!a || !a->code_len) return 0;
	if (!buf || !len) return a->code_len;
	size_t n = len < a->code_len ? len : a->code_len;
	memcpy(buf, h->code + a->code_offset, n);
	return n;
}

static const VTable vtable = {get_account, get_storage, get_code};

const void *host_vtable(void) { return &vtable; }
void *host_new(void) { return calloc(1, sizeof(Host)); }
void host_free(Host *h) {
	if (!h) return;
	free(h->log);
	free(h);
}
/* The tables are borrowed: the caller keeps them alive until the next host_load. */
void host_load(Host *h, const Account *accounts, size_t accounts_len, const Slot *slots, size_t slots_len,
			   const uint8_t *code) {
	h->accounts = accounts;
	h->accounts_len = accounts_len;
	h->slots = slots;
	h->slots_len = slots_len;
	h->code = code;
}
/* Start a run. `groups` is sorted by address and borrowed until the run ends. */
void host_begin(Host *h, Group *groups, size_t groups_len, const uint8_t (*values)[32]) {
	for (size_t i = 0; i < groups_len; i++) groups[i].used = 0;
	h->groups = groups;
	h->groups_len = groups_len;
	h->values = values;
	h->log_len = 0;
	h->failed = false;
}
size_t host_log_len(const Host *h) { return h->log_len; }
const void *host_log(const Host *h) { return h->log; }
bool host_failed(const Host *h) { return h->failed; }
