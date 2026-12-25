// One c-kzg instance inside one WebAssembly memory. Synchronous, no platform
// APIs: it runs on a main thread, in any kind of worker, or in an edge isolate.
import {
  BYTES_PER_BLOB,
  BYTES_PER_CELL,
  BYTES_PER_COMMITMENT,
  BYTES_PER_FIELD_ELEMENT,
  BYTES_PER_PROOF,
  CELLS_PER_EXT_BLOB,
  G1_SETUP_BYTES,
  G2_SETUP_BYTES,
  TRUSTED_SETUP_BYTES,
} from "./constants.mjs";

const RETURN_CODES = ["C_KZG_OK", "C_KZG_BADARGS", "C_KZG_ERROR", "C_KZG_MALLOC"];
const PAGE = 65536;

export class KzgError extends Error {
  constructor(message, code) {
    super(message);
    this.name = "KzgError";
    this.code = code;
  }
}

export const abortError = (signal) => signal.reason ?? new DOMException("This operation was aborted", "AbortError");

function bytes(value, length, name) {
  if (!(value instanceof Uint8Array)) throw new TypeError(`Expected ${name} to be a Uint8Array`);
  if (value.length !== length) throw new TypeError(`Expected ${name} to be ${length} bytes`);
  return value;
}

function list(value, name) {
  if (!Array.isArray(value)) throw new TypeError(`Expected ${name} to be an array`);
  return value;
}

function sameLength(first, ...rest) {
  if (rest.some((other) => other.length !== first.length)) {
    throw new TypeError("Expected all input arrays to have the same length");
  }
}

// The C library takes uint64_t. A fraction or a negative number would convert to
// an unrelated index, so reject it here.
function cellIndex(value) {
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new TypeError("Expected each cell index to be a non-negative integer");
  }
  return value;
}

/** Checks arguments on the caller's thread, so bad input never reaches a worker. */
export const validate = {
  blobToKzgCommitment(blob) {
    bytes(blob, BYTES_PER_BLOB, "blob");
  },
  computeKzgProof(blob, z) {
    bytes(blob, BYTES_PER_BLOB, "blob");
    bytes(z, BYTES_PER_FIELD_ELEMENT, "zBytes");
  },
  computeBlobKzgProof(blob, commitment) {
    bytes(blob, BYTES_PER_BLOB, "blob");
    bytes(commitment, BYTES_PER_COMMITMENT, "commitmentBytes");
  },
  verifyKzgProof(commitment, z, y, proof) {
    bytes(commitment, BYTES_PER_COMMITMENT, "commitmentBytes");
    bytes(z, BYTES_PER_FIELD_ELEMENT, "zBytes");
    bytes(y, BYTES_PER_FIELD_ELEMENT, "yBytes");
    bytes(proof, BYTES_PER_PROOF, "proofBytes");
  },
  verifyBlobKzgProof(blob, commitment, proof) {
    bytes(blob, BYTES_PER_BLOB, "blob");
    bytes(commitment, BYTES_PER_COMMITMENT, "commitmentBytes");
    bytes(proof, BYTES_PER_PROOF, "proofBytes");
  },
  verifyBlobKzgProofBatch(blobs, commitments, proofs) {
    sameLength(list(blobs, "blobs"), list(commitments, "commitments"), list(proofs, "proofs"));
    blobs.forEach((blob) => bytes(blob, BYTES_PER_BLOB, "blob"));
    commitments.forEach((commitment) => bytes(commitment, BYTES_PER_COMMITMENT, "commitmentBytes"));
    proofs.forEach((proof) => bytes(proof, BYTES_PER_PROOF, "proofBytes"));
  },
  computeCells(blob) {
    bytes(blob, BYTES_PER_BLOB, "blob");
  },
  computeCellsAndKzgProofs(blob) {
    bytes(blob, BYTES_PER_BLOB, "blob");
  },
  recoverCellsAndKzgProofs(indices, cells) {
    sameLength(list(indices, "cellIndices"), list(cells, "cells"));
    indices.forEach(cellIndex);
    cells.forEach((cell) => bytes(cell, BYTES_PER_CELL, "cell"));
  },
  verifyCellKzgProofBatch(commitments, indices, cells, proofs) {
    sameLength(
      list(commitments, "commitments"),
      list(indices, "cellIndices"),
      list(cells, "cells"),
      list(proofs, "proofs"),
    );
    commitments.forEach((commitment) => bytes(commitment, BYTES_PER_COMMITMENT, "commitmentBytes"));
    indices.forEach(cellIndex);
    cells.forEach((cell) => bytes(cell, BYTES_PER_CELL, "cell"));
    proofs.forEach((proof) => bytes(proof, BYTES_PER_PROOF, "proofBytes"));
  },
};

