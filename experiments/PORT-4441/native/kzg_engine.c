/*
 * Asynchronous KZG engine for the BEAM (experiment PORT-4441).
 *
 * All cryptography is done by the unmodified c-kzg-4844 library. This file only decides *where* and *when*
 * its functions run: on threads owned by this library instead of on the VM's dirty CPU schedulers.
 *
 *   submit (normal scheduler, microseconds) -> lane -> worker thread -> enif_send({job, result})
 *
 * Two thread pools:
 *   express  takes URGENT, then NORMAL jobs, at the process's own OS priority.
 *   bulk     takes BULK jobs, at a raised nice value, so that the OS hands it only the time that the BEAM
 *            schedulers and the express pool leave over.
 *
 * Verification requests that wait together are merged into one verify_cell_kzg_proof_batch call. When a merged
 * call does not succeed, each request is checked again on its own, so every caller gets the answer for its cells.
 * Checking once more instead of bisecting keeps the cost of a flood of invalid requests bounded.
 *
 * Lifetime: `core_t` is reference counted by the engine resource and by every worker. Workers are detached and
 * the library pins itself in memory, so dropping the last engine reference never blocks a scheduler.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#ifdef __linux__
#include <sys/syscall.h>
#include <unistd.h>
#endif

#include <erl_nif.h>

#include "ckzg.h"

#define MAX_THREADS 256
#define MAX_COALESCED_JOBS 256

enum { LANE_URGENT, LANE_NORMAL, LANE_BULK, LANES };
enum { JOB_QUEUED, JOB_RUNNING, JOB_DONE, JOB_CANCELLED };

typedef struct job {
    ErlNifEnv *env; /* owns the copied arguments, then the reply; NULL once finished */
    ERL_NIF_TERM args;
    ErlNifPid caller;
    ErlNifMonitor monitor;
    int op;
    unsigned cells; /* how much a verification adds to a merged batch */
    bool has_deadline;
    ErlNifTime deadline;
    _Atomic int state;
    struct job *next;
} job_t;

typedef struct {
    job_t *head, *tail;
    unsigned len;
    unsigned verify_cells; /* how many of them can be merged */
} lane_t;

typedef struct {
    KZGSettings settings;
    size_t settings_bytes;
    pthread_mutex_t mu;
    pthread_cond_t wake[2]; /* one per pool */
    pthread_cond_t exited;
    lane_t lanes[LANES];
    unsigned idle[2];
    unsigned live;
    unsigned threads[2];
    unsigned max_queue;
    unsigned max_batch_cells;
    int nice[2];
    bool stop;
    /* Counters. All of them move before the answer they describe is sent. */
    uint64_t jobs, merged_jobs, dropped, expired; /* guarded by mu */
    _Atomic uint64_t lib_calls, failed_batches;
    _Atomic unsigned refs;
} core_t;

typedef struct {
    core_t *core;
    ErlNifMonitor owner;
} engine_t;

typedef struct {
    core_t *core;
    int pool;
} worker_arg_t;

static ErlNifResourceType *ENGINE_RT, *JOB_RT;

/* ---------------------------------------------------------------- terms */

static ERL_NIF_TERM atom(ErlNifEnv *env, const char *name) {
    return enif_make_atom(env, name);
}

static ERL_NIF_TERM err(ErlNifEnv *env, const char *reason) {
    return enif_make_tuple2(env, atom(env, "error"), atom(env, reason));
}

static ERL_NIF_TERM ok1(ErlNifEnv *env, ERL_NIF_TERM value) {
    return enif_make_tuple2(env, atom(env, "ok"), value);
}

/* Same atoms as the stock binding. */
static ERL_NIF_TERM kzg_err(ErlNifEnv *env, C_KZG_RET ret) {
    switch (ret) {
    case C_KZG_BADARGS:
        return err(env, "kzg_badargs");
    case C_KZG_ERROR:
        return err(env, "kzg_error");
    case C_KZG_MALLOC:
        return err(env, "kzg_malloc");
    default:
        return err(env, "kzg_unknown_error");
    }
}

static ERL_NIF_TERM verdict(ErlNifEnv *env, C_KZG_RET ret, bool valid) {
    if (ret != C_KZG_OK) return kzg_err(env, ret);
    return ok1(env, atom(env, valid ? "true" : "false"));
}

/* ---------------------------------------------------------------- jobs */

/* Sends the reply unless the job was cancelled, and releases its arguments. Never call this with core->mu held:
 * the arguments may hold the last reference to the engine, whose destructor takes that lock. */
static void job_finish(job_t *job, ERL_NIF_TERM result) {
    int expected = JOB_RUNNING;
    if (atomic_compare_exchange_strong(&job->state, &expected, JOB_DONE)) {
        ERL_NIF_TERM self = enif_make_resource(job->env, job);
        /* The only failure is a caller that no longer exists; there is nobody left to tell. */
        (void)enif_send(NULL, &job->caller, job->env, enif_make_tuple2(job->env, self, result));
    }
    enif_free_env(job->env);
    job->env = NULL;
    enif_release_resource(job);
}

