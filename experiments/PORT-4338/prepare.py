#!/usr/bin/env python3
"""Make a build tree for the PORT-4338 comparator without touching the repository.

    python3 prepare.py REPO TREE [--defects]

Copies REPO to TREE (which must not exist), adds gx_bridge.zig next to the original
World Chain bridge, and writes TREE's comparator crate with the original's dependency
lock. `--defects` also compiles in the seeded defects below; the environment variable
PORT_4338_DEFECT selects one at run time and 0 or unset selects none.
"""

import pathlib
import re
import shutil
import sys

HERE = pathlib.Path(__file__).resolve().parent
L1 = "src/layer2/optimism/l1_block_info.zig"
LZ = "src/layer2/optimism/fast_lz.zig"
EX = "src/layer2/executor.zig"
OP = "src/chains/op_host_common.zig"

# name, file, original text, defective text. `on(N)` is true when defect N is selected.
DEFECTS = [
    ("operator fee uses the Isthmus divisor", L1,
     "const product = if (spec_id.isAtLeast(.JOVIAN))", "const product = if (spec_id.isAtLeast(.JOVIAN) and !on(1))"),
    ("operator fee constant read as 32 bits", L1,
     "info.operator_fee_constant = extractScalar(operator, constants.OPERATOR_FEE_CONSTANT_OFFSET, 8);",
     "info.operator_fee_constant = extractScalar(operator, constants.OPERATOR_FEE_CONSTANT_OFFSET, 8) & (if (on(2)) @as(u256, 0xffffffff) else std.math.maxInt(u256));"),
    ("L1 base fee scalar read as 16 bits", L1,
     "info.l1_base_fee_scalar = extractScalar(fee_scalars, constants.BASE_FEE_SCALAR_OFFSET, 4);",
     "info.l1_base_fee_scalar = extractScalar(fee_scalars, constants.BASE_FEE_SCALAR_OFFSET, 4) & (if (on(3)) @as(u256, 0xffff) else std.math.maxInt(u256));"),
    ("FastLZ match window off by one", LZ,
     "if (distance < 8192 and", "if (distance < @as(u32, if (on(4)) 8191 else 8192) and"),
    ("FastLZ long match charged two bytes", LZ,
     "if (adjusted_l % 262 >= 6) 3", "if (adjusted_l % 262 >= @as(u64, if (on(5)) 7 else 6)) 3"),
    ("tip not capped by the maximum fee", EX,
     "const effective = @min(d.max_fee_per_gas, base_fee +| d.max_priority_fee_per_gas);",
     "const effective = if (on(6)) base_fee +| @min(d.max_priority_fee_per_gas, d.max_fee_per_gas) else @min(d.max_fee_per_gas, base_fee +| d.max_priority_fee_per_gas);"),
    ("balance check ignores the maximum fee", EX,
     "const reserved = @as(u512, tx.gas_limit) * tx.fee.cap() + tx.value + extra;",
     "const reserved = @as(u512, tx.gas_limit) * (if (on(7)) price else tx.fee.cap()) + tx.value + extra;"),
    ("stale nonce accepted", EX,
     "if (tx.nonce < before.nonce) return error.NonceTooLow;", "if (tx.nonce < before.nonce and !on(8)) return error.NonceTooLow;"),
    ("refund kept after a revert", OP,
     "(if (res.success) self.vm.gas_refund_counter else 0)", "(if (res.success or on(9)) self.vm.gas_refund_counter else 0)"),
    ("storage refunds dropped", OP,
     "const refund = eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);",
     "const refund = if (on(10)) 0 else eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);"),
    ("calldata floor not applied", OP,
     "@max(used_before_refund - refund, valid.floor)", "@max(used_before_refund - refund, if (on(11)) 0 else valid.floor)"),
    ("transient storage survives the transaction", OP,
     "defer self.database.clear_transient_storage();", "defer if (!on(12)) self.database.clear_transient_storage();"),
    ("coinbase not warm at start", OP,
     "pre_warm_transaction_addresses(&vm.access_list, tx.sender, tx.to, coinbase);",
     "pre_warm_transaction_addresses(&vm.access_list, tx.sender, tx.to, if (on(13)) tx.sender else coinbase);"),
    ("access list keys not charged", OP,
     "gas +|= @as(u128, executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;",
     "gas +|= @as(u128, if (on(14)) 0 else executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;"),
    ("return data lost on revert", OP,
     "if (res.output.len > 0) self.frame_output", "if (res.output.len > 0 and (res.success or !on(15))) self.frame_output"),
    ("control: equivalent rewrite, not a defect", EX,
     "const prepaid = @as(u512, tx.gas_limit) * price + extra;",
     "const prepaid = if (on(16)) extra + price * @as(u512, tx.gas_limit) else @as(u512, tx.gas_limit) * price + extra;"),
]

HOOK = '''
/// PORT-4338 seeded defect selector. Never part of a production build.
pub fn on(comptime n: u32) bool {
    const S = struct {
        var selected: ?u32 = null;
    };
    const chosen = S.selected orelse blk: {
        const text = std.c.getenv("PORT_4338_DEFECT") orelse break :blk 0;
        break :blk std.fmt.parseInt(u32, std.mem.span(text), 10) catch 0;
    };
    S.selected = chosen;
    return chosen == n;
}
'''


def swap(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"{path}: expected exactly one occurrence of: {old}")
    path.write_text(text.replace(old, new))


def seed_defects(tree):
    used = set()
    for _, name, old, new in DEFECTS:
        swap(tree / name, old, new)
        used.add(name)
    (tree / L1).write_text((tree / L1).read_text() + HOOK)
    links = {LZ: '@import("l1_block_info.zig").on', EX: '@import("optimism/l1_block_info.zig").on',
             OP: "evm.layer2.optimism.l1_block_info.on"}
    for name in used - {L1}:
        path = tree / name
        path.write_text(path.read_text() + f"\nconst on = {links[name]};\n")


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    flags = [a for a in sys.argv[1:] if a.startswith("--")]
    if len(args) != 2 or any(f != "--defects" for f in flags):
        sys.exit(__doc__)
    repo, tree = map(pathlib.Path, args)
    if tree.exists():
        sys.exit(f"{tree} already exists")
    skip = shutil.ignore_patterns("zig-out", ".zig-cache", "target", "node_modules", ".jj", ".git")
    shutil.copytree(repo, tree, ignore=skip, symlinks=True)

    chain = tree / "bench/chains/worldchain"
    shutil.copy(HERE / "gx_bridge.zig", chain / "gx_bridge.zig")
    bridge = chain / "guillotine_worldchain_bridge.zig"
    bridge.write_text(bridge.read_text() + '\ncomptime {\n    _ = @import("gx_bridge.zig");\n}\n')
    if flags:
        seed_defects(tree)

    # Same dependency versions as the original comparator, plus serde_json from its own lock.
    engine = tree / "experiments/PORT-4338/engine"
    if not engine.exists():
        shutil.copytree(HERE / "engine", engine, ignore=skip)
    lock = (chain / "compare/Cargo.lock").read_text()
    lock, n = re.subn(r'name = "worldchain-compare"\nversion = "0.1.0"\ndependencies = \[\n "libc",\n "op-revm",\n\]',
                      'name = "port-4338"\nversion = "0.1.0"\ndependencies = [\n "libc",\n "op-revm",\n "serde_json",\n]', lock)
    if n != 1:
        sys.exit("the original Cargo.lock no longer has the expected root package")
    (engine / "Cargo.lock").write_text(lock)


if __name__ == "__main__":
    main()
