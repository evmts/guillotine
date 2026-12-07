# Shadow verification

Build with `zig build shadow-verify`; run `zig-out/bin/shadow-verify fixtures.jsonl`.
Each JSON line is an independent Osaka frame with `code` and optional `calldata`
(byte arrays), `gas` (frame gas, default 100000), `slots` (32-byte key/value arrays),
and `block_hashes` (newest first). Caller/origin are 20 bytes of 0x11; contract is
20 bytes of 0x22, value and fees are zero, block number is 1, gas limit 1000000000.

All three engines run on isolated pre-state. Comparison includes success, output,
normalized gas, ordered log commitments, and witnessed storage diffs. MinimalEvm
has an independent rollback-aware log commitment. Subcalls and account queries
reject because this schema has no authenticated account witness. JSON parse errors,
empty input, incomplete witnesses and mismatches exit nonzero.

Divergence JSON identifies the engine/field and the verified kernel's exact final
pre-instruction PC, opcode and full stack. This is a final-frame diagnostic, not a
claim to identify the first divergent instruction in the optimized dispatch engine.

The appliance replays fixtures serially. It does not submit transactions, query RPC,
maintain cross-row state, or implement a sequencer's block ingestion protocol.