static bool job_cancel(job_t *job) {
    int s = atomic_load(&job->state);
    while (s == JOB_QUEUED || s == JOB_RUNNING) {
        if (atomic_compare_exchange_weak(&job->state, &s, JOB_CANCELLED)) return true;
    }
    return s == JOB_CANCELLED;
}

static void job_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    job_t *job = obj;
    if (job->env != NULL) enif_free_env(job->env);
}

static void job_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *mon) {
    (void)env, (void)pid, (void)mon;
    (void)job_cancel(obj);
}

/* ---------------------------------------------------------------- operations (worker threads only) */

/* Reads one fixed-size binary argument; returns false after writing the stock error. */
static bool fixed(
    ErlNifEnv *env,
    ERL_NIF_TERM term,
    size_t size,
    const char *not_binary,
    const char *bad_length,
    const void **out,
    ERL_NIF_TERM *error
) {
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, term, &bin)) {
        *error = err(env, not_binary);
        return false;
    }
    if (bin.size != size) {
        *error = err(env, bad_length);
        return false;
    }
    *out = bin.data;
    return true;
}

#define BLOB(t, out) fixed(env, t, BYTES_PER_BLOB, "blob_not_binary", "invalid_blob_length", out, &e)
#define COMMITMENT(t, out)                                                                                   \
    fixed(env, t, BYTES_PER_COMMITMENT, "commitment_not_binary", "invalid_commitment_length", out, &e)
#define PROOF(t, out) fixed(env, t, BYTES_PER_PROOF, "proof_not_binary", "invalid_proof_length", out, &e)
#define FIELD(t, out, n) fixed(env, t, 32, n "_not_binary", "invalid_" n "_length", out, &e)

static ERL_NIF_TERM op_commit(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ERL_NIF_TERM e, out;
    const void *blob;
    if (!BLOB(a[0], &blob)) return e;
    void *c = enif_make_new_binary(env, BYTES_PER_COMMITMENT, &out);
    if (c == NULL) return err(env, "out_of_memory");
    C_KZG_RET ret = blob_to_kzg_commitment(c, blob, s);
    return ret == C_KZG_OK ? ok1(env, out) : kzg_err(env, ret);
}

static ERL_NIF_TERM op_kzg_proof(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ERL_NIF_TERM e, proof, y;
    const void *blob, *z;
    if (!BLOB(a[0], &blob) || !FIELD(a[1], &z, "z")) return e;
    void *p = enif_make_new_binary(env, BYTES_PER_PROOF, &proof);
    void *yb = enif_make_new_binary(env, BYTES_PER_FIELD_ELEMENT, &y);
    if (p == NULL || yb == NULL) return err(env, "out_of_memory");
    C_KZG_RET ret = compute_kzg_proof(p, yb, blob, z, s);
    return ret == C_KZG_OK ? enif_make_tuple3(env, atom(env, "ok"), proof, y) : kzg_err(env, ret);
}

static ERL_NIF_TERM op_blob_proof(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ERL_NIF_TERM e, proof;
    const void *blob, *c;
    if (!BLOB(a[0], &blob) || !COMMITMENT(a[1], &c)) return e;
    void *p = enif_make_new_binary(env, BYTES_PER_PROOF, &proof);
    if (p == NULL) return err(env, "out_of_memory");
    C_KZG_RET ret = compute_blob_kzg_proof(p, blob, c, s);
    return ret == C_KZG_OK ? ok1(env, proof) : kzg_err(env, ret);
}

static ERL_NIF_TERM op_verify_proof(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ERL_NIF_TERM e;
    const void *c, *z, *y, *p;
    if (!COMMITMENT(a[0], &c) || !FIELD(a[1], &z, "z") || !FIELD(a[2], &y, "y") || !PROOF(a[3], &p)) return e;
    bool valid = false;
    C_KZG_RET ret = verify_kzg_proof(&valid, c, z, y, p, s);
    return verdict(env, ret, valid);
}

static ERL_NIF_TERM op_verify_blob(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ERL_NIF_TERM e;
    const void *blob, *c, *p;
    if (!BLOB(a[0], &blob) || !COMMITMENT(a[1], &c) || !PROOF(a[2], &p)) return e;
    bool valid = false;
    C_KZG_RET ret = verify_blob_kzg_proof(&valid, blob, c, p, s);
    return verdict(env, ret, valid);
}

