// Schedules c-kzg calls over a pool of WebAssembly instances.
//
// The first worker validates and expands the trusted setup once. Every further
// worker, and every replacement for a cancelled or crashed one, adopts a copy of
// that worker's finished memory, which costs a memcpy instead of a setup load.
import { abortError, KzgError, validate } from "./engine.mjs";
import { startThread } from "./node.mjs";

const CELLS_PER_SHARD = 64;
const BLOBS_PER_SHARD = 2;
// After this many urgent jobs in a row, one bulk job goes first.
const URGENT_BURST = 8;

const METHODS = {
  blobToKzgCommitment: { arity: 1, lane: "urgent" },
  computeKzgProof: { arity: 2, lane: "urgent" },
  computeBlobKzgProof: { arity: 2, lane: "urgent" },
  verifyKzgProof: { arity: 4, lane: "urgent" },
  verifyBlobKzgProof: { arity: 3, lane: "urgent" },
  verifyBlobKzgProofBatch: { arity: 3, lane: "urgent" },
  computeCells: { arity: 1, lane: "bulk" },
  computeCellsAndKzgProofs: { arity: 1, lane: "bulk" },
  recoverCellsAndKzgProofs: { arity: 2, lane: "bulk" },
  verifyCellKzgProofBatch: { arity: 4, lane: "urgent" },
};

// Copies now, so the caller may reuse its buffers at once, and so a small view
// never drags the large buffer behind it through structured clone.
function pack(value) {
  if (value instanceof Uint8Array) return new Uint8Array(value);
  if (!Array.isArray(value) || !(value[0] instanceof Uint8Array)) return value;
  const size = value[0].length;
  const flat = new Uint8Array(size * value.length);
  value.forEach((item, index) => flat.set(item, index * size));
  return { flat, size, count: value.length };
}

const buffersIn = (args) => args.map((arg) => (arg?.flat ?? arg)?.buffer).filter((b) => b instanceof ArrayBuffer);

function startWebWorker() {
  // Bundlers recognise exactly this expression.
  const worker = new Worker(new URL("./worker.mjs", import.meta.url), { type: "module" });
  return {
    post: (message, transfer) => worker.postMessage(message, transfer),
    onMessage: (listener) => worker.addEventListener("message", ({ data }) => listener(data)),
    onFailure: (listener) =>
      worker.addEventListener("error", (event) => {
        event.preventDefault?.();
        listener(event.message || "worker failed to start");
      }),
    stop: () => worker.terminate(),
    // Bun has ref and unref, browsers need neither.
    hold: (busy) => (busy ? worker.ref?.() : worker.unref?.()),
  };
}

const startWorker = async () => (typeof globalThis.Worker === "function" ? startWebWorker() : startThread());

class Member {
  static #nextId = 1;
  #pending = new Map();
  #link;
  job = null;
  dead = false;
  onDeath = undefined;

  static async start(boot) {
    const member = new Member();
    member.#link = await startWorker();
    member.#link.onMessage(({ id, result, error }) => {
      const waiter = member.#pending.get(id);
      member.#pending.delete(id);
      member.#link.hold(member.#pending.size > 0);
      if (!waiter) return;
      if (!error) return waiter.resolve(result);
      if (error.fatal) member.kill(`worker trapped: ${error.message}`);
      waiter.reject(
        error.name === "TypeError" ? new TypeError(error.message) : new KzgError(error.message, error.code ?? "C_KZG_ERROR"),
      );
    });
    member.#link.onFailure((message) => member.kill(message));
    member.booted = await member.call({ type: "boot", ...boot });
    return member;
  }

  call(message, transfer) {
    const id = Member.#nextId++;
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject });
      this.#link.hold(true);
      this.#link.post({ id, ...message }, transfer);
    });
  }

  kill(message, reason) {
    if (this.dead) return;
    this.dead = true;
    this.#link.stop();
    for (const { reject } of this.#pending.values()) reject(reason ?? new KzgError(message, "WORKER_LOST"));
    this.#pending.clear();
    this.onDeath?.(this);
  }
}

export class KzgPool {
  #boot;
  #size;
  #members = new Set();
  #starting = 0;
  #lanes = { urgent: [], bulk: [] };
  #urgentInARow = 0;
  #closed = false;

  constructor(first, boot, size) {
    this.#boot = boot;
    this.#size = size;
    this.#adopt(first);
  }

  static async create({ module, setup, precompute, snapshot, size }) {
    const shared = typeof SharedArrayBuffer === "function" && globalThis.crossOriginIsolated !== false;
    const first = await Member.start(snapshot ? { module, snapshot } : { module, setup, precompute, shared });
    const image = snapshot ?? first.booted.snapshot;
    return new KzgPool(first, { module, snapshot: image }, size);
  }

  get size() {
    return this.#size;
  }

  get workers() {
    return this.#members.size;
  }

  /** The finished memory image. Persist it to skip the setup load next time. */
  get snapshot() {
    return this.#boot.snapshot;
  }

