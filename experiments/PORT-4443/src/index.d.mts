export const BYTES_PER_BLOB: 131072;
export const BYTES_PER_COMMITMENT: 48;
export const BYTES_PER_PROOF: 48;
export const BYTES_PER_FIELD_ELEMENT: 32;
export const BYTES_PER_CELL: 2048;
export const FIELD_ELEMENTS_PER_BLOB: 4096;
export const FIELD_ELEMENTS_PER_CELL: 64;
export const CELLS_PER_EXT_BLOB: 128;
export const TRUSTED_SETUP_BYTES: 399456;

export class KzgError extends Error {
  code: "C_KZG_BADARGS" | "C_KZG_ERROR" | "C_KZG_MALLOC" | "WORKER_LOST" | "POOL_CLOSED" | "SNAPSHOT" | "ASSET";
}

export interface Snapshot {
  image: Uint8Array;
  /** SHA-256 of the image, recorded when it was exported. */
  digest: string;
}

export interface SetupOptions {
  /** c-kzg window size, 0 to 15. A larger value uses more memory and makes cell proofs faster. */
  precompute?: number;
  trustedSetup?: Uint8Array;
  wasm?: BufferSource | WebAssembly.Module;
  snapshot?: Snapshot;
}

export interface CallOptions {
  /** Aborting drops a queued call and stops a running one. */
  signal?: AbortSignal;
  /** Urgent calls overtake bulk calls in the queue. */
  lane?: "urgent" | "bulk";
}

export type CellsAndProofs = [cells: Uint8Array[], proofs: Uint8Array[]];

/** The KZG part of an EIP-7594 blob transaction, in wire order. */
export interface Sidecar {
  wrapperVersion: 1;
  blobs: Uint8Array[];
  commitments: Uint8Array[];
  /** 128 proofs for blob 0, then 128 for blob 1, and so on. */
  cellProofs: Uint8Array[];
  versionedHashes: Uint8Array[];
}

export interface Kzg {
  /** Which engine runs the calls: a prebuilt addon where one fits, else WebAssembly. */
  readonly engine: "native" | "wasm";
  readonly pool: { readonly size: number; readonly workers: number };
  blobToKzgCommitment(blob: Uint8Array, options?: CallOptions): Promise<Uint8Array>;
  computeKzgProof(blob: Uint8Array, z: Uint8Array, options?: CallOptions): Promise<[proof: Uint8Array, y: Uint8Array]>;
  computeBlobKzgProof(blob: Uint8Array, commitment: Uint8Array, options?: CallOptions): Promise<Uint8Array>;
  verifyKzgProof(
    commitment: Uint8Array, z: Uint8Array, y: Uint8Array, proof: Uint8Array, options?: CallOptions,
  ): Promise<boolean>;
  verifyBlobKzgProof(
    blob: Uint8Array, commitment: Uint8Array, proof: Uint8Array, options?: CallOptions,
  ): Promise<boolean>;
  verifyBlobKzgProofBatch(
    blobs: Uint8Array[], commitments: Uint8Array[], proofs: Uint8Array[], options?: CallOptions,
  ): Promise<boolean>;
  computeCells(blob: Uint8Array, options?: CallOptions): Promise<Uint8Array[]>;
  computeCellsAndKzgProofs(blob: Uint8Array, options?: CallOptions): Promise<CellsAndProofs>;
  recoverCellsAndKzgProofs(cellIndices: number[], cells: Uint8Array[], options?: CallOptions): Promise<CellsAndProofs>;
  verifyCellKzgProofBatch(
    commitments: Uint8Array[], cellIndices: number[], cells: Uint8Array[], proofs: Uint8Array[], options?: CallOptions,
  ): Promise<boolean>;
  createSidecar(
    blobs: Uint8Array[],
    options?: CallOptions & { onProgress?: (finished: number, total: number) => void },
  ): Promise<Sidecar>;
  close(): void;
}

/** The same functions as today's binding, synchronous, on the calling thread. */
export interface Engine {
  readonly memoryBytes: number;
  blobToKzgCommitment(blob: Uint8Array): Uint8Array;
  computeKzgProof(blob: Uint8Array, z: Uint8Array): [proof: Uint8Array, y: Uint8Array];
  computeBlobKzgProof(blob: Uint8Array, commitment: Uint8Array): Uint8Array;
  verifyKzgProof(commitment: Uint8Array, z: Uint8Array, y: Uint8Array, proof: Uint8Array): boolean;
  verifyBlobKzgProof(blob: Uint8Array, commitment: Uint8Array, proof: Uint8Array): boolean;
  verifyBlobKzgProofBatch(blobs: Uint8Array[], commitments: Uint8Array[], proofs: Uint8Array[]): boolean;
  computeCells(blob: Uint8Array): Uint8Array[];
  computeProofs(blob: Uint8Array): Uint8Array[];
  computeCellsAndKzgProofs(blob: Uint8Array): CellsAndProofs;
  recoverCellsAndKzgProofs(cellIndices: number[], cells: Uint8Array[]): CellsAndProofs;
  verifyCellKzgProofBatch(
    commitments: Uint8Array[], cellIndices: number[], cells: Uint8Array[], proofs: Uint8Array[],
  ): boolean;
}

export function createKzg(
  options?: SetupOptions & {
    /** Most worker threads to start. Default: one per core, at most 8. */
    workers?: number;
    engine?: "auto" | "native" | "wasm";
  },
): Promise<Kzg>;
export function createEngine(options?: SetupOptions): Promise<Engine>;
export function exportSnapshot(kzg: Kzg): Promise<Snapshot>;
export function sha256(bytes: Uint8Array): Promise<string>;