static ERL_NIF_TERM op_verify_blobs(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    ErlNifBinary blobs, cs, ps;
    if (!enif_inspect_binary(env, a[0], &blobs)) return err(env, "blob_not_binary");
    if (blobs.size % BYTES_PER_BLOB != 0) return err(env, "invalid_blob_length");
    if (!enif_inspect_binary(env, a[1], &cs)) return err(env, "commitment_not_binary");
    if (cs.size % BYTES_PER_COMMITMENT != 0) return err(env, "invalid_commitment_length");
    if (!enif_inspect_binary(env, a[2], &ps)) return err(env, "proof_not_binary");
    if (ps.size % BYTES_PER_PROOF != 0) return err(env, "invalid_proof_length");
    size_t n = blobs.size / BYTES_PER_BLOB;
    if (cs.size / BYTES_PER_COMMITMENT != n || ps.size / BYTES_PER_PROOF != n)
        return err(env, "expected_same_array_size");
    bool valid = false;
    C_KZG_RET ret = verify_blob_kzg_proof_batch(
        &valid, (const Blob *)blobs.data, (const Bytes48 *)cs.data, (const Bytes48 *)ps.data, n, s
    );
    return verdict(env, ret, valid);
}

/* One binary per element, as in the stock binding: slices of one big binary would keep 256 KB alive for as long
 * as the caller holds a single 2 KB cell. */
static bool make_list(ErlNifEnv *env, const uint8_t *data, size_t size, unsigned n, ERL_NIF_TERM *out) {
    ERL_NIF_TERM terms[CELLS_PER_EXT_BLOB];
    for (unsigned i = 0; i < n; i++) {
        uint8_t *bytes = enif_make_new_binary(env, size, &terms[i]);
        if (bytes == NULL) return false;
        memcpy(bytes, data + i * size, size);
    }
    *out = enif_make_list_from_array(env, terms, n);
    return true;
}

static ERL_NIF_TERM cells_and_proofs(ErlNifEnv *env, C_KZG_RET ret, const Cell *cells, const KZGProof *proofs) {
    if (ret != C_KZG_OK) return kzg_err(env, ret);
    ERL_NIF_TERM cl, pl;
    if (!make_list(env, (const uint8_t *)cells, BYTES_PER_CELL, CELLS_PER_EXT_BLOB, &cl))
        return err(env, "out_of_memory");
    if (proofs == NULL) return ok1(env, cl);
    if (!make_list(env, (const uint8_t *)proofs, BYTES_PER_PROOF, CELLS_PER_EXT_BLOB, &pl))
        return err(env, "out_of_memory");
    return enif_make_tuple3(env, atom(env, "ok"), cl, pl);
}

static ERL_NIF_TERM compute(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s, bool with_proofs) {
    ERL_NIF_TERM e;
    const void *blob;
    if (!BLOB(a[0], &blob)) return e;
    Cell *cells = enif_alloc(CELLS_PER_EXT_BLOB * sizeof(Cell));
    KZGProof *proofs = with_proofs ? enif_alloc(CELLS_PER_EXT_BLOB * sizeof(KZGProof)) : NULL;
    ERL_NIF_TERM out = err(env, "out_of_memory");
    if (cells != NULL && (proofs != NULL || !with_proofs))
        out = cells_and_proofs(env, compute_cells_and_kzg_proofs(cells, proofs, blob, s), cells, proofs);
    enif_free(cells);
    enif_free(proofs);
    return out;
}

static ERL_NIF_TERM op_cells(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    return compute(env, a, s, false);
}

static ERL_NIF_TERM op_cells_proofs(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    return compute(env, a, s, true);
}

/* The list readers return NULL on success or the stock error reason. */
static const char *read_indices(ErlNifEnv *env, ERL_NIF_TERM list, uint64_t *out) {
    ERL_NIF_TERM head;
    for (size_t i = 0; enif_get_list_cell(env, list, &head, &list); i++) {
        ErlNifUInt64 v;
        if (!enif_get_uint64(env, head, &v)) return "cell_indices_value_not_uint64";
        out[i] = v;
    }
    return NULL;
}

static const char *read_binaries(
    ErlNifEnv *env, ERL_NIF_TERM list, uint8_t *out, size_t size, const char *not_binary, const char *bad_length
) {
    ERL_NIF_TERM head;
    for (size_t i = 0; enif_get_list_cell(env, list, &head, &list); i++) {
        ErlNifBinary bin;
        if (!enif_inspect_binary(env, head, &bin)) return not_binary;
        if (bin.size != size) return bad_length;
        memcpy(out + i * size, bin.data, size);
    }
    return NULL;
}

