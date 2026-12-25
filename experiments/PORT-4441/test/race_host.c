/*
 * STAND-IN HOST, not a BEAM. ThreadSanitizer cannot run inside the VM (beam.smp crashes when it is preloaded), so
 * this program implements the few enif_* functions that the engine calls and drives the engine's NIF table from
 * several threads. It checks the engine's own locking and atomics and nothing else; it says nothing about speed or
 * about the VM. Command: see README.md.
 */
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <erl_nif.h>

#define CHECK(c)                                                                                             \
    do {                                                                                                     \
        if (!(c)) {                                                                                          \
            fprintf(stderr, "failed: %s (line %d)\n", #c, __LINE__);                                         \
            exit(1);                                                                                         \
        }                                                                                                    \
    } while (0)

/* ---- terms: heap nodes that belong to an environment */

typedef struct node {
    enum { ATOM, UINT, BIN, LIST, TUPLE, RES } kind;
    struct node *next_owned;
    unsigned n;
    unsigned long u;
    unsigned char *bytes;
    ERL_NIF_TERM *items;
    void *res;
    char name[40];
} node_t;

struct enif_environment_t {
    node_t *owned;
    ErlNifPid self;
};

typedef struct {
    _Atomic int refs;
    ErlNifResourceTypeInit cb;
    _Alignas(16) unsigned char data[];
} res_t;

struct enif_resource_type_t {
    ErlNifResourceTypeInit cb;
};

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    ErlNifEnv *box[4096];
    ERL_NIF_TERM msg[4096];
    unsigned head, tail;
} proc_t;

static proc_t procs[8];

static res_t *res_of(void *obj) {
    return (res_t *)((char *)obj - offsetof(res_t, data));
}

static node_t *node(ErlNifEnv *env, int kind) {
    node_t *t = calloc(1, sizeof(*t));
    t->kind = kind;
    t->next_owned = env->owned;
    env->owned = t;
    return t;
}
#define N(t) ((node_t *)(t))

