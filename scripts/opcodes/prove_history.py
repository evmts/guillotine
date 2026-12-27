"""Ancestor windows, blob indices and fee reservation on canonical fork schedules."""

import re

from prove_admission import U64, U256, WORDS
from prove_paths import required
from prove_words import prove, source


def history(ffi, evm):
    info = source("block/block_info.zig")
    context = source("instructions/handlers_context.zig")
    required(context, "if (std.math.cast(u64, block_number)) |requested| self.getEvm().get_block_hash(requested)")
    required(evm, "return block_info_mod.recentBlockHash(self.block_info.block_hashes, self.block_info.number, block_number);")
    required(info, "if (requested >= current) return null; const age = current - @as(u64, @intCast(requested));")
    required(info, "const index: usize = @intCast(age - 1); if (index >= hashes.len) return null; return hashes[index];")
    required(ffi, "if (block_number >= current or current - block_number > max_block_hashes)")
    required(ffi, "const index: usize = @intCast(current - 1 - block_number);")
    size = int(re.search(r"pub const max_block_hashes: usize = (\d+);", ffi)[1])
    limit = int(re.search(r"if \(age > (\d+)\) return null;", info)[1])
    # x current height, y full-width operand, z populated entries.
    domain = f"(and {WORDS} (< x {U64}) (<= z {size}))"
    valid = "(and (< y x) (<= x (+ y 256)))"
    prove("BLOCKHASH range, setter and lookup agree", f"""
        (let ((age (- x y)) (written (- x 1 y)) (expected {valid}))
          (let ((available (and (< y {U64}) (< y x) (<= age {limit}) (< (- age 1) z))))
            (and (= (and (< y x) (<= age {size})) expected)
                 (= available (and expected (<= x (+ y z))))
                 (=> expected (and (<= 0 written) (< written 256)
                                   (= (+ y 1 written) x) (= written (- age 1)))))))""", domain, integer=True)
    prove("BLOCKHASH truncating the operand", f"""
        (= {valid} (and (< (mod y {U64}) x) (<= x (+ (mod y {U64}) 256))))""",
          domain, negative=True, integer=True)
    required(ffi, "@memcpy(grown[0..previous.len], previous); "
                  "@memset(grown[previous.len..], @as([32]u8, @splat(0)));")
    # x previous length, y a new index beyond the end, z observed position.
    prove("BLOCKHASH growth partitions prefix, gap and replacement", """
        (let ((old (< z x)) (gap (and (>= z x) (< z y))) (new (= z y)))
          (= (+ (ite old 1 0) (ite gap 1 0) (ite new 1 0)) (ite (< z (+ y 1)) 1 0)))""",
          "(and (<= 0 x) (<= x y) (< y 256) (<= 0 z))", integer=True)


def blobs(ffi, evm):
    eips = source("eips_and_hardforks/eips.zig")
    tx = source("tx_runner.zig")
    schedules = source("chains/blob_schedule.zig")
    required(evm, "if (index >= self.context.blob_versioned_hashes.len) return null; "
                  "const idx = @as(usize, @intCast(index)); return self.context.blob_versioned_hashes[idx];")
    required(ffi, ".blob_hashes = if (p.tx_type == 3) ext.blob_hashes else &.{},")
    required(tx, "vm.context.blob_versioned_hashes = tx.blob_hashes;")
    prove("BLOBHASH index fits LP64 before conversion",
          f"(=> (< x y) (= (mod x {U64}) x))", f"(and {WORDS} (< y {U64}))", integer=True)
    required(eips, "if (blob_versioned_hashes.len == 0) return BlobValidationError.NoBlobs;")
    required(eips, "if (blob_versioned_hashes.len > max_blobs) return BlobValidationError.TooManyBlobs;")
    required(eips, "if (self.is_eip_active(7594) and blob_versioned_hashes.len > MAX_BLOBS_PER_TX)")
    cap = int(re.search(r"pub const MAX_BLOBS_PER_TX: usize = (\d+);", eips)[1])
    for fork, expected in [("CANCUN", 6), ("PRAGUE", 9), ("OSAKA", 6)]:
        entry = schedules.split("pub const " + fork + " =", 1)[1].split(";", 1)[0]
        maximum = int(re.search(r"\.max = (\d+)", entry)[1])
        gate = f"(<= x {cap})" if fork == "OSAKA" else "true"
        prove(fork + " blob count",
              f"(= (and (distinct x 0) (<= x {maximum}) {gate}) (and (<= 1 x) (<= x {expected})))",
              f"(and (<= 0 x) (< x {U64}))", integer=True)
        if fork == "OSAKA":
            prove("Osaka ignoring transaction cap", f"(=> (<= x {maximum}) (<= x {expected}))",
                  "(>= x 1)", negative=True, integer=True)
    required(tx, "if (cap < vm.block_info.blob_base_fee) return error.MaxFeePerBlobGasBelowBlobBaseFee;")
    required(tx, "std.math.mul(u256, blob_gas, cap) catch return error.InsufficientBalance")
    required(tx, "std.math.add(u256, max_gas_cost, max_blob_fee) catch return error.InsufficientBalance;")
    unit = int(re.search(r"tx.blob_hashes.len\) \* ([\d_]+);", tx)[1])
    # x fee cap, y blob base fee, z reserved execution fee. No transfer.
    for count in range(1, 10):
        prove(f"{count} blob fee reservation", f"""
            (let ((reserve (* {unit*count} x)) (charged (* {131072*count} y)))
              (and (= (and (< reserve {U256}) (< (+ reserve z) {U256}))
                      (< (+ (* {131072*count} x) z) {U256}))
                   (=> (< (+ reserve z) {U256}) (and (<= charged reserve) (< (+ charged z) {U256})))))""",
              f"(and {WORDS} (<= y x))", integer=True)


if __name__ == "__main__":
    api = source("evm_c_api.zig")
    implementation = source("evm.zig")
    history(api, implementation)
    blobs(api, implementation)