static ERL_NIF_TERM op_recover(ErlNifEnv *env, const ERL_NIF_TERM *a, const KZGSettings *s) {
    unsigned n, ncells;
    if (!enif_get_list_length(env, a[0], &n)) return err(env, "cell_indices_not_list");
    if (!enif_get_list_length(env, a[1], &ncells)) return err(env, "cells_not_list");
    if (n != ncells) return err(env, "expected_same_array_size");
    uint64_t *indices = enif_alloc(((size_t)n + 1) * sizeof(uint64_t));
    Cell *cells = enif_alloc(((size_t)n + 1) * sizeof(Cell));
    Cell *all = enif_alloc(CELLS_PER_EXT_BLOB * sizeof(Cell));
    KZGProof *proofs = enif_alloc(CELLS_PER_EXT_BLOB * sizeof(KZGProof));
    const char *bad = "out_of_memory";
    if (indices != NULL && cells != NULL && all != NULL && proofs != NULL) {
        bad = read_indices(env, a[0], indices);
        if (bad == NULL)
            bad = read_binaries(
                env, a[1], (uint8_t *)cells, BYTES_PER_CELL, "cells_value_not_binary", "invalid_cell_length"
            );
    }
    ERL_NIF_TERM out = bad != NULL
                           ? err(env, bad)
                           : cells_and_proofs(
                                 env, recover_cells_and_kzg_proofs(all, proofs, indices, cells, n, s), all, proofs
                             );
    enif_free(indices);
    enif_free(cells);
    enif_free(all);
    enif_free(proofs);
    return out;
}

typedef ERL_NIF_TERM (*op_fn)(ErlNifEnv *, const ERL_NIF_TERM *, const KZGSettings *);

static const struct {
    const char *name;
    int arity;
    op_fn fn; /* NULL: verify_cell_kzg_proof_batch, which is merged across jobs by run_verify */
} OPS[] = {
    {"verify_cell_kzg_proof_batch", 4, NULL},
    {"blob_to_kzg_commitment", 1, op_commit},
    {"compute_kzg_proof", 2, op_kzg_proof},
    {"compute_blob_kzg_proof", 2, op_blob_proof},
    {"verify_kzg_proof", 4, op_verify_proof},
    {"verify_blob_kzg_proof", 3, op_verify_blob},
    {"verify_blob_kzg_proof_batch", 3, op_verify_blobs},
    {"compute_cells", 1, op_cells},
    {"compute_cells_and_kzg_proofs", 1, op_cells_proofs},
    {"recover_cells_and_kzg_proofs", 2, op_recover},
};
#define OP_VERIFY_CELLS 0
#define NOPS ((int)(sizeof(OPS) / sizeof(OPS[0])))

/* ---------------------------------------------------------------- merged cell verification */

typedef struct {
    core_t *core;
    job_t *jobs[MAX_COALESCED_JOBS];
    size_t start[MAX_COALESCED_JOBS + 1]; /* job i owns cells start[i] .. start[i+1] */
    Bytes48 *commitments, *proofs;
    uint64_t *indices;
    Cell *cells;
} merge_t;

static C_KZG_RET merge_verify(merge_t *m, unsigned lo, unsigned hi, bool *valid) {
    size_t at = m->start[lo];
    atomic_fetch_add(&m->core->lib_calls, 1);
    *valid = false;
    return verify_cell_kzg_proof_batch(
        valid,
        m->commitments + at,
        m->indices + at,
        m->cells + at,
        m->proofs + at,
        m->start[hi] - at,
        &m->core->settings
    );
}

static void merge_solve(merge_t *m, unsigned n) {
    bool valid;
    if (n > 1) {
        if (merge_verify(m, 0, n, &valid) == C_KZG_OK && valid) {
            for (unsigned i = 0; i < n; i++)
                job_finish(m->jobs[i], verdict(m->jobs[i]->env, C_KZG_OK, true));
            return;
        }
        atomic_fetch_add(&m->core->failed_batches, 1);
    }
    for (unsigned i = 0; i < n; i++) {
        C_KZG_RET ret = merge_verify(m, i, i + 1, &valid);
        job_finish(m->jobs[i], verdict(m->jobs[i]->env, ret, valid));
    }
}

static const char *merge_shape(ErlNifEnv *env, const ERL_NIF_TERM *a, unsigned *cells) {
    unsigned nc, ni, np;
    if (!enif_get_list_length(env, a[0], &nc)) return "commitments_not_list";
    if (!enif_get_list_length(env, a[1], &ni)) return "cell_indices_not_list";
    if (!enif_get_list_length(env, a[2], cells)) return "cells_not_list";
    if (!enif_get_list_length(env, a[3], &np)) return "proofs_not_list";
    if (np != *cells || *cells != ni || ni != nc) return "expected_same_array_size";
    return NULL;
}

static const char *merge_read(merge_t *m, ErlNifEnv *env, const ERL_NIF_TERM *a, size_t at) {
    /* The stock binding reports a wrong commitment length as commitment_not_binary; keep that. */
    const char *bad = read_binaries(
        env, a[0], (uint8_t *)(m->commitments + at), 48, "commitment_not_binary", "commitment_not_binary"
    );
    if (bad == NULL) bad = read_indices(env, a[1], m->indices + at);
    if (bad == NULL)
        bad = read_binaries(
            env, a[2], (uint8_t *)(m->cells + at), BYTES_PER_CELL, "cells_value_not_binary", "invalid_cell_length"
        );
    if (bad == NULL)
        bad = read_binaries(
            env, a[3], (uint8_t *)(m->proofs + at), 48, "proof_not_binary", "invalid_proof_length"
        );
    return bad;
}