  close() {
    this.#closed = true;
    const reason = new KzgError("The KZG pool is closed", "POOL_CLOSED");
    for (const lane of Object.values(this.#lanes)) lane.splice(0).forEach((job) => job.settle.reject(reason));
    for (const member of [...this.#members]) member.kill("closed", reason);
  }

  submit(method, args, { signal, lane }) {
    if (this.#closed) return Promise.reject(new KzgError("The KZG pool is closed", "POOL_CLOSED"));
    if (signal?.aborted) return Promise.reject(abortError(signal));
    return new Promise((resolve, reject) => {
      const job = { method, args: args.map(pack), settle: { resolve, reject }, member: null };
      const onAbort = () => this.#cancel(job, lane, abortError(signal));
      signal?.addEventListener("abort", onAbort, { once: true });
      job.done = () => signal?.removeEventListener("abort", onAbort);
      this.#lanes[lane].push(job);
      this.#dispatch();
    });
  }

  // A queued job is dropped. A running one cannot be interrupted inside C code,
  // so its worker is stopped and replaced from the snapshot.
  #cancel(job, lane, reason) {
    job.done();
    const queue = this.#lanes[lane];
    const position = queue.indexOf(job);
    if (position >= 0) queue.splice(position, 1);
    job.settle.reject(reason);
    job.member?.kill("cancelled", reason);
  }

  #next() {
    const { urgent, bulk } = this.#lanes;
    const bulkTurn = urgent.length === 0 || (bulk.length > 0 && this.#urgentInARow >= URGENT_BURST);
    this.#urgentInARow = bulkTurn ? 0 : this.#urgentInARow + 1;
    return bulkTurn ? bulk.shift() : urgent.shift();
  }

  #dispatch() {
    for (const member of this.#members) {
      if (member.job) continue;
      const job = this.#next();
      if (!job) return;
      this.#run(member, job);
    }
    const waiting = this.#lanes.urgent.length + this.#lanes.bulk.length;
    const room = this.#size - this.#members.size - this.#starting;
    for (let n = Math.min(waiting - this.#starting, room); n > 0; n--) this.#grow();
  }

  async #run(member, job) {
    member.job = job;
    job.member = member;
    try {
      const { method, args } = job;
      job.settle.resolve(await member.call({ type: "run", method, args }, buffersIn(args)));
    } catch (error) {
      job.settle.reject(error);
    } finally {
      job.done();
      job.member = null;
      member.job = null;
      if (!this.#closed) this.#dispatch();
    }
  }

  async #grow() {
    this.#starting++;
    try {
      const member = await Member.start(this.#boot);
      this.#starting--;
      if (this.#closed) return member.kill("closed");
      if (!member.dead) this.#adopt(member);
      this.#dispatch();
    } catch (error) {
      this.#starting--;
      // With no worker left, nothing else will ever settle the queue.
      if (this.#members.size > 0 || this.#starting > 0) return;
      for (const lane of Object.values(this.#lanes)) lane.splice(0).forEach((job) => job.settle.reject(error));
    }
  }

  #adopt(member) {
    member.onDeath = () => {
      this.#members.delete(member);
      if (!this.#closed) this.#dispatch();
    };
    this.#members.add(member);
  }
}

/** The c-kzg function set with promises, plus sharding and transaction sidecars. */
export class Kzg {
  #pool;

  constructor(pool, engine) {
    this.#pool = pool;
    /** "native" or "wasm" */
    this.engine = engine;
  }

  get pool() {
    return this.#pool;
  }

  close() {
    this.#pool.close();
  }

  #call(method, args, options = {}) {
    return this.#pool.submit(method, args, { signal: options.signal, lane: options.lane ?? METHODS[method].lane });
  }

  // c-kzg answers a batch with one boolean, so a batch may be cut into shards that
  // are checked independently. Any shard error rejects the whole call.
  async #verifyShards(method, columns, perShard, options) {
    const count = columns[0].length;
    const shards = Math.max(1, Math.min(this.#pool.size, Math.floor(count / perShard)));
    const cut = (index) => Math.round((index * count) / shards);
    const answers = await Promise.all(
      Array.from({ length: shards }, (_, i) =>
        this.#call(method, columns.map((column) => column.slice(cut(i), cut(i + 1))), options),
      ),
    );
    return answers.every(Boolean);
  }

  async verifyCellKzgProofBatch(commitments, cellIndices, cells, proofs, options) {
    validate.verifyCellKzgProofBatch(commitments, cellIndices, cells, proofs);
    const columns = [commitments, cellIndices, cells, proofs];
    return this.#verifyShards("verifyCellKzgProofBatch", columns, CELLS_PER_SHARD, options);
  }

  async verifyBlobKzgProofBatch(blobs, commitments, proofs, options) {
    validate.verifyBlobKzgProofBatch(blobs, commitments, proofs);
    return this.#verifyShards("verifyBlobKzgProofBatch", [blobs, commitments, proofs], BLOBS_PER_SHARD, options);
  }

  /**
   * Builds the KZG part of a post-Fusaka blob transaction: one commitment, one
   * versioned hash and 128 cell proofs per blob, in blob order.
   */
  async createSidecar(blobs, options = {}) {
    if (!Array.isArray(blobs) || blobs.length === 0) throw new TypeError("Expected blobs to be a non-empty array");
    blobs.forEach((blob) => validate.blobToKzgCommitment(blob));
    let finished = 0;
    const parts = await Promise.all(
      blobs.map(async (blob) => {
        const part = await this.#pool.submit("sidecar", [blob], { signal: options.signal, lane: options.lane ?? "bulk" });
        options.onProgress?.(++finished, blobs.length);
        return part;
      }),
    );
    const commitments = parts.map((part) => part.commitment);
    return {
      wrapperVersion: 1,
      blobs,
      commitments,
      cellProofs: parts.flatMap((part) => part.proofs),
      versionedHashes: await Promise.all(commitments.map(versionedHash)),
    };
  }
}

for (const [method, { arity }] of Object.entries(METHODS)) {
  if (Object.hasOwn(Kzg.prototype, method)) continue;
  Kzg.prototype[method] = async function (...args) {
    const inputs = args.slice(0, arity);
    validate[method](...inputs);
    const { signal, lane } = args[arity] ?? {};
    return this.pool.submit(method, inputs, { signal, lane: lane ?? METHODS[method].lane });
  };
}

async function versionedHash(commitment) {
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", commitment));
  hash[0] = 1;
  return hash;
}