function split(flat, size) {
  return Array.from({ length: flat.length / size }, (_, index) => flat.subarray(index * size, (index + 1) * size));
}

export class Engine {
  #exports;
  #arena = 0;
  #arenaSize = 0;
  #cursor = 0;
  #ready = false;

  constructor(instance) {
    this.#exports = instance.exports;
  }

  static async instantiate(source) {
    const module = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
    const engine = new Engine(await WebAssembly.instantiate(module));
    engine.#exports._initialize?.();
    return engine;
  }

  /** Validates and expands a trusted setup. This is the expensive start-up step. */
  loadTrustedSetup(setup, precompute = 0) {
    if (this.#ready) throw new KzgError("Error trusted setup is already loaded", "C_KZG_ERROR");
    bytes(setup, TRUSTED_SETUP_BYTES, "trustedSetup");
    if (!Number.isInteger(precompute) || precompute < 0 || precompute > 15) {
      throw new TypeError("Expected precompute to be an integer from 0 to 15");
    }
    const pointer = this.#exports.kz_malloc(setup.length);
    if (pointer === 0) throw new KzgError("Error loading trusted setup: C_KZG_MALLOC", "C_KZG_MALLOC");
    this.#memory().set(setup, pointer);
    const lagrange = pointer;
    const g2 = lagrange + G1_SETUP_BYTES;
    const monomial = g2 + G2_SETUP_BYTES;
    const code = this.#exports.kz_load(monomial, lagrange, g2, precompute);
    this.#exports.kz_free(pointer);
    this.#check(code, "Error loading trusted setup");
    this.#ready = true;
  }

  /**
   * Copies the whole linear memory after loadTrustedSetup. Between calls the
   * stack is empty and every C global lives in this memory, so another instance
   * of the same module that adopts the copy is ready to work at once.
   */
  snapshot({ shared = false } = {}) {
    if (!this.#ready) throw new KzgError("Load a trusted setup before taking a snapshot", "C_KZG_ERROR");
    if (this.#arena !== 0) this.#release();
    const memory = this.#memory();
    const copy = new Uint8Array(shared ? new SharedArrayBuffer(memory.length) : memory.length);
    copy.set(memory);
    return copy;
  }

  restore(snapshot) {
    if (this.#ready) throw new KzgError("Error trusted setup is already loaded", "C_KZG_ERROR");
    if (snapshot.length === 0 || snapshot.length % PAGE !== 0) {
      throw new KzgError("Snapshot is not a WebAssembly memory image", "C_KZG_BADARGS");
    }
    const { memory } = this.#exports;
    const missing = snapshot.length - memory.buffer.byteLength;
    if (missing < 0) throw new KzgError("Snapshot is smaller than a fresh instance", "C_KZG_BADARGS");
    if (missing > 0) memory.grow(missing / PAGE);
    this.#memory().set(snapshot);
    this.#ready = true;
  }

  get memoryBytes() {
    return this.#exports.memory.buffer.byteLength;
  }

  blobToKzgCommitment(blob) {
    validate.blobToKzgCommitment(blob);
    this.#begin(BYTES_PER_COMMITMENT + BYTES_PER_BLOB);
    const out = this.#reserve(BYTES_PER_COMMITMENT);
    const code = this.#exports.kz_blob_to_commitment(out, this.#put(blob));
    this.#check(code, "Failed to convert blob to commitment");
    return this.#take(out, BYTES_PER_COMMITMENT);
  }

  computeKzgProof(blob, z) {
    validate.computeKzgProof(blob, z);
    this.#begin(BYTES_PER_PROOF + 2 * BYTES_PER_FIELD_ELEMENT + BYTES_PER_BLOB);
    const proof = this.#reserve(BYTES_PER_PROOF);
    const y = this.#reserve(BYTES_PER_FIELD_ELEMENT);
    const code = this.#exports.kz_compute_proof(proof, y, this.#put(blob), this.#put(z));
    this.#check(code, "Failed to compute proof");
    return [this.#take(proof, BYTES_PER_PROOF), this.#take(y, BYTES_PER_FIELD_ELEMENT)];
  }

  computeBlobKzgProof(blob, commitment) {
    validate.computeBlobKzgProof(blob, commitment);
    this.#begin(BYTES_PER_PROOF + BYTES_PER_BLOB + BYTES_PER_COMMITMENT);
    const out = this.#reserve(BYTES_PER_PROOF);
    const code = this.#exports.kz_compute_blob_proof(out, this.#put(blob), this.#put(commitment));
    this.#check(code, "Error in computeBlobKzgProof");
    return this.#take(out, BYTES_PER_PROOF);
  }

  verifyKzgProof(commitment, z, y, proof) {
    validate.verifyKzgProof(commitment, z, y, proof);
    this.#begin(256);
    const ok = this.#flag();
    const code = this.#exports.kz_verify_proof(
      ok,
      this.#put(commitment),
      this.#put(z),
      this.#put(y),
      this.#put(proof),
    );
    this.#check(code, "Failed to verify KZG proof");
    return this.#readFlag(ok);
  }

  verifyBlobKzgProof(blob, commitment, proof) {
    validate.verifyBlobKzgProof(blob, commitment, proof);
    this.#begin(256 + BYTES_PER_BLOB);
    const ok = this.#flag();
    const code = this.#exports.kz_verify_blob_proof(ok, this.#put(blob), this.#put(commitment), this.#put(proof));
    this.#check(code, "Error in verifyBlobKzgProof");
    return this.#readFlag(ok);
  }

  verifyBlobKzgProofBatch(blobs, commitments, proofs) {
    validate.verifyBlobKzgProofBatch(blobs, commitments, proofs);
    this.#begin(256 + blobs.length * (BYTES_PER_BLOB + BYTES_PER_COMMITMENT + BYTES_PER_PROOF));
    const ok = this.#flag();
    const code = this.#exports.kz_verify_blob_batch(
      ok,
      this.#putAll(blobs, BYTES_PER_BLOB),
      this.#putAll(commitments, BYTES_PER_COMMITMENT),
      this.#putAll(proofs, BYTES_PER_PROOF),
      blobs.length,
    );
    this.#check(code, "Error in verifyBlobKzgProofBatch");
    return this.#readFlag(ok);
  }

  computeCells(blob) {
    validate.computeCells(blob);
    const size = CELLS_PER_EXT_BLOB * BYTES_PER_CELL;
    this.#begin(size + BYTES_PER_BLOB);
    const cells = this.#reserve(size);
    this.#check(this.#exports.kz_cells_and_proofs(cells, 0, this.#put(blob)), "Error in computeCells");
    return split(this.#take(cells, size), BYTES_PER_CELL);
  }

  /** The 128 cell proofs without the cells, which a transaction sidecar does not carry. */
  computeProofs(blob) {
    validate.computeCellsAndKzgProofs(blob);
    const size = CELLS_PER_EXT_BLOB * BYTES_PER_PROOF;
    this.#begin(size + BYTES_PER_BLOB);
    const proofs = this.#reserve(size);
    this.#check(this.#exports.kz_cells_and_proofs(0, proofs, this.#put(blob)), "Error in computeProofs");
    return split(this.#take(proofs, size), BYTES_PER_PROOF);
  }

  computeCellsAndKzgProofs(blob) {
    validate.computeCellsAndKzgProofs(blob);
    this.#begin(CELLS_PER_EXT_BLOB * (BYTES_PER_CELL + BYTES_PER_PROOF) + BYTES_PER_BLOB);
    const [cells, proofs] = this.#reserveCells();
    const code = this.#exports.kz_cells_and_proofs(cells, proofs, this.#put(blob));
    this.#check(code, "Error in computeCellsAndKzgProofs");
    return this.#takeCells(cells, proofs);
  }

  recoverCellsAndKzgProofs(indices, partial) {
    validate.recoverCellsAndKzgProofs(indices, partial);
    this.#begin(
      CELLS_PER_EXT_BLOB * (BYTES_PER_CELL + BYTES_PER_PROOF) + partial.length * (BYTES_PER_CELL + 8) + 8,
    );
    const [cells, proofs] = this.#reserveCells();
    const code = this.#exports.kz_recover(
      cells,
      proofs,
      this.#putIndices(indices),
      this.#putAll(partial, BYTES_PER_CELL),
      partial.length,
    );
    this.#check(code, "Error in recoverCellsAndKzgProofs");
    return this.#takeCells(cells, proofs);
  }

  verifyCellKzgProofBatch(commitments, indices, cells, proofs) {
    validate.verifyCellKzgProofBatch(commitments, indices, cells, proofs);
    this.#begin(256 + cells.length * (BYTES_PER_CELL + BYTES_PER_COMMITMENT + BYTES_PER_PROOF + 8));
    const ok = this.#flag();
    const code = this.#exports.kz_verify_cells(
      ok,
      this.#putAll(commitments, BYTES_PER_COMMITMENT),
      this.#putIndices(indices),
      this.#putAll(cells, BYTES_PER_CELL),
      this.#putAll(proofs, BYTES_PER_PROOF),
      cells.length,
    );
    this.#check(code, "Error in verifyCellKzgProofBatch");
    return this.#readFlag(ok);
  }

  // ---- memory ----------------------------------------------------------------

  // Always read the buffer afresh: memory.grow detaches the previous one.
  #memory() {
    return new Uint8Array(this.#exports.memory.buffer);
  }

  // Inputs and outputs of one call share an arena that is kept between calls.
  #begin(size) {
    if (!this.#ready) {
      throw new KzgError("Must run loadTrustedSetup before running any other c-kzg functions", "C_KZG_ERROR");
    }
    const needed = size + 64;
    if (needed > this.#arenaSize) {
      if (this.#arena !== 0) this.#release();
      this.#arena = this.#exports.kz_malloc(needed);
      if (this.#arena === 0) throw new KzgError("Error while allocating memory: C_KZG_MALLOC", "C_KZG_MALLOC");
      this.#arenaSize = needed;
    }
    this.#cursor = this.#arena;
  }

  #release() {
    this.#exports.kz_free(this.#arena);
    this.#arena = 0;
    this.#arenaSize = 0;
  }

  #reserve(size) {
    const pointer = (this.#cursor + 7) & ~7;
    if (pointer + size > this.#arena + this.#arenaSize) {
      throw new KzgError("Internal error: arena overflow", "C_KZG_ERROR");
    }
    this.#cursor = pointer + size;
    return pointer;
  }

  #put(value) {
    const pointer = this.#reserve(value.length);
    this.#memory().set(value, pointer);
    return pointer;
  }

  #putAll(values, size) {
    const pointer = this.#reserve(values.length * size);
    const memory = this.#memory();
    values.forEach((value, index) => memory.set(value, pointer + index * size));
    return pointer;
  }