void *enif_alloc(size_t n) { return malloc(n); }
void enif_free(void *p) { free(p); }
ErlNifEnv *enif_alloc_env(void) { return calloc(1, sizeof(ErlNifEnv)); }
void enif_release_resource(void *obj) {
    res_t *r = res_of(obj);
    if (atomic_fetch_sub(&r->refs, 1) != 1) return;
    r->cb.dtor(NULL, obj);
    free(r);
}
void enif_free_env(ErlNifEnv *env) {
    for (node_t *t = env->owned, *next; t != NULL; t = next) {
        next = t->next_owned;
        if (t->kind == RES) enif_release_resource(t->res);
        free(t->bytes);
        free(t->items);
        free(t);
    }
    free(env);
}
void *enif_alloc_resource(ErlNifResourceType *type, size_t size) {
    res_t *r = calloc(1, sizeof(*r) + size);
    atomic_init(&r->refs, 1);
    r->cb = type->cb;
    return r->data;
}
ErlNifResourceType *enif_open_resource_type_x(
    ErlNifEnv *env, const char *name, const ErlNifResourceTypeInit *init, ErlNifResourceFlags f, ErlNifResourceFlags *t
) {
    (void)env, (void)name, (void)f, (void)t;
    ErlNifResourceType *type = malloc(sizeof(*type));
    type->cb = *init;
    return type;
}
ERL_NIF_TERM enif_make_resource(ErlNifEnv *env, void *obj) {
    node_t *t = node(env, RES);
    atomic_fetch_add(&res_of(obj)->refs, 1);
    t->res = obj;
    return (ERL_NIF_TERM)t;
}
int enif_get_resource(ErlNifEnv *env, ERL_NIF_TERM t, ErlNifResourceType *type, void **out) {
    (void)env;
    if (N(t)->kind != RES || res_of(N(t)->res)->cb.dtor != type->cb.dtor) return 0;
    *out = N(t)->res;
    return 1;
}
ERL_NIF_TERM enif_make_atom(ErlNifEnv *env, const char *name) {
    node_t *t = node(env, ATOM);
    snprintf(t->name, sizeof(t->name), "%s", name);
    return (ERL_NIF_TERM)t;
}
int enif_get_atom(ErlNifEnv *env, ERL_NIF_TERM t, char *buf, unsigned len, ErlNifCharEncoding e) {
    (void)env, (void)e;
    return N(t)->kind == ATOM ? snprintf(buf, len, "%s", N(t)->name) + 1 : 0;
}
static ERL_NIF_TERM seq(ErlNifEnv *env, int kind, const ERL_NIF_TERM *items, unsigned n) {
    node_t *t = node(env, kind);
    t->n = n;
    t->items = malloc((n + 1) * sizeof(*items));
    memcpy(t->items, items, n * sizeof(*items));
    return (ERL_NIF_TERM)t;
}
ERL_NIF_TERM enif_make_tuple(ErlNifEnv *env, unsigned n, ...) {
    ERL_NIF_TERM items[8];
    va_list ap;
    va_start(ap, n);
    for (unsigned i = 0; i < n; i++) items[i] = va_arg(ap, ERL_NIF_TERM);
    va_end(ap);
    return seq(env, TUPLE, items, n);
}
ERL_NIF_TERM enif_make_list_from_array(ErlNifEnv *env, const ERL_NIF_TERM a[], unsigned n) {
    return seq(env, LIST, a, n);
}
int enif_get_tuple(ErlNifEnv *env, ERL_NIF_TERM t, int *n, const ERL_NIF_TERM **a) {
    (void)env;
    if (N(t)->kind != TUPLE) return 0;
    *n = (int)N(t)->n;
    *a = N(t)->items;
    return 1;
}
int enif_get_list_length(ErlNifEnv *env, ERL_NIF_TERM t, unsigned *n) {
    (void)env;
    if (N(t)->kind != LIST) return 0;
    *n = N(t)->n;
    return 1;
}
/* A tail is a new list; fine for a test. */
int enif_get_list_cell(ErlNifEnv *env, ERL_NIF_TERM t, ERL_NIF_TERM *head, ERL_NIF_TERM *tail) {
    if (N(t)->kind != LIST || N(t)->n == 0) return 0;
    *head = N(t)->items[0];
    *tail = seq(env, LIST, N(t)->items + 1, N(t)->n - 1);
    return 1;
}
unsigned char *enif_make_new_binary(ErlNifEnv *env, size_t size, ERL_NIF_TERM *out) {
    node_t *t = node(env, BIN);
    t->n = (unsigned)size;
    t->bytes = malloc(size + 1);
    *out = (ERL_NIF_TERM)t;
    return t->bytes;
}
int enif_inspect_binary(ErlNifEnv *env, ERL_NIF_TERM t, ErlNifBinary *bin) {
    (void)env;
    if (N(t)->kind != BIN) return 0;
    bin->size = N(t)->n;
    bin->data = N(t)->bytes;
    return 1;
}
int enif_inspect_iolist_as_binary(ErlNifEnv *env, ERL_NIF_TERM t, ErlNifBinary *bin) {
    return enif_inspect_binary(env, t, bin);
}
ERL_NIF_TERM enif_make_uint64(ErlNifEnv *env, ErlNifUInt64 u) {
    node_t *t = node(env, UINT);
    t->u = u;
    return (ERL_NIF_TERM)t;
}
#define GETTER(name, type)                                                                                   \
    int name(ErlNifEnv *env, ERL_NIF_TERM t, type *out) {                                                    \
        (void)env;                                                                                           \
        if (N(t)->kind != UINT) return 0;                                                                    \
        *out = (type)N(t)->u;                                                                                \
        return 1;                                                                                            \
    }
