# `src/provider/transport`

HTTP and JSON-RPC 2.0 transport primitives backing `src/provider/`.

## Modules

- **`http_simple.zig`** — HTTP client transport with connection and request timeouts, rate limiting, exponential backoff (`computeBackoffMs`), and `BoundedAllocatingWriter` enforcing a strict `10 MiB` (`max_response_bytes`) streaming response ceiling before allocating memory.
- **`json_rpc.zig`** — JSON-RPC 2.0 request/response serialization, standard `ErrorCode` definitions, and range/finite/integer-checked JSON numeric parsers (`parseJsonU64`, `parseJsonI32`).

## Invariants

- An attempt ends within `request_timeout_ms`, and its DNS, TCP and TLS part within `connection_timeout_ms`. Zero sets no limit. Retries, backoff and waiting for the rate limiter come on top. A single-threaded build cannot enforce either limit. A lookup inside the system resolver of a libc build ends only when the resolver returns.
- Enforcing a limit takes a worker thread. The first `HttpTransport` of a process therefore installs the no-op `SIGIO` and `SIGPIPE` handlers of `std.Io.Threaded`, which stay until the process exits.
- Untrusted RPC peer responses cannot trigger unbounded memory growth (`BoundedAllocatingWriter` is formally proved in `verify/lean/GuillotineVerify/MemoryAudit.lean` and `verify/smt/proofs/provider_bounded_writer_ceiling_safety.smt2`).
- Every allocation and cleanup path is OOM-swept in `test/fuzz/memory_oom_audit_fuzz.zig` and tracked in `MEMORY.md`.