  #putIndices(indices) {
    const pointer = this.#reserve(indices.length * 8);
    const view = new DataView(this.#exports.memory.buffer);
    indices.forEach((value, index) => view.setBigUint64(pointer + index * 8, BigInt(value), true));
    return pointer;
  }

  #take(pointer, size) {
    return this.#memory().slice(pointer, pointer + size);
  }

  #reserveCells() {
    return [
      this.#reserve(CELLS_PER_EXT_BLOB * BYTES_PER_CELL),
      this.#reserve(CELLS_PER_EXT_BLOB * BYTES_PER_PROOF),
    ];
  }

  #takeCells(cells, proofs) {
    return [
      split(this.#take(cells, CELLS_PER_EXT_BLOB * BYTES_PER_CELL), BYTES_PER_CELL),
      split(this.#take(proofs, CELLS_PER_EXT_BLOB * BYTES_PER_PROOF), BYTES_PER_PROOF),
    ];
  }

  #flag() {
    const pointer = this.#reserve(1);
    this.#memory()[pointer] = 0;
    return pointer;
  }

  #readFlag(pointer) {
    return this.#memory()[pointer] === 1;
  }

  #check(code, message) {
    if (code === 0) return;
    const name = RETURN_CODES[code] ?? `UNKNOWN (${code})`;
    throw new KzgError(`${message}: ${name}`, name);
  }
}
