# Witnessed frame guest

`zig build fault-proof-riscv` installs a stripped RV32 freestanding ELF, compiled
in ReleaseSmall, plus `zig-out/lib/libfault-proof-riscv.a` for linking public ABI
symbols into platform runtimes. `fault_proof_execute` is a callable C ABI entry, not a bootloader.
The embedding VM supplies aligned, disjoint workspace, witness and result buffers.
Query workspace size/alignment through the exported functions. The caller must
validate pointer ranges before entering this trusted buffer ABI.

`witness.zig` specifies the canonical big-endian GFPW v1 preimage. Authenticate its
hash against the dispute input before accepting the claim. Slots are strictly
ordered, initially cold, and complete for every accessed persistent key. Missing
slots and in-range block hashes reject. Each invocation is an independent Osaka
frame, with fresh transient storage and no subcalls or account reads. No state
root or Merkle proof validation is implied by hashing the witness.

`guest.zig` calls the original Zean-lifted kernel directly. The 25 concrete host
adapters are tested but not Zean-proved. Unsupported host operations, capacity
limits and malformed witnesses reject with a zero claim. Revert/exception paths
roll back storage, logs and refunds. See the guide for integration boundaries.

Run `zig build test-fault-proof test-shadow-verify` for guest unit and three-engine
integration tests. The guest owns no heap allocations; the caller owns Workspace.