static void run_verify(core_t *core, job_t **jobs, unsigned n) {
    unsigned counts[MAX_COALESCED_JOBS];
    size_t total = 0;
    unsigned kept = 0;
    for (unsigned i = 0; i < n; i++) {
        const ERL_NIF_TERM *a;
        int arity;
        enif_get_tuple(jobs[i]->env, jobs[i]->args, &arity, &a);
        const char *bad = merge_shape(jobs[i]->env, a, &counts[kept]);
        if (bad != NULL) {
            job_finish(jobs[i], err(jobs[i]->env, bad));
            continue;
        }
        total += counts[kept];
        jobs[kept++] = jobs[i];
    }

    merge_t m = {.core = core};
    m.commitments = enif_alloc((total + 1) * sizeof(Bytes48));
    m.proofs = enif_alloc((total + 1) * sizeof(Bytes48));
    m.indices = enif_alloc((total + 1) * sizeof(uint64_t));
    m.cells = enif_alloc((total + 1) * sizeof(Cell));
    bool memory = m.commitments != NULL && m.proofs != NULL && m.indices != NULL && m.cells != NULL;

    unsigned ready = 0;
    for (unsigned i = 0; i < kept; i++) {
        const ERL_NIF_TERM *a;
        int arity;
        enif_get_tuple(jobs[i]->env, jobs[i]->args, &arity, &a);
        const char *bad = memory ? merge_read(&m, jobs[i]->env, a, m.start[ready]) : "out_of_memory";
        if (bad != NULL) {
            job_finish(jobs[i], err(jobs[i]->env, bad));
            continue;
        }
        m.start[ready + 1] = m.start[ready] + counts[i];
        m.jobs[ready++] = jobs[i];
    }
    merge_solve(&m, ready);

    enif_free(m.commitments);
    enif_free(m.proofs);
    enif_free(m.indices);
    enif_free(m.cells);
}

/* ---------------------------------------------------------------- queues (all called with core->mu held) */

static void lane_push(lane_t *lane, job_t *job) {
    job->next = NULL;
    if (lane->tail != NULL) lane->tail->next = job;
    else lane->head = job;
    lane->tail = job;
    lane->len++;
    if (job->op == OP_VERIFY_CELLS) lane->verify_cells++;
}

static job_t *lane_unlink(lane_t *lane, job_t *prev, job_t *job) {
    if (prev != NULL) prev->next = job->next;
    else lane->head = job->next;
    if (lane->tail == job) lane->tail = prev;
    lane->len--;
    if (job->op == OP_VERIFY_CELLS) lane->verify_cells--;
    return job;
}

/* Jobs that left a lane without running. They are answered or freed after core->mu is released. */
typedef struct {
    job_t *expired, *dropped;
} discard_t;

/* Claims a job that has just left its lane. Returns false if it must not run. */
static bool claim(core_t *core, job_t *job, discard_t *discard) {
    int expected = JOB_QUEUED;
    job_t **list;
    if (!atomic_compare_exchange_strong(&job->state, &expected, JOB_RUNNING)) {
        core->dropped++;
        list = &discard->dropped;
    } else if (job->has_deadline && enif_monotonic_time(ERL_NIF_USEC) > job->deadline) {
        core->expired++;
        list = &discard->expired;
    } else {
        return true;
    }
    job->next = *list;
    *list = job;
    return false;
}

static void finish_all(job_t *job, const char *reason) {
    while (job != NULL) {
        job_t *next = job->next;
        job_finish(job, err(job->env, reason));
        job = next;
    }
}

/* Takes the next job, plus the waiting verifications that are worth merging with it. */
static unsigned take(core_t *core, int pool, job_t **out, discard_t *discard) {
    int first = pool == 0 ? LANE_URGENT : LANE_BULK;
    int last = pool == 0 ? LANE_NORMAL : LANE_BULK;
    for (int l = first; l <= last; l++) {
        lane_t *lane = &core->lanes[l];
        while (lane->head != NULL) {
            job_t *job = lane_unlink(lane, NULL, lane->head);
            if (!claim(core, job, discard)) continue;
            out[0] = job;
            unsigned n = 1;
            if (job->op != OP_VERIFY_CELLS) return n;
            /* Leave a fair share for the workers that are idle right now, so a burst spreads over the cores
             * before it is merged. */
            unsigned share = lane->verify_cells / (core->idle[pool] + 1);
            uint64_t cells = job->cells;
            job_t *prev = NULL, *it = lane->head;
            while (it != NULL && n <= share && n < MAX_COALESCED_JOBS) {
                job_t *next = it->next;
                if (it->op != OP_VERIFY_CELLS) {
                    prev = it;
                } else {
                    if (cells + it->cells > core->max_batch_cells) break;
                    lane_unlink(lane, prev, it);
                    if (claim(core, it, discard)) {
                        cells += it->cells;
                        out[n++] = it;
                    }
                }
                it = next;
            }
            return n;
        }
    }
    return 0;
}

