"""Copy the pinned source tree and add the slowdown hooks and the subset-replay build step to the copy."""
import pathlib,shutil,sys
src,dst,harness=map(pathlib.Path,sys.argv[1:4])
if dst.exists(): sys.exit(f"{dst} exists; use a fresh directory")
# foundry-compilers downloads a solc list at build time and the replay never compiles Solidity.
# lib/foundry.zig skips the crate when its Rust source is absent, so the copy leaves it out.
def skip(folder,names):
    return ["lib.rs"] if pathlib.Path(folder).parts[-2:]==("foundry-compilers","src") else []
shutil.copytree(src,dst,symlinks=True,ignore=skip)
def sub(rel,pairs):
    p=dst/rel; t=p.read_text()
    for old,new in pairs:
        if t.count(old)!=1: sys.exit(f"{rel}: expected one match, found {t.count(old)}: {old[:60]!r}")
        t=t.replace(old,new)
    p.write_text(t)
shutil.copy(harness/"slowdown.zig",dst/"src/internal/slowdown.zig")
shutil.copy(harness/"replay.zig",dst/"bench/blocks/subset_replay.zig")
sub("Cargo.toml",[('members = ["lib/foundry-compilers", "lib/ark"]','members = ["lib/ark"]')])
sub("src/root.zig",[('pub const fusion_trace = @import("internal/fusion_trace.zig");\n','pub const fusion_trace = @import("internal/fusion_trace.zig");\npub const slowdown = @import("internal/slowdown.zig");\n')])
sub("src/preprocessor/handler_abi.zig",[("            if (comptime !traced) return;\n            flush(frame, s, gas);\n            frame.beforeInstruction(opcode, cursor);",
 "            if (comptime !traced) {\n                @import(\"../internal/slowdown.zig\").hit(@tagName(opcode));\n                return;\n            }\n            flush(frame, s, gas);\n            frame.beforeInstruction(opcode, cursor);")])
off="            if (comptime (builtin.mode != .debug and builtin.mode != .safe and !Evm.tracing_enabled)) return;\n"
sub("src/frame/frame.zig",[(off+"            (&self.getEvm().tracer).before_instruction(self, opcode, cursor);",
 off.replace(") return;",") {\n                @import(\"../internal/slowdown.zig\").hit(@tagName(opcode));\n                return;\n            }")+"            (&self.getEvm().tracer).before_instruction(self, opcode, cursor);")])
sub("src/evm.zig",[("            const res = try self.executePrecompileInlineInner(address, input, gas, is_static, snapshot_id);\n",
 "            if (address.equals(precompiles.ECRECOVER_ADDRESS)) @import(\"internal/slowdown.zig\").slow(.ecrecover) else @import(\"internal/slowdown.zig\").slow(.other_precompile);\n            const res = try self.executePrecompileInlineInner(address, input, gas, is_static, snapshot_id);\n")])
# Untraced fast paths that commit without `before`: nested calls, inline precompiles and memory growth.
# (Zero-length copies also skip it; they do no work and stay uncounted.)
def sub_all(rel,old,new,count):
    p=dst/rel; t=p.read_text()
    if t.count(old)!=count: sys.exit(f"{rel}: expected {count} matches, found {t.count(old)}: {old[:60]!r}")
    p.write_text(t.replace(old,new))
hook='@import("../internal/slowdown.zig")'
sub_all("src/instructions/handlers_system.zig","const outcome = evm.execute",hook+".slow(.call);\nconst outcome = evm.execute",6)
for rel,ops in {"handlers_memory":["MLOAD","MSTORE"],"handlers_memory_synthetic":["PUSH_MLOAD_INLINE","PUSH_MSTORE_INLINE","DUP2_MSTORE","ADD_MSTORE"]}.items():
    for op in ops:
        line=f"return N.next(self, .{op}, cursor, s, gas_after);"
        sub_all(f"src/instructions/{rel}.zig",line,f'{hook}.hit("{op}");\n{line}',1)
sub("src/evm.zig",[("            out_buf: []u8,\n        ) NestedCallOutcome {\n            if (address.bytes[18] == 0) {\n",
 "            out_buf: []u8,\n        ) NestedCallOutcome {\n            if (address.bytes[18] == 0 and address.bytes[19] == 1) @import(\"internal/slowdown.zig\").slow(.ecrecover) else @import(\"internal/slowdown.zig\").slow(.other_precompile);\n            if (address.bytes[18] == 0) {\n")])
mark="    // 100-block Ethereum mainnet replay benchmark (bench/blocks/main.zig)\n"
step='''    // Block-subset pilot: one instrumented replay binary per hardfork.
    const subset_only = b.option([]const u8, "subset-fork", "Build one fork only");
    const subset_step = b.step("subset-replay-build", "Build the instrumented per-fork replay binaries");
    for ([_][]const u8{ "FRONTIER", "HOMESTEAD", "TANGERINE_WHISTLE", "SPURIOUS_DRAGON", "BYZANTIUM", "PETERSBURG", "ISTANBUL", "BERLIN", "LONDON", "MERGE", "SHANGHAI", "CANCUN" }) |fork| {
        if (subset_only) |only| if (!std.mem.eql(u8, only, fork)) continue;
        const subset_options = b.addOptions();
        subset_options.addOption([]const u8, "fork", fork);
        const subset_mod = b.createModule(.{
            .root_source_file = directory.path(b, "blocks/subset_replay.zig"),
            .target = options.target,
            .optimize = options.optimize,
        });
        subset_mod.addImport("guillotine", evm);
        subset_mod.addImport("voltaire", evm.import_table.get("voltaire").?);
        subset_mod.addImport("subset_options", subset_options.createModule());
        const subset_exe = b.addExecutable(.{ .name = b.fmt("subset-replay-{s}", .{fork}), .root_module = subset_mod, .use_llvm = true });
        subset_exe.root_module.link_libc = true;
        if (options.target.result.os.tag == .linux) subset_exe.root_module.linkSystemLibrary("unwind", .{});
        subset_step.dependOn(&b.addInstallArtifact(subset_exe, .{}).step);
    }

'''
sub("bench/bench_step.zig",[(mark,step+mark)])
print("instrumented",dst)
