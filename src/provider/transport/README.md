# `src/provider/transport`

HTTP and JSON-RPC 2.0 transport primitives backing `src/provider/`.

## Modules

- **`http_simple.zig`** — HTTP client transport with rate limiting, exponential backoff (`computeBackoffMs`), and `BoundedAllocatingWriter` enforcing a strict `10 MiB` (`max_response_bytes`) streaming response ceiling before allocating memory.
- **`json_rpc.zig`** — JSON-RPC 2.0 request/response serialization, standard `ErrorCode` definitions, and range/finite/integer-checked JSON numeric parsers (`parseJsonU64`, `parseJsonI32`).

## Invariants

- Untrusted RPC peer responses cannot trigger unbounded memory growth (`BoundedAllocatingWriter` is formally proved in `verify/lean/GuillotineVerify/MemoryAudit.lean` and `verify/smt/proofs/provider_bounded_writer_ceiling_safety.smt2`).
- Every allocation and cleanup path is OOM-swept in `test/fuzz/memory_oom_audit_fuzz.zig` and tracked in `MEMORY.md`.