GETTER(enif_get_uint, unsigned)
GETTER(enif_get_int, int)
GETTER(enif_get_long, long)
GETTER(enif_get_ulong, unsigned long)
ERL_NIF_TERM enif_make_badarg(ErlNifEnv *env) {
    (void)env;
    fprintf(stderr, "badarg\n");
    exit(1);
}
ERL_NIF_TERM enif_make_copy(ErlNifEnv *env, ERL_NIF_TERM t) {
    ERL_NIF_TERM items[64], out;
    switch (N(t)->kind) {
    case ATOM:
        return enif_make_atom(env, N(t)->name);
    case UINT:
        return enif_make_uint64(env, N(t)->u);
    case RES:
        return enif_make_resource(env, N(t)->res);
    case BIN:
        memcpy(enif_make_new_binary(env, N(t)->n, &out), N(t)->bytes, N(t)->n);
        return out;
    default:
        CHECK(N(t)->n <= 64);
        for (unsigned i = 0; i < N(t)->n; i++) items[i] = enif_make_copy(env, N(t)->items[i]);
        return seq(env, N(t)->kind, items, N(t)->n);
    }
}
ERL_NIF_TERM enif_make_new_map(ErlNifEnv *env) { return seq(env, TUPLE, NULL, 0); }
int enif_make_map_put(ErlNifEnv *env, ERL_NIF_TERM m, ERL_NIF_TERM k, ERL_NIF_TERM v, ERL_NIF_TERM *out) {
    (void)env, (void)k, (void)v;
    *out = m;
    return 1;
}
ErlNifPid *enif_self(ErlNifEnv *env, ErlNifPid *pid) {
    *pid = env->self;
    return pid;
}
int enif_monitor_process(ErlNifEnv *env, void *obj, const ErlNifPid *pid, ErlNifMonitor *mon) {
    (void)env, (void)obj, (void)pid, (void)mon;
    return 0;
}
ErlNifTime enif_monotonic_time(ErlNifTimeUnit unit) {
    (void)unit;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ErlNifTime)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}
int enif_send(ErlNifEnv *caller, const ErlNifPid *to, ErlNifEnv *msg_env, ERL_NIF_TERM msg) {
    (void)caller;
    proc_t *p = &procs[to->pid];
    ErlNifEnv *mail = enif_alloc_env();
    mail->owned = msg_env->owned; /* like the VM: the message takes the contents, the environment is empty */
    msg_env->owned = NULL;
    pthread_mutex_lock(&p->mu);
    CHECK(p->tail - p->head < 4096);
    p->box[p->tail % 4096] = mail;
    p->msg[p->tail++ % 4096] = msg;
    pthread_cond_signal(&p->cv);
    pthread_mutex_unlock(&p->mu);
    return 1;
}

/* ---- the test */

ErlNifEntry *nif_init(void);
static ErlNifFunc *funcs;
static ERL_NIF_TERM engine;

static ERL_NIF_TERM call(ErlNifEnv *env, const char *name, int arity, const ERL_NIF_TERM *argv) {
    for (ErlNifFunc *f = funcs;; f++)
        if (strcmp(f->name, name) == 0) return f->fptr(env, arity, argv);
}

static ERL_NIF_TERM zeros(ErlNifEnv *env, unsigned size, int first) {
    ERL_NIF_TERM t;
    unsigned char *b = enif_make_new_binary(env, size, &t);
    memset(b, 0, size);
    b[0] = (unsigned char)first;
    return t;
}