/* ---------------------------------------------------------------- engine lifetime */

static void core_unref(core_t *core) {
    if (atomic_fetch_sub(&core->refs, 1) != 1) return;
    free_trusted_setup(&core->settings);
    pthread_cond_destroy(&core->wake[0]);
    pthread_cond_destroy(&core->wake[1]);
    pthread_cond_destroy(&core->exited);
    pthread_mutex_destroy(&core->mu);
    enif_free(core);
}

static void core_stop(core_t *core) {
    pthread_mutex_lock(&core->mu);
    core->stop = true;
    pthread_cond_broadcast(&core->wake[0]);
    pthread_cond_broadcast(&core->wake[1]);
    pthread_mutex_unlock(&core->mu);
}

static void *worker(void *raw) {
    worker_arg_t arg = *(worker_arg_t *)raw;
    enif_free(raw);
    core_t *core = arg.core;
#ifdef __linux__
    /* On Linux a nice value belongs to one thread. Elsewhere it belongs to the process, so leave it alone. */
    if (core->nice[arg.pool] > 0) {
        id_t tid = (id_t)syscall(SYS_gettid);
        int base = getpriority(PRIO_PROCESS, tid);
        (void)setpriority(PRIO_PROCESS, tid, base + core->nice[arg.pool]);
    }
#endif
    job_t *jobs[MAX_COALESCED_JOBS];

    pthread_mutex_lock(&core->mu);
    while (!core->stop) {
        discard_t discard = {NULL, NULL};
        unsigned n = take(core, arg.pool, jobs, &discard);
        if (n == 0 && discard.expired == NULL && discard.dropped == NULL) {
            core->idle[arg.pool]++;
            pthread_cond_wait(&core->wake[arg.pool], &core->mu);
            core->idle[arg.pool]--;
            continue;
        }
        core->jobs += n;
        if (n > 1) core->merged_jobs += n;
        pthread_mutex_unlock(&core->mu);

        finish_all(discard.expired, "deadline_exceeded");
        finish_all(discard.dropped, "cancelled"); /* already cancelled, so this only frees them */
        if (n == 0) {
            /* Only cancelled or expired jobs were waiting. */
        } else if (jobs[0]->op == OP_VERIFY_CELLS) {
            run_verify(core, jobs, n);
        } else {
            const ERL_NIF_TERM *a;
            int arity;
            enif_get_tuple(jobs[0]->env, jobs[0]->args, &arity, &a);
            atomic_fetch_add(&core->lib_calls, 1);
            job_finish(jobs[0], OPS[jobs[0]->op].fn(jobs[0]->env, a, &core->settings));
        }

        pthread_mutex_lock(&core->mu);
    }
    /* Nobody will run what is still queued: tell the callers instead of leaving them waiting. */
    discard_t stranded = {NULL, NULL};
    for (int l = 0; l < LANES; l++) {
        while (core->lanes[l].head != NULL) {
            job_t *job = lane_unlink(&core->lanes[l], NULL, core->lanes[l].head);
            if (claim(core, job, &stranded)) {
                job->next = stranded.expired;
                stranded.expired = job;
            }
        }
    }
    pthread_mutex_unlock(&core->mu);
    finish_all(stranded.expired, "engine_stopped");
    finish_all(stranded.dropped, "cancelled");
    pthread_mutex_lock(&core->mu);
    core->live--;
    pthread_cond_broadcast(&core->exited);
    pthread_mutex_unlock(&core->mu);
    core_unref(core);
    return NULL;
}

static bool spawn(core_t *core, int pool) {
    worker_arg_t *arg = enif_alloc(sizeof(*arg));
    if (arg == NULL) return false;
    *arg = (worker_arg_t){.core = core, .pool = pool};
    pthread_attr_t attr;
    pthread_t tid;
    if (pthread_attr_init(&attr) != 0) {
        enif_free(arg);
        return false;
    }
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    atomic_fetch_add(&core->refs, 1);
    core->live++;
    int rc = pthread_create(&tid, &attr, worker, arg);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        core->live--;
        atomic_fetch_sub(&core->refs, 1);
        enif_free(arg);
        return false;
    }
    return true;
}

static void engine_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    engine_t *engine = obj;
    if (engine->core == NULL) return;
    core_stop(engine->core);
    core_unref(engine->core);
}

static void engine_owner_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *mon) {
    (void)env, (void)pid, (void)mon;
    core_stop(((engine_t *)obj)->core);
}

