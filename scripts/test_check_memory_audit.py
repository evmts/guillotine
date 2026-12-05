#!/usr/bin/env python3
"""Unit tests for scripts/check-memory-audit.py."""

import importlib.util
import pathlib
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "check-memory-audit.py"
SPEC = importlib.util.spec_from_file_location("check_memory_audit", SCRIPT)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MOD)


class CheckMemoryAuditTests(unittest.TestCase):
    def test_embedded_self_tests(self):
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(MOD.SelfTests)
        result = unittest.TextTestRunner(verbosity=0).run(suite)
        self.assertTrue(result.wasSuccessful())

    def test_nested_struct_and_generic_fn_qualification(self):
        src = """
pub fn Evm(comptime cfg: type) type {
    return struct {
        const Pool = struct {
            pub fn init(a: std.mem.Allocator) !Pool {
                _ = try a.alloc(u8, 64);
                return .{};
            }
            pub fn deinit(self: *Pool, a: std.mem.Allocator) void {
                a.free(self.buf);
            }
        };
        pub fn init(a: std.mem.Allocator) !@This() {
            _ = try a.create(u64);
            return .{};
        }
    };
}
"""
        ops = MOD.scan_zig_source(src)
        self.assertIn("Evm.Pool.init", ops)
        self.assertIn("Evm.Pool.deinit", ops)
        self.assertIn("Evm.init", ops)
        self.assertEqual(ops["Evm.Pool.init"], {"alloc": 1})
        self.assertEqual(ops["Evm.Pool.deinit"], {"free": 1})
        self.assertEqual(ops["Evm.init"], {"create": 1})

    def test_detects_missing_and_stale_rust_ffi_exports(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "lib/ark/src").mkdir(parents=True)
            (root / "lib/ark/src/lib.rs").write_text(
                '#[no_mangle]\npub unsafe extern "C" fn bn254_foo() -> i32 { 0 }\n'
            )
            md = root / "MEMORY.md"
            md.write_text(
                f"{MOD.REGISTRY_START}\n"
                "| File | Scope | Ops | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- | --- |\n"
                f"{MOD.REGISTRY_END}\n"
                f"{MOD.FFI_START}\n"
                "| File | Export | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- |\n"
                "| `lib/ark/src/lib.rs` | `stale_fn` | `[ARG]` | Stale function that no longer exists in source file. |\n"
                f"{MOD.FFI_END}\n"
            )
            errs, _ = MOD.check_memory_md(root, md)
            self.assertTrue(any("MISSING FFI export" in e and "bn254_foo" in e for e in errs), errs)
            self.assertTrue(any("STALE FFI export" in e and "stale_fn" in e for e in errs), errs)

    def test_excludes_fn_declarations_named_free_or_alloc(self):
        src = """
pub const MyAlloc = struct {
    fn alloc(ctx: *anyopaque, n: usize) ?[*]u8 { _ = ctx; _ = n; return null; }
    fn free(ctx: *anyopaque, buf: []u8) void { _ = ctx; _ = buf; }
    pub fn realFree(a: std.mem.Allocator, buf: []u8) void { a.free(buf); }
};
"""
        ops = MOD.scan_zig_source(src)
        self.assertEqual(ops, {"MyAlloc.realFree": {"free": 1}})


if __name__ == "__main__":
    unittest.main()
