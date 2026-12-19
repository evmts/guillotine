//! Compile options: which fork-gated opcodes exist and which gas schedule the
//! native code embeds. Everything here changes the emitted code, so a cache
//! of compiled programs keys on the whole struct (see `bits`).

const std = @import("std");

/// The forks at which the supported opcode subset or its gas changed.
pub const Fork = enum {
    frontier,
    homestead,
    tangerine_whistle,
    /// EIP-160: EXP costs 50 gas per exponent byte instead of 10.
    spurious_dragon,
    /// EIP-140: REVERT.
    byzantium,
    /// EIP-145: SHL, SHR, SAR.
    constantinople,
    petersburg,
    istanbul,
    berlin,
    london,
    merge,
    /// EIP-3855: PUSH0.
    shanghai,
    /// EIP-5656: MCOPY.
    cancun,
    prague,
    /// EIP-7939: CLZ.
    osaka,
    /// Amsterdam / Glamsterdam.
    amsterdam,
    /// EIP-8141: APPROVE, TXPARAM*, FRAMEDATA*, FRAMEPARAM.
    bogota,

    pub fn isAtLeast(self: Fork, other: Fork) bool {
        return @backingInt(self) >= @backingInt(other);
    }
};

pub const exp_byte_gas_frontier = 10;
pub const exp_byte_gas_eip160 = 50;

pub const Options = struct {
    /// Resolve jump destinations through internal calls (`jump_scan.zig`), so
    /// a return JUMP with several destinations no longer makes every JUMPDEST
    /// a jump-table destination. Off by default: on 15,136 mainnet contracts
    /// the scan added about 60% to Tier 2 compile time for 1.8% less native
    /// code and no measurable run time. Tier 3 always scans
    /// (`tier3.engine.Config.call_scan`). First field, so `bits` of an
    /// option set without it are what they were before the field existed and
    /// `JitCache` places every program in the same slot.
    call_scan: bool = false,
    /// PUSH0 (Shanghai). When false, 0x5F is an undefined opcode.
    push0: bool = true,
    /// MCOPY (Cancun). When false, 0x5E is an undefined opcode.
    mcopy: bool = true,
    /// CLZ (Osaka). When false, 0x1E is an undefined opcode.
    clz: bool = false,
    /// SHL, SHR, SAR (Constantinople). When false, they are undefined opcodes.
    shifts: bool = true,
    /// REVERT (Byzantium). When false, 0xFD is an undefined opcode.
    revert: bool = true,
    /// DELEGATECALL (Homestead). When false, 0xF4 is an undefined opcode.
    delegatecall: bool = true,
    /// RETURNDATASIZE, RETURNDATACOPY, STATICCALL (Byzantium).
    byzantium_stateful: bool = true,
    /// EXTCODEHASH, CREATE2 (Constantinople).
    constantinople_stateful: bool = true,
    /// CHAINID, SELFBALANCE (Istanbul).
    istanbul_stateful: bool = true,
    /// BASEFEE (London).
    london_stateful: bool = true,
    /// BLOBHASH, BLOBBASEFEE, TLOAD, TSTORE (Cancun).
    cancun_stateful: bool = true,
    /// SLOTNUM (Amsterdam / EIP-7843).
    amsterdam_slotnum: bool = false,
    /// APPROVE, TXPARAMLOAD, TXPARAMSIZE, TXPARAMCOPY, FRAMEDATALOAD,
    /// FRAMEDATACOPY, FRAMEPARAM (Bogotá / EIP-8141).
    bogota_frame: bool = false,
    /// Set false when the host has no KECCAK256 helper; KECCAK256 then makes
    /// the code ineligible.
    keccak256: bool = true,
    /// Let the host reproduce interpreter-specific partial state on a fault.
    replay_exceptional_halts: bool = false,
    /// Compile the stateful opcodes (storage, environment, logs, calls,
    /// creates) as calls to the host trampolines, and every unassigned opcode
    /// as an exceptional halt. When false, a live stateful or unassigned
    /// opcode makes the code ineligible.
    stateful: bool = false,
    /// Count instructions against `JitContext.instruction_budget` at every
    /// block entry and fall back when it runs out. A host whose runs are
    /// bounded by gas alone (every block that can repeat starts with a
    /// JUMPDEST, which costs gas) turns this off.
    instruction_budget: bool = true,
    /// Inline RETURN/REVERT when size is zero or `offset + size <= memory_len`,
    /// bypassing `RuntimeHelpers.ret`. Opt-in so embedders with custom `ret`
    /// callbacks observe every exit unless enabled.
    inline_return: bool = false,
    /// Inline warm SLOAD/SSTORE (Berlin+) and TLOAD/TSTORE (Cancun+) cache probes
    /// in native code, falling back to the host trampoline via a register-preserving
    /// slow stub on cache miss, cold access, or special SSTORE gas/refund cases.
    inline_storage: bool = false,
    /// Host guarantees every `HostHelpers` trampoline pointer is populated and
    /// preserves `ctx.stack_ptr` on net-zero (`pops == pushes`) opcodes, letting
    /// native code omit the null-trampoline guard and redundant `stack_ptr` reload.
    trampolines_nonnull: bool = false,
    /// EXP gas per exponent byte: 10 before Spurious Dragon, 50 from it
    /// (EIP-160). The native code passes this constant to the EXP helper.
    exp_byte_gas: u8 = exp_byte_gas_eip160,

    /// The opcode set and gas schedule of `fork`. Host-dependent fields
    /// (`keccak256`, `replay_exceptional_halts`, `stateful`) keep their defaults.
    pub fn forFork(fork: Fork) Options {
        return .{
            .push0 = fork.isAtLeast(.shanghai),
            .mcopy = fork.isAtLeast(.cancun),
            .clz = fork.isAtLeast(.osaka),
            .shifts = fork.isAtLeast(.constantinople),
            .revert = fork.isAtLeast(.byzantium),
            .delegatecall = fork.isAtLeast(.homestead),
            .byzantium_stateful = fork.isAtLeast(.byzantium),
            .constantinople_stateful = fork.isAtLeast(.constantinople),
            .istanbul_stateful = fork.isAtLeast(.istanbul),
            .london_stateful = fork.isAtLeast(.london),
            .cancun_stateful = fork.isAtLeast(.cancun),
            .amsterdam_slotnum = fork.isAtLeast(.amsterdam),
            .bogota_frame = fork.isAtLeast(.bogota),
            .exp_byte_gas = if (fork.isAtLeast(.spurious_dragon)) exp_byte_gas_eip160 else exp_byte_gas_frontier,
        };
    }

    /// Injective packing of every field. Two option sets produce the same
    /// native code only if their `bits` are equal, so `bits` belongs in any
    /// key that identifies a compiled program.
    pub fn bits(self: Options) u64 {
        var packed_bits: u64 = 0;
        comptime var used: u16 = 0;
        const info = @typeInfo(Options).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const width = @bitSizeOf(Field);
            const value: u64 = switch (Field) {
                bool => @intFromBool(@field(self, name)),
                else => @field(self, name),
            };
            packed_bits = (packed_bits << width) | value;
            used += width;
        }
        comptime {
            if (used > 64) @compileError("Options no longer fits the 64-bit cache key");
        }
        return packed_bits;
    }
};