/* What c-kzg allocates for one trusted setup. libc owns it, so erlang:memory/0 cannot see it. */
static size_t setup_bytes(const KZGSettings *s) {
    size_t n = (3 * (size_t)FIELD_ELEMENTS_PER_EXT_BLOB + 2) * sizeof(fr_t);
    n += 2 * (size_t)FIELD_ELEMENTS_PER_BLOB * sizeof(g1_t);
    n += (size_t)CELLS_PER_EXT_BLOB * FIELD_ELEMENTS_PER_CELL * sizeof(g1_t);
    if (s->wbits != 0)
        n += CELLS_PER_EXT_BLOB * blst_p1s_mult_wbits_precompute_sizeof(s->wbits, FIELD_ELEMENTS_PER_CELL);
    return n;
}

/* ---------------------------------------------------------------- NIFs */

/* new(path, precompute, express, bulk, bulk_nice, max_queue, max_batch_cells). Dirty: loads the setup. */
static ERL_NIF_TERM new_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    ErlNifBinary path;
    unsigned long precompute;
    unsigned express, bulk, nice, max_queue, max_cells;
    if (!enif_inspect_iolist_as_binary(env, argv[0], &path)) return err(env, "bad_file_string_arg");
    if (!enif_get_ulong(env, argv[1], &precompute)) return err(env, "invalid_precompute_arg");
    if (!enif_get_uint(env, argv[2], &express) || express < 1 || express > MAX_THREADS ||
        !enif_get_uint(env, argv[3], &bulk) || bulk < 1 || bulk > MAX_THREADS ||
        !enif_get_uint(env, argv[4], &nice) || nice > 19 || !enif_get_uint(env, argv[5], &max_queue) ||
        max_queue < 1 || !enif_get_uint(env, argv[6], &max_cells) || max_cells < 1)
        return enif_make_badarg(env);

    char *name = enif_alloc(path.size + 1);
    if (name == NULL) return err(env, "out_of_memory");
    memcpy(name, path.data, path.size);
    name[path.size] = '\0';
    FILE *fp = fopen(name, "r");
    enif_free(name);
    if (fp == NULL) return err(env, "failed_to_open_file");

    core_t *core = enif_alloc(sizeof(*core));
    if (core == NULL) {
        fclose(fp);
        return err(env, "out_of_memory");
    }
    memset(core, 0, sizeof(*core));
    C_KZG_RET ret = load_trusted_setup_file(&core->settings, fp, precompute);
    fclose(fp);
    if (ret != C_KZG_OK) {
        enif_free(core);
        return kzg_err(env, ret);
    }
    core->settings_bytes = setup_bytes(&core->settings);
    core->max_queue = max_queue;
    core->max_batch_cells = max_cells;
    core->nice[1] = (int)nice;
    core->threads[0] = express;
    core->threads[1] = bulk;
    atomic_init(&core->refs, 1);
    pthread_mutex_init(&core->mu, NULL);
    pthread_cond_init(&core->wake[0], NULL);
    pthread_cond_init(&core->wake[1], NULL);
    pthread_cond_init(&core->exited, NULL);

    engine_t *engine = enif_alloc_resource(ENGINE_RT, sizeof(*engine));
    if (engine == NULL) {
        core_unref(core);
        return err(env, "out_of_memory");
    }
    memset(engine, 0, sizeof(*engine));
    engine->core = core;

    bool started = true;
    pthread_mutex_lock(&core->mu);
    for (int pool = 0; pool < 2; pool++)
        for (unsigned i = 0; started && i < core->threads[pool]; i++)
            started = spawn(core, pool);
    pthread_mutex_unlock(&core->mu);

    ErlNifPid self;
    enif_self(env, &self);
    if (!started || enif_monitor_process(env, engine, &self, &engine->owner) != 0) {
        enif_release_resource(engine); /* the destructor stops any threads that did start */
        return err(env, "failed_to_start_threads");
    }
    ERL_NIF_TERM term = enif_make_resource(env, engine);
    enif_release_resource(engine);
    return ok1(env, term);
}

