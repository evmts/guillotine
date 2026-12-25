//! C entry point for the pairing check production EVM execution uses today
//! (`crypto.bn254.bn254Pairing`, called by precompiles/bn254_pairing.zig).
const bn254 = @import("bn254");

export fn zig_bn254_ecpairing(input: [*]const u8, len: usize) c_int {
    const ok = bn254.bn254Pairing(input[0..len]) catch return 2;
    return if (ok) 1 else 0;
}