/* The zero blob: its commitment and all its proofs are the point at infinity, encoded as 0xc0 00 .. 00. */
static void *caller(void *arg) {
    int me = (int)(size_t)arg;
    unsigned sent = 0, cancelled = 0, valid = 0, invalid = 0, other = 0;
    for (int i = 0; i < 60; i++) {
        ErlNifEnv *env = enif_alloc_env();
        env->self.pid = (ERL_NIF_TERM)me;
        ERL_NIF_TERM c[2], ix[2], x[2], p[2];
        for (int k = 0; k < 2; k++) {
            c[k] = zeros(env, 48, 0xc0);
            ix[k] = enif_make_uint64(env, (unsigned)(i + k) % 128);
            x[k] = zeros(env, 2048, 0);
            p[k] = zeros(env, 48, 0xc0);
        }
        if (i % 5 == 0) N(x[1])->bytes[31] = 1; /* not a cell of the zero blob */
        ERL_NIF_TERM args[] = {
            enif_make_list_from_array(env, c, 2), enif_make_list_from_array(env, ix, 2),
            enif_make_list_from_array(env, x, 2), enif_make_list_from_array(env, p, 2)};
        ERL_NIF_TERM argv[] = {
            enif_make_resource(env, N(engine)->res), enif_make_atom(env, "verify_cell_kzg_proof_batch"),
            seq(env, TUPLE, args, 4), enif_make_uint64(env, (unsigned)i % 3),
            enif_make_uint64(env, i % 7 == 0 ? 0 : (unsigned long)-1)};
        ERL_NIF_TERM job = call(env, "submit", 5, argv);
        if (N(job)->kind == RES) {
            sent++;
            if (i % 4 == 0 && strcmp(N(call(env, "cancel", 1, &job))->name, "true") == 0) cancelled++;
        }
        if (i % 10 == 0) call(env, "info", 1, argv);
        enif_free_env(env);
    }
    proc_t *box = &procs[me];
    for (unsigned got = 0; got < sent - cancelled; got++) {
        pthread_mutex_lock(&box->mu);
        while (box->head == box->tail) pthread_cond_wait(&box->cv, &box->mu);
        ErlNifEnv *mail = box->box[box->head % 4096];
        node_t *result = N(N(box->msg[box->head++ % 4096])->items[1]);
        pthread_mutex_unlock(&box->mu);
        const char *tag = N(result->items[0])->name, *value = N(result->items[1])->name;
        if (strcmp(tag, "error") == 0) other++;
        else if (strcmp(value, "true") == 0) valid++;
        else invalid++;
        enif_free_env(mail);
    }
    printf("caller %d: sent %u cancelled %u valid %u invalid %u error %u\n", me, sent, cancelled, valid, invalid, other);
    CHECK(me >= 4 || (valid > 0 && invalid > 0));
    return NULL;
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    for (int i = 0; i < 8; i++) {
        pthread_mutex_init(&procs[i].mu, NULL);
        pthread_cond_init(&procs[i].cv, NULL);
    }
    ErlNifEntry *entry = nif_init();
    funcs = entry->funcs;
    ErlNifEnv *env = enif_alloc_env();
    CHECK(entry->load(env, NULL, 0) == 0);
    ERL_NIF_TERM path;
    memcpy(enif_make_new_binary(env, strlen(argv[1]), &path), argv[1], strlen(argv[1]));
    ERL_NIF_TERM args[] = {path, enif_make_uint64(env, 0), enif_make_uint64(env, 3), enif_make_uint64(env, 2),
                           enif_make_uint64(env, 5), enif_make_uint64(env, 1000), enif_make_uint64(env, 64)};
    ERL_NIF_TERM made = call(env, "new", 7, args);
    CHECK(strcmp(N(N(made)->items[0])->name, "ok") == 0);
    engine = N(made)->items[1];

    pthread_t t[6];
    for (size_t i = 0; i < 4; i++) pthread_create(&t[i], NULL, caller, (void *)i);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    /* Two more callers race with stop: every accepted job must still be answered. */
    for (size_t i = 4; i < 6; i++) pthread_create(&t[i], NULL, caller, (void *)i);
    usleep(2000);
    CHECK(strcmp(N(call(env, "stop", 1, &engine))->name, "ok") == 0);
    for (int i = 4; i < 6; i++) pthread_join(t[i], NULL);
    enif_free_env(env); /* last engine reference */
    puts("done");
    return 0;
}