/* submit(engine, op, args_tuple, lane, timeout_ms | -1) -> job | {error, reason} */
static ERL_NIF_TERM submit_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    engine_t *engine;
    char name[40];
    const ERL_NIF_TERM *a;
    int arity, lane, op = 0;
    long timeout;
    if (!enif_get_resource(env, argv[0], ENGINE_RT, (void **)&engine) ||
        !enif_get_atom(env, argv[1], name, sizeof(name), ERL_NIF_LATIN1) ||
        !enif_get_tuple(env, argv[2], &arity, &a) || !enif_get_int(env, argv[3], &lane) || lane < 0 ||
        lane >= LANES || !enif_get_long(env, argv[4], &timeout))
        return enif_make_badarg(env);
    while (op < NOPS && strcmp(OPS[op].name, name) != 0) op++;
    if (op == NOPS || OPS[op].arity != arity) return enif_make_badarg(env);

    job_t *job = enif_alloc_resource(JOB_RT, sizeof(*job));
    if (job == NULL) return err(env, "out_of_memory");
    memset(job, 0, sizeof(*job));
    atomic_init(&job->state, JOB_QUEUED);
    job->op = op;
    if (op == OP_VERIFY_CELLS) (void)enif_get_list_length(env, a[1], &job->cells);
    job->env = enif_alloc_env();
    if (job->env == NULL) {
        enif_release_resource(job);
        return err(env, "out_of_memory");
    }
    job->args = enif_make_copy(job->env, argv[2]); /* binaries above 64 bytes are shared, not copied */
    job->has_deadline = timeout >= 0;
    job->deadline = enif_monotonic_time(ERL_NIF_USEC) + (ErlNifTime)timeout * 1000;
    enif_self(env, &job->caller);
    (void)enif_monitor_process(env, job, &job->caller, &job->monitor);
    ERL_NIF_TERM term = enif_make_resource(env, job);

    core_t *core = engine->core;
    const char *refused = NULL;
    pthread_mutex_lock(&core->mu);
    if (core->stop) refused = "engine_stopped";
    else if (core->lanes[lane].len >= core->max_queue) refused = "busy";
    else {
        lane_push(&core->lanes[lane], job); /* the queue now owns the allocation reference */
        pthread_cond_signal(&core->wake[lane == LANE_BULK]);
    }
    pthread_mutex_unlock(&core->mu);
    if (refused == NULL) return term;
    (void)job_cancel(job);
    job_finish(job, err(job->env, refused)); /* cancelled, so nothing is sent: the caller reads the return value */
    return err(env, refused);
}

/* true: no message will ever arrive for this job. false: the answer is in the mailbox or about to be. */
static ERL_NIF_TERM cancel_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    job_t *job;
    if (!enif_get_resource(env, argv[0], JOB_RT, (void **)&job)) return enif_make_badarg(env);
    return atom(env, job_cancel(job) ? "true" : "false");
}

static ERL_NIF_TERM info_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    engine_t *engine;
    if (!enif_get_resource(env, argv[0], ENGINE_RT, (void **)&engine)) return enif_make_badarg(env);
    core_t *c = engine->core;
    pthread_mutex_lock(&c->mu);
    const struct {
        const char *key;
        uint64_t value;
    } kv[] = {
        {"setup_bytes", c->settings_bytes},
        {"express_threads", c->threads[0]},
        {"bulk_threads", c->threads[1]},
        {"live_threads", c->live},
        {"queued_urgent", c->lanes[LANE_URGENT].len},
        {"queued_normal", c->lanes[LANE_NORMAL].len},
        {"queued_bulk", c->lanes[LANE_BULK].len},
        {"jobs", c->jobs},
        {"library_calls", atomic_load(&c->lib_calls)},
        {"merged_jobs", c->merged_jobs},
        {"failed_batches", atomic_load(&c->failed_batches)},
        {"dropped", c->dropped},
        {"expired", c->expired},
    };
    pthread_mutex_unlock(&c->mu);
    ERL_NIF_TERM map = enif_make_new_map(env);
    for (size_t i = 0; i < sizeof(kv) / sizeof(kv[0]); i++)
        enif_make_map_put(env, map, atom(env, kv[i].key), enif_make_uint64(env, kv[i].value), &map);
    return map;
}

/* Waits until every worker has left. Dirty IO: it only sleeps. */
static ERL_NIF_TERM stop_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    engine_t *engine;
    if (!enif_get_resource(env, argv[0], ENGINE_RT, (void **)&engine)) return enif_make_badarg(env);
    core_t *core = engine->core;
    core_stop(core);
    pthread_mutex_lock(&core->mu);
    while (core->live > 0) pthread_cond_wait(&core->exited, &core->mu);
    pthread_mutex_unlock(&core->mu);
    return atom(env, "ok");
}

static int load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
    (void)priv, (void)info;
    /* Detached workers may outlive a purge of the module; keep their code mapped. */
    Dl_info self;
    if (dladdr((void *)&load, &self) == 0 || dlopen(self.dli_fname, RTLD_NOW | RTLD_NODELETE) == NULL) return 1;
    ErlNifResourceTypeInit engine = {.dtor = engine_dtor, .down = engine_owner_down};
    ErlNifResourceTypeInit job = {.dtor = job_dtor, .down = job_down};
    ENGINE_RT = enif_open_resource_type_x(env, "kzg_engine", &engine, ERL_NIF_RT_CREATE, NULL);
    JOB_RT = enif_open_resource_type_x(env, "kzg_engine_job", &job, ERL_NIF_RT_CREATE, NULL);
    return ENGINE_RT == NULL || JOB_RT == NULL;
}

static ErlNifFunc funcs[] = {
    {"new", 7, new_nif, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"submit", 5, submit_nif, 0},
    {"cancel", 1, cancel_nif, 0},
    {"info", 1, info_nif, 0},
    {"stop", 1, stop_nif, ERL_NIF_DIRTY_JOB_IO_BOUND},
};

ERL_NIF_INIT(Elixir.KZG.Engine.Native, funcs, load, NULL, NULL, NULL)