test "forFork switches EXP byte gas exactly at Spurious Dragon" {
    try std.testing.expectEqual(@as(u8, 10), Options.forFork(.frontier).exp_byte_gas);
    try std.testing.expectEqual(@as(u8, 10), Options.forFork(.homestead).exp_byte_gas);
    try std.testing.expectEqual(@as(u8, 10), Options.forFork(.tangerine_whistle).exp_byte_gas);
    try std.testing.expectEqual(@as(u8, 50), Options.forFork(.spurious_dragon).exp_byte_gas);
    try std.testing.expectEqual(@as(u8, 50), Options.forFork(.osaka).exp_byte_gas);
}

test "forFork enables each opcode from its fork" {
    const Case = struct { before: Fork, from: Fork, field: []const u8 };
    inline for ([_]Case{
        .{ .before = .frontier, .from = .homestead, .field = "delegatecall" },
        .{ .before = .spurious_dragon, .from = .byzantium, .field = "revert" },
        .{ .before = .spurious_dragon, .from = .byzantium, .field = "byzantium_stateful" },
        .{ .before = .byzantium, .from = .constantinople, .field = "shifts" },
        .{ .before = .byzantium, .from = .constantinople, .field = "constantinople_stateful" },
        .{ .before = .petersburg, .from = .istanbul, .field = "istanbul_stateful" },
        .{ .before = .berlin, .from = .london, .field = "london_stateful" },
        .{ .before = .merge, .from = .shanghai, .field = "push0" },
        .{ .before = .shanghai, .from = .cancun, .field = "mcopy" },
        .{ .before = .shanghai, .from = .cancun, .field = "cancun_stateful" },
        .{ .before = .prague, .from = .osaka, .field = "clz" },
        .{ .before = .osaka, .from = .amsterdam, .field = "amsterdam_slotnum" },
        .{ .before = .amsterdam, .from = .bogota, .field = "bogota_frame" },
    }) |case| {
        try std.testing.expect(!@field(Options.forFork(case.before), case.field));
        try std.testing.expect(@field(Options.forFork(case.from), case.field));
    }
    try std.testing.expectEqual(Options{ .clz = true }, Options.forFork(.osaka));
    try std.testing.expectEqual(Options{ .clz = true, .amsterdam_slotnum = true }, Options.forFork(.amsterdam));
    try std.testing.expectEqual(
        Options{ .clz = true, .amsterdam_slotnum = true, .bogota_frame = true },
        Options.forFork(.bogota),
    );
    try std.testing.expect(Options.forFork(.osaka).bits() != Options.forFork(.amsterdam).bits());
    try std.testing.expect(Options.forFork(.osaka).bits() != Options.forFork(.bogota).bits());
}

test "bits distinguishes every single-field change" {
    const base = Options{};
    const info = @typeInfo(Options).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        var changed = base;
        @field(changed, name) = switch (Field) {
            bool => !@field(base, name),
            else => @field(base, name) ^ 0x3C,
        };
        try std.testing.expect(base.bits() != changed.bits());
    }
    try std.testing.expect(Options.forFork(.tangerine_whistle).bits() != Options.forFork(.spurious_dragon).bits());
    try std.testing.expectEqual(base.bits(), (Options{}).bits());
}
