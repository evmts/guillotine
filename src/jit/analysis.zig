//! Bytecode analysis for the JIT: opcode shapes, on-demand instruction
//! decoding, and the split of live code into basic blocks.
//!
//! Nothing here stores decoded instructions. A block is a byte range of
//! consecutive live instructions, and the code generator decodes each
//! instruction (and reads each PUSH immediate) from the bytecode when it
//! emits it. The only analysis allocation is the block list.

const std = @import("std");
const root = @import("root.zig");
const options_mod = @import("options.zig");
const host_trampolines = @import("host_trampolines.zig");
const template = @import("template.zig");
const jump_scan = @import("jump_scan.zig");
const invariant = @import("invariant.zig");

const Options = options_mod.Options;

pub const max_code_size = 24576;

pub const Kind = enum(u8) {
    stop,
    add,
    mul,
    sub,
    lt,
    gt,
    slt,
    sgt,
    eq,
    iszero,
    and_,
    or_,
    xor,
    not,
    binary_helper,
    ternary_helper,
    unary_helper,
    exp,
    keccak,
    calldataload,
    calldatasize,
    pop,
    mload,
    mstore,
    mstore8,
    mcopy,
    jump,
    jumpi,
    pc,
    msize,
    gas,
    jumpdest,
    push,
    dup,
    swap,
    ret,
    revert,
    /// A 160-bit frame constant read from the context: ADDRESS, CALLER, ORIGIN, COINBASE.
    env_address,
    /// A 256-bit frame constant read from the context: CALLVALUE, GASPRICE, PREVRANDAO, BASEFEE, BLOBBASEFEE.
    env_word,
    /// A 64-bit frame/block constant read from the context: TIMESTAMP, NUMBER, GASLIMIT, CHAINID.
    env_u64,
    /// CODESIZE: the length of the code being compiled.
    codesize,
    /// A stateful opcode that calls its host trampoline and continues.
    host,
    /// A stateful opcode whose success ends the frame (SELFDESTRUCT).
    host_exit,
    /// An undefined opcode, or one the options disable: an exceptional halt.
    invalid,
    /// An opcode this compiler cannot lower; live use makes code ineligible.
    unsupported,

    pub fn terminates(self: Kind) bool {
        return switch (self) {
            .stop, .jump, .ret, .revert, .invalid, .host_exit => true,
            else => false,
        };
    }

    /// Ends a gas segment: `R.gas` must be exact at this opcode. GAS, MLOAD,
    /// MSTORE and MSTORE8 do not break segments (GAS adjusts by remaining gas;
    /// memory slow paths restore it around runtime helper calls).
    pub fn endsSegment(self: Kind) bool {
        return switch (self) {
            .exp, .keccak, .mcopy, .ret, .revert, .host, .host_exit => true,
            else => false,
        };
    }

    pub fn isSlowStub(self: Kind) bool {
        return switch (self) {
            .mload, .mstore, .mstore8, .mcopy, .calldataload, .binary_helper => true,
            else => false,
        };
    }

    pub fn isHeavy(self: Kind) bool {
        return switch (self) {
            .mload, .mstore, .mstore8, .mcopy, .calldataload, .binary_helper, .ternary_helper, .exp, .keccak, .host, .host_exit, .ret, .revert => true,
            else => false,
        };
    }

    pub fn isStackOnly(self: Kind) bool {
        return switch (self) {
            .push, .pop, .dup, .swap, .jumpdest, .pc, .codesize => true,
            else => false,
        };
    }
};

/// Exact frame/block environment fields referenced by live code.
pub const EnvMask = packed struct(u16) {
    address: bool = false,
    origin: bool = false,
    caller: bool = false,
    callvalue: bool = false,
    gasprice: bool = false,
    coinbase: bool = false,
    timestamp: bool = false,
    number: bool = false,
    prevrandao: bool = false,
    gaslimit: bool = false,
    chainid: bool = false,
    basefee: bool = false,
    blobbasefee: bool = false,
    slotnum: bool = false,
    returndatasize: bool = false,
    storage: bool = false,

    /// Bits 0..13 are frame/tx env fields populated by `initEnvFields`; bits 14..15
    /// track `RETURNDATASIZE` and inline storage opcodes separately.
    const env_fields_mask: u16 = 0x3FFF;

    pub fn any(self: EnvMask) bool {
        return (@as(u16, @bitCast(self)) & env_fields_mask) != 0;
    }

    pub fn anyFrame(self: EnvMask) bool {
        return self.address or self.caller or self.callvalue;
    }

    pub fn anyTx(self: EnvMask) bool {
        return self.origin or self.gasprice or self.coinbase or self.timestamp or
            self.number or self.prevrandao or self.gaslimit or self.chainid or
            self.basefee or self.blobbasefee or self.slotnum;
    }

    pub fn record(self: *EnvMask, op: u8) void {
        switch (op) {
            0x30 => self.address = true,
            0x32 => self.origin = true,
            0x33 => self.caller = true,
            0x34 => self.callvalue = true,
            0x3A => self.gasprice = true,
            0x3D => self.returndatasize = true,
            0x41 => self.coinbase = true,
            0x42 => self.timestamp = true,
            0x43 => self.number = true,
            0x44 => self.prevrandao = true,
            0x45 => self.gaslimit = true,
            0x46 => self.chainid = true,
            0x48 => self.basefee = true,
            0x4A => self.blobbasefee = true,
            0x4B => self.slotnum = true,
            0x54, 0x55, 0x5C, 0x5D => self.storage = true,
            else => {},
        }
    }
};

pub const Shape = struct {
    kind: Kind,
    pops: u8,
    pushes: u8,
    gas: u8,
    /// Byte offset of the helper in `RuntimeHelpers`, for helper kinds.
    helper: u16 = 0,
};

const invalid_shape = Shape{ .kind = .invalid, .pops = 0, .pushes = 0, .gas = 0 };
const unsupported_shape = Shape{ .kind = .unsupported, .pops = 0, .pushes = 0, .gas = 0 };

fn helperOffset(comptime name: []const u8) u16 {
    return @offsetOf(root.RuntimeHelpers, name);
}

fn helperShape(kind: Kind, pops: u8, pushes: u8, gas: u8, comptime name: []const u8) Shape {
    return .{ .kind = kind, .pops = pops, .pushes = pushes, .gas = gas, .helper = helperOffset(name) };
}

/// The shape of a stateful opcode. Its gas is 0: the trampoline charges the
/// static cost with the dynamic one, at the exact gas the opcode starts with.
fn hostShape(comptime entry: host_trampolines.HostOp) Shape {
    return .{
        .kind = if (entry.exits) .host_exit else .host,
        .pops = entry.pops,
        .pushes = entry.pushes,
        .gas = 0,
        .helper = @offsetOf(root.RuntimeHelpers, "host") + entry.offset(),
    };
}

/// A frame constant that stateful code reads from `JitContext.<field>`.
fn envShape(kind: Kind, comptime field: []const u8) Shape {
    return .{ .kind = kind, .pops = 0, .pushes = 1, .gas = 2, .helper = @offsetOf(root.JitContext, field) };
}

/// The shape of `op` with every fork-gated opcode enabled.
fn shapeOf(comptime op: u8) Shape {
    // Frame constants are inline; their trampolines stay available to hosts
    // that drive the helpers table directly.
    switch (op) {
        0x30 => return envShape(.env_address, "address"),
        0x32 => return envShape(.env_address, "origin"),
        0x33 => return envShape(.env_address, "caller"),
        0x34 => return envShape(.env_word, "callvalue"),
        0x38 => return .{ .kind = .codesize, .pops = 0, .pushes = 1, .gas = 2 },
        0x3A => return envShape(.env_word, "gasprice"),
        0x3D => return envShape(.env_u64, "returndata_len"),
        0x41 => return envShape(.env_address, "coinbase"),
        0x42 => return envShape(.env_u64, "timestamp"),
        0x43 => return envShape(.env_u64, "number"),
        0x44 => return envShape(.env_word, "prevrandao"),
        0x45 => return envShape(.env_u64, "gaslimit"),
        0x46 => return envShape(.env_u64, "chainid"),
        0x48 => return envShape(.env_word, "basefee"),
        0x4A => return envShape(.env_word, "blobbasefee"),
        0x4B => return envShape(.env_u64, "slotnum"),
        else => {},
    }
    if (host_trampolines.find(op)) |entry| return hostShape(entry);
    return switch (op) {
        0x00 => .{ .kind = .stop, .pops = 0, .pushes = 0, .gas = 0 },
        0x01 => .{ .kind = .add, .pops = 2, .pushes = 1, .gas = 3 },
        0x02 => .{ .kind = .mul, .pops = 2, .pushes = 1, .gas = 5 },
        0x03 => .{ .kind = .sub, .pops = 2, .pushes = 1, .gas = 3 },
        0x04 => helperShape(.binary_helper, 2, 1, 5, "div"),
        0x05 => helperShape(.binary_helper, 2, 1, 5, "sdiv"),
        0x06 => helperShape(.binary_helper, 2, 1, 5, "mod"),
        0x07 => helperShape(.binary_helper, 2, 1, 5, "smod"),
        0x08 => helperShape(.ternary_helper, 3, 1, 8, "addmod"),
        0x09 => helperShape(.ternary_helper, 3, 1, 8, "mulmod"),
        0x0A => helperShape(.exp, 2, 1, 10, "exp"),
        0x0B => helperShape(.binary_helper, 2, 1, 5, "signextend"),
        0x10 => .{ .kind = .lt, .pops = 2, .pushes = 1, .gas = 3 },
        0x11 => .{ .kind = .gt, .pops = 2, .pushes = 1, .gas = 3 },
        0x12 => .{ .kind = .slt, .pops = 2, .pushes = 1, .gas = 3 },
        0x13 => .{ .kind = .sgt, .pops = 2, .pushes = 1, .gas = 3 },
        0x14 => .{ .kind = .eq, .pops = 2, .pushes = 1, .gas = 3 },
        0x15 => .{ .kind = .iszero, .pops = 1, .pushes = 1, .gas = 3 },
        0x16 => .{ .kind = .and_, .pops = 2, .pushes = 1, .gas = 3 },
        0x17 => .{ .kind = .or_, .pops = 2, .pushes = 1, .gas = 3 },
        0x18 => .{ .kind = .xor, .pops = 2, .pushes = 1, .gas = 3 },
        0x19 => .{ .kind = .not, .pops = 1, .pushes = 1, .gas = 3 },
        0x1A => helperShape(.binary_helper, 2, 1, 3, "byte"),
        0x1B => helperShape(.binary_helper, 2, 1, 3, "shl"),
        0x1C => helperShape(.binary_helper, 2, 1, 3, "shr"),
        0x1D => helperShape(.binary_helper, 2, 1, 3, "sar"),
        0x1E => helperShape(.unary_helper, 1, 1, 5, "clz"),
        0x20 => helperShape(.keccak, 2, 1, 30, "keccak256"),
        0x35 => helperShape(.calldataload, 1, 1, 3, "calldataload"),
        0x36 => .{ .kind = .calldatasize, .pops = 0, .pushes = 1, .gas = 2 },
        0x50 => .{ .kind = .pop, .pops = 1, .pushes = 0, .gas = 2 },
        0x51 => helperShape(.mload, 1, 1, 3, "mload"),
        0x52 => helperShape(.mstore, 2, 0, 3, "mstore"),
        0x53 => helperShape(.mstore8, 2, 0, 3, "mstore8"),
        0x56 => .{ .kind = .jump, .pops = 1, .pushes = 0, .gas = 8 },
        0x57 => .{ .kind = .jumpi, .pops = 2, .pushes = 0, .gas = 10 },
        0x58 => .{ .kind = .pc, .pops = 0, .pushes = 1, .gas = 2 },
        0x59 => .{ .kind = .msize, .pops = 0, .pushes = 1, .gas = 2 },
        0x5A => .{ .kind = .gas, .pops = 0, .pushes = 1, .gas = 2 },
        0x5B => .{ .kind = .jumpdest, .pops = 0, .pushes = 0, .gas = 1 },
        0x5E => helperShape(.mcopy, 3, 0, 3, "mcopy"),
        0x5F => .{ .kind = .push, .pops = 0, .pushes = 1, .gas = 2 },
        0x60...0x7F => .{ .kind = .push, .pops = 0, .pushes = 1, .gas = 3 },
        0x80...0x8F => .{ .kind = .dup, .pops = op - 0x7F, .pushes = op - 0x7F + 1, .gas = 3 },
        0x90...0x9F => .{ .kind = .swap, .pops = op - 0x8F + 1, .pushes = op - 0x8F + 1, .gas = 3 },
        0xF3 => .{ .kind = .ret, .pops = 2, .pushes = 0, .gas = 0 },
        0xFD => .{ .kind = .revert, .pops = 2, .pushes = 0, .gas = 0 },
        0xFE => invalid_shape,
        else => unsupported_shape,
    };
}

const shapes: [256]Shape = blk: {
    @setEvalBranchQuota(20_000);
    var table: [256]Shape = undefined;
    for (&table, 0..) |*entry, op| entry.* = shapeOf(@intCast(op));
    break :blk table;
};

/// Opcode byte to `Kind` under one set of options.
pub const KindTable = [256]Kind;

pub fn kindTable(options: Options) KindTable {
    var table: KindTable = undefined;
    for (&table, shapes) |*kind, shape| kind.* = shape.kind;
    const gated = [_]struct { first: u8, last: u8, enabled: bool }{
        .{ .first = 0x1B, .last = 0x1D, .enabled = options.shifts },
        .{ .first = 0x1E, .last = 0x1E, .enabled = options.clz },
        .{ .first = 0x3D, .last = 0x3E, .enabled = options.byzantium_stateful },
        .{ .first = 0x3F, .last = 0x3F, .enabled = options.constantinople_stateful },
        .{ .first = 0x46, .last = 0x47, .enabled = options.istanbul_stateful },
        .{ .first = 0x48, .last = 0x48, .enabled = options.london_stateful },
        .{ .first = 0x49, .last = 0x4A, .enabled = options.cancun_stateful },
        .{ .first = 0x4B, .last = 0x4B, .enabled = options.amsterdam_slotnum },
        .{ .first = 0x5C, .last = 0x5D, .enabled = options.cancun_stateful },
        .{ .first = 0x5E, .last = 0x5E, .enabled = options.mcopy },
        .{ .first = 0x5F, .last = 0x5F, .enabled = options.push0 },
        .{ .first = 0xAA, .last = 0xAA, .enabled = options.bogota_frame },
        .{ .first = 0xB0, .last = 0xB5, .enabled = options.bogota_frame },
        .{ .first = 0xF4, .last = 0xF4, .enabled = options.delegatecall },
        .{ .first = 0xF5, .last = 0xF5, .enabled = options.constantinople_stateful },
        .{ .first = 0xFA, .last = 0xFA, .enabled = options.byzantium_stateful },
        .{ .first = 0xFD, .last = 0xFD, .enabled = options.revert },
    };
    for (gated) |gate| {
        if (gate.enabled) continue;
        for (table[gate.first .. @as(usize, gate.last) + 1]) |*kind| kind.* = .invalid;
    }
    for (&table) |*kind| switch (kind.*) {
        .unsupported => if (options.stateful) {
            kind.* = .invalid;
        },
        .host, .host_exit, .env_address, .env_word, .env_u64, .codesize => if (!options.stateful) {
            kind.* = .unsupported;
        },
        else => {},
    };
    if (!options.keccak256) table[0x20] = .unsupported;
    return table;
}

/// Number of immediate bytes that follow `op`.
pub fn pushLen(op: u8) u8 {
    return if (op >= 0x60 and op <= 0x7F) op - 0x5F else 0;
}

/// Fast-path big-endian PUSH immediate reader for `code[pc]` (`0x5F..0x7F`).
pub inline fn pushImmediate(code: []const u8, pc: usize, op: u8) u256 {
    if (op == 0x5F) return 0;
    const len: usize = pushLen(op);
    const first = @min(pc + 1, code.len);
    const avail = code.len - first;
    if (avail >= len) {
        switch (len) {
            0 => return 0,
            1 => return code[first],
            2 => return std.mem.readInt(u16, code[first..][0..2], .big),
            4 => return std.mem.readInt(u32, code[first..][0..4], .big),
            8 => return std.mem.readInt(u64, code[first..][0..8], .big),
            else => if (len < 8) {
                var value: u64 = 0;
                for (code[first..][0..len]) |byte| value = (value << 8) | byte;
                return value;
            },
        }
    }
    var word: [32]u8 = @splat(0);
    const present = @min(len, avail);
    @memcpy(word[32 - len ..][0..present], code[first..][0..present]);
    return std.mem.readInt(u256, &word, .big);
}

/// One decoded instruction. Never stored in bulk: the analysis and the code
/// generator decode from the bytecode as they walk it.
pub const Instr = extern struct {
    pc: u16,
    op: u8,
    kind: Kind,

    pub fn decode(code: []const u8, kinds: *const KindTable, pc: u32) Instr {
        const op = code[pc];
        return .{ .pc = @intCast(pc), .op = op, .kind = kinds[op] };
    }

    pub fn shape(self: Instr) Shape {
        return if (self.kind == .invalid) invalid_shape else shapes[self.op];
    }

    /// The pc of the following instruction; may exceed the code length
    /// after a truncated PUSH.
    pub fn next(self: Instr) u32 {
        return @as(u32, self.pc) + 1 + pushLen(self.op);
    }

    /// The PUSH immediate, zero-padded on the right when the code ends early.
    pub fn immediate(self: Instr, code: []const u8) u256 {
        return pushImmediate(code, self.pc, self.op);
    }
};

comptime {
    if (@sizeOf(Instr) != 4) @compileError("Instr must stay a 4-byte record");
    if (max_code_size > std.math.maxInt(u16)) @compileError("Instr.pc and Block fields are 16-bit");
    if (@sizeOf(Block) != 20) @compileError("Block must stay a 20-byte record");
}

/// A run of consecutive live instructions with one entry at `start_pc`.
pub const Block = extern struct {
    /// Static gas of the first gas segment of this block.
    first_seg_gas: u32 = 0,
    start_pc: u16,
    /// Exclusive, clamped to the code length.
    end_pc: u16,
    /// Number of instructions.
    count: u16,
    /// Stack items the block needs on entry, capped at `stack_capacity + 1`.
    min_stack: u16,
    /// Peak stack growth over the entry height, capped likewise.
    max_growth: u16,
    /// Start index into `Analysis.extra_seg_gas` for this block's additional segments.
    extra_seg_start: u16 = 0,
    is_dest: bool,
    /// Control may continue to the instruction after the block.
    falls_through: bool,
    /// Top entry items a static jump may pass in registers instead of the
    /// in-memory stack: `min(min_stack, max_carry)` for a loop header (the
    /// JUMPDEST of a backward `PUSH target JUMP|JUMPI`), else 0. A hint: any
    /// value up to `min_stack` is correct for a JUMPDEST block.
    carry: u8 = 0,
    /// True when this non-entry block terminates in `REVERT` or `INVALID`
    /// (cold error/panic path outlined to keep hot code dense in L1i).
    is_cold: bool = false,
};

/// Most stack items a loop header receives in registers. Each takes four of
/// the seventeen allocatable AArch64 registers, so three leave five for lowering.
pub const max_carry = 3;

/// Number of top stack slots tracked by cross-block constant propagation
/// (covers top + `DUP1..DUP16` + `SWAP1..SWAP16`).
pub const const_depth = 17;
pub const EntryConsts = [const_depth]?u256;

fn carryOf(min_stack: u16) u8 {
    return @intCast(@min(min_stack, max_carry));
}

const no_block: u16 = std.math.maxInt(u16);

pub const Analysis = struct {
    /// Sorted by `start_pc`.
    blocks: std.ArrayList(Block) = .empty,
    /// Static gas totals for every segment after the first inside blocks that
    /// contain multiple segments, stored in strict block/segment emission order.
    extra_seg_gas: std.ArrayList(u32) = .empty,
    /// Optional O(1) `pc -> block index` map (`no_block` for non-JUMPDEST),
    /// populated for branch-heavy contracts (`dest_count >= 16`).
    dest_map: []u16 = &.{},
    /// Input, set before `analyze`: when the joining scan finds a jump with
    /// several destinations, separate it from the static jumps with the
    /// per-site scan of `jump_scan.zig` instead of giving up on all of them.
    call_scan: bool = false,
    /// Maps the `pc` of a JUMP/JUMPI that has one destination on every path to that
    /// destination (`invalid_jump_pc` if always invalid). With `call_scan`,
    /// jumps with several destinations in the same code do not empty it.
    resolved_jumps: std.AutoHashMapUnmanaged(u16, u16) = .empty,
    /// The code holds a JUMP or JUMPI that goes through the jump table.
    has_dynamic_jump: bool = false,
    /// JUMPDEST pcs a jump-table dispatch can land on: none without a dynamic
    /// jump, the proven destinations of the polymorphic jumps when `call_scan`
    /// proved every jump operand a pushed JUMPDEST pc, else every JUMPDEST.
    dynamic_dests: jump_scan.Bits = @splat(0),
    /// With `call_scan`: every destination of each jump proven to have several.
    jump_sets: jump_scan.SiteSets = .{},
    uses_keccak: bool = false,
    /// True when live code executes any host-trampoline opcode (`.host` / `.host_exit`).
    uses_host: bool = false,
    /// True when live code executes ADDRESS, CALLER, or CALLVALUE.
    uses_frame_env: bool = false,
    /// True when live code executes ORIGIN, GASPRICE, COINBASE, TIMESTAMP,
    /// NUMBER, PREVRANDAO, GASLIMIT, CHAINID, BASEFEE, or BLOBBASEFEE.
    uses_tx_env: bool = false,
    /// Per-field environment usage bitmask.
    env_mask: EnvMask = .{},
    /// One past the last JUMPDEST pc, or 0 when there is no JUMPDEST.
    table_len: u32 = 0,
    /// Live instruction counts for accurate codegen buffer pre-sizing.
    live_instrs: u32 = 0,
    live_non_push: u32 = 0,
    live_heavy_ops: u32 = 0,
    live_slow_ops: u32 = 0,
    /// Proven incoming constant stack values for blocks that have at least one
    /// path-invariant constant in `0..const_depth`. Empty when no block has any.
    block_consts: std.AutoHashMapUnmanaged(u32, EntryConsts) = .empty,

    pub const invalid_jump_pc: u16 = std.math.maxInt(u16);

    pub fn deinit(self: *Analysis, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
        self.extra_seg_gas.deinit(allocator);
        if (self.dest_map.len > 0) allocator.free(self.dest_map);
        self.dest_map = &.{};
        self.resolved_jumps.deinit(allocator);
        self.jump_sets.deinit(allocator);
        self.block_consts.deinit(allocator);
    }

    pub fn blockEntryConsts(self: *const Analysis, index: usize) ?*const EntryConsts {
        return self.block_consts.getPtr(@intCast(index));
    }

    /// Returns the statically resolved jump target for a JUMP/JUMPI at `pc`, if known.
    /// Returns `maxInt(u256)` when proven invalid so `destBlock` yields `null`.
    pub fn resolvedTarget(self: *const Analysis, pc: u16) ?u256 {
        const target = self.resolved_jumps.get(pc) orelse return null;
        return if (target == invalid_jump_pc) std.math.maxInt(u256) else target;
    }

    /// A jump whose destination is not resolved can land on `block`.
    pub fn dynamicDest(self: *const Analysis, block: Block) bool {
        return block.is_dest and jump_scan.isSet(&self.dynamic_dests, block.start_pc);
    }

    /// Index of the block that starts at the JUMPDEST at `target`.
    pub fn destBlock(self: *const Analysis, target: u256) ?u32 {
        if (target >= self.table_len) return null;
        const pc: u16 = @intCast(target);
        if (self.dest_map.len > 0) {
            invariant.assert(pc < self.dest_map.len, "Analysis destBlock: pc exceeds dest_map");
            const idx = self.dest_map[pc];
            return if (idx == no_block) null else idx;
        }
        var low: usize = 0;
        var high: usize = self.blocks.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const block = self.blocks.items[mid];
            if (block.start_pc == pc) return if (block.is_dest) @intCast(mid) else null;
            if (block.start_pc < pc) low = mid + 1 else high = mid;
        }
        return null;
    }
};

/// A block under construction.
const Open = struct {
    start_pc: u16,
    is_dest: bool,
    count: u16 = 0,
    height: i32 = 0,
    lowest: i32 = 0,
    highest: i32 = 0,
    /// A backward static jump inside the block targets its own JUMPDEST.
    loop: bool = false,

    fn add(self: *Open, shape: Shape) void {
        self.count += 1;
        self.height -= shape.pops;
        self.lowest = @min(self.lowest, self.height);
        self.height += shape.pushes;
        self.highest = @max(self.highest, self.height);
    }

    fn close(self: Open, end_pc: usize, falls_through: bool) Block {
        const cap = root.stack_capacity + 1;
        const min_stack: u16 = @intCast(@min(-self.lowest, cap));
        return .{
            .start_pc = self.start_pc,
            .end_pc = @intCast(end_pc),
            .count = self.count,
            .min_stack = min_stack,
            .max_growth = @intCast(@min(self.highest, cap)),
            .is_dest = self.is_dest,
            .falls_through = falls_through,
            .carry = if (self.loop) carryOf(min_stack) else 0,
        };
    }
};

/// Marks the JUMPDEST block at `target` as a loop header. `open` is the block
/// that holds the jump; every earlier block is already in `out`.
fn markLoop(out: *Analysis, open: *Open, target: u256) void {
    if (open.is_dest and open.start_pc == target) {
        open.loop = true;
        return;
    }
    const index = out.destBlock(target) orelse return;
    const header = &out.blocks.items[index];
    invariant.assert(header.is_dest, "analysis markLoop: loop header is not a JUMPDEST");
    header.carry = carryOf(header.min_stack);
    invariant.assert(header.carry <= header.min_stack, "analysis markLoop: carry exceeds min_stack");
    if (header.carry > 0) header.is_cold = false;
}

const SegTracker = struct {
    first_gas: u32 = 0,
    cur_gas: u32 = 0,
    start_extra: u16 = 0,
    in_first: bool = true,
    prev_ended: bool = false,

    fn reset(self: *SegTracker, next_extra: usize) void {
        self.* = .{ .start_extra = @intCast(next_extra) };
    }

    fn addInstr(
        self: *SegTracker,
        allocator: std.mem.Allocator,
        extra: *std.ArrayList(u32),
        kind: Kind,
        gas: u8,
    ) error{OutOfMemory}!void {
        if (self.prev_ended) {
            if (self.in_first) {
                self.first_gas = self.cur_gas;
                self.in_first = false;
            } else {
                try extra.append(allocator, self.cur_gas);
            }
            self.cur_gas = 0;
            self.prev_ended = false;
        }
        self.cur_gas += gas;
        if (kind.endsSegment()) self.prev_ended = true;
    }

    fn finish(self: *SegTracker, allocator: std.mem.Allocator, extra: *std.ArrayList(u32)) error{OutOfMemory}!u32 {
        if (self.in_first) return self.cur_gas;
        try extra.append(allocator, self.cur_gas);
        return self.first_gas;
    }
};

fn closeBlock(
    allocator: std.mem.Allocator,
    out: *Analysis,
    block: Open,
    seg: *SegTracker,
    end_pc: usize,
    falls_through: bool,
    cold_term: bool,
) error{OutOfMemory}!void {
    var closed = block.close(end_pc, falls_through);
    closed.extra_seg_start = seg.start_extra;
    closed.first_seg_gas = try seg.finish(allocator, &out.extra_seg_gas);
    closed.is_cold = cold_term and !falls_through and out.blocks.items.len > 0 and closed.carry == 0;
    try out.blocks.append(allocator, closed);
    seg.reset(out.extra_seg_gas.items.len);
}

fn isBitSet(bits: *const [(max_code_size + 7) / 8]u8, idx: usize) bool {
    return (bits[idx >> 3] & (@as(u8, 1) << @intCast(idx & 7))) != 0;
}

fn setBit(bits: *[(max_code_size + 7) / 8]u8, idx: usize) void {
    bits[idx >> 3] |= @as(u8, 1) << @intCast(idx & 7);
}

const abs_depth = 16;
const AbsStack = struct {
    /// Top-indexed abstract constants: `vals[0]` is TOS; `null` is unknown;
    /// `Analysis.invalid_jump_pc` is a known constant that is not a valid JUMPDEST.
    vals: [abs_depth]?u16 = @splat(null),

    fn push(self: *AbsStack, val: ?u16) void {
        var i: usize = abs_depth - 1;
        while (i > 0) : (i -= 1) self.vals[i] = self.vals[i - 1];
        self.vals[0] = val;
    }

    fn pop(self: *AbsStack) ?u16 {
        const top = self.vals[0];
        for (0..abs_depth - 1) |i| self.vals[i] = self.vals[i + 1];
        self.vals[abs_depth - 1] = null;
        return top;
    }

    fn step(
        self: *AbsStack,
        code: []const u8,
        valid_jd: *const [(max_code_size + 7) / 8]u8,
        instr: Instr,
        param_pushes: ?*const template.ParamMask,
    ) void {
        if (instr.kind == .push) {
            if (param_pushes) |mask| {
                if (mask.contains(instr.pc)) {
                    self.push(null);
                    return;
                }
            }
            const imm = instr.immediate(code);
            const c: u16 = if (imm < code.len and isBitSet(valid_jd, @intCast(imm)))
                @intCast(imm)
            else
                Analysis.invalid_jump_pc;
            self.push(c);
            return;
        }
        if (instr.op == 0x50) {
            _ = self.pop();
            return;
        }
        if (instr.op >= 0x80 and instr.op <= 0x8F) {
            self.push(self.vals[instr.op - 0x80]);
            return;
        }
        if (instr.op >= 0x90 and instr.op <= 0x9F) {
            const depth: usize = instr.op - 0x8F;
            if (depth < abs_depth) {
                std.mem.swap(?u16, &self.vals[0], &self.vals[depth]);
            } else {
                self.vals[0] = null;
            }
            return;
        }
        if (instr.kind == .jumpdest) return;
        const shape = instr.shape();
        for (0..shape.pops) |_| _ = self.pop();
        for (0..shape.pushes) |_| self.push(null);
    }

    /// Pairwise meet into `dst`. Returns true if `dst` changed (widened to `null`).
    fn joinInto(dst: *AbsStack, src: AbsStack) bool {
        var changed = false;
        for (&dst.vals, src.vals) |*d, s| {
            if (d.* != null and d.* != s) {
                d.* = null;
                changed = true;
            }
        }
        return changed;
    }
};

/// One past the last byte of the run of `0x5B` bytes that starts at `pc`.
pub fn jumpdestRunEnd(code: []const u8, pc: usize) usize {
    const Chunk = @Vector(32, u8);
    var end = pc;
    while (end + 32 <= code.len) : (end += 32) {
        const chunk: Chunk = code[end..][0..32].*;
        const other: u32 = @bitCast(chunk != @as(Chunk, @splat(0x5B)));
        if (other != 0) return end + @ctz(other);
    }
    while (end < code.len and code[end] == 0x5B) end += 1;
    return end;
}

/// The first index in `from..to` whose bit is set, or `to` when none is.
fn firstSetBit(bits: *const jump_scan.Bits, from: usize, to: usize) usize {
    var idx = from;
    while (idx < to) {
        if (idx & 7 == 0 and idx + 8 <= to and bits[idx >> 3] == 0) {
            idx += 8;
        } else if (isBitSet(bits, idx)) {
            return idx;
        } else {
            idx += 1;
        }
    }
    return to;
}

fn setBitRange(bits: *jump_scan.Bits, from: usize, to: usize) void {
    var idx = from;
    while (idx < to) {
        if (idx & 7 == 0 and idx + 8 <= to) {
            bits[idx >> 3] = 0xFF;
            idx += 8;
        } else {
            setBit(bits, idx);
            idx += 1;
        }
    }
}

fn buildValidJumpdests(code: []const u8) [(max_code_size + 7) / 8]u8 {
    var bits: [(max_code_size + 7) / 8]u8 = @splat(0);
    var pc: usize = 0;
    while (pc < code.len) {
        const op = code[pc];
        if (op == 0x5B) {
            const end = jumpdestRunEnd(code, pc);
            setBitRange(&bits, pc, end);
            pc = end;
            continue;
        }
        pc += 1 + pushLen(op);
    }
    return bits;
}

fn enqueueDest(
    allocator: std.mem.Allocator,
    states: *std.AutoHashMapUnmanaged(u16, AbsStack),
    worklist: *std.ArrayList(u16),
    pc: u16,
    incoming: AbsStack,
) error{OutOfMemory}!void {
    const gop = try states.getOrPut(allocator, pc);
    if (!gop.found_existing) {
        gop.value_ptr.* = incoming;
        try worklist.append(allocator, pc);
    } else if (gop.value_ptr.joinInto(incoming)) {
        try worklist.append(allocator, pc);
    }
}

/// Abstract states of the joining scan, keyed by the pc they hold at. `has`
/// mirrors the keys of `map` so a run of JUMPDESTs is skipped on a bit test.
const ScanStates = struct {
    map: std.AutoHashMapUnmanaged(u16, AbsStack) = .empty,
    has: jump_scan.Bits = @splat(0),
    worklist: std.ArrayList(u16) = .empty,
    /// JUMPDEST bytes the scan may still pass without recording a state.
    lazy_left: usize = 0,

    fn deinit(self: *ScanStates, allocator: std.mem.Allocator) void {
        self.map.deinit(allocator);
        self.worklist.deinit(allocator);
    }

    /// Joins `incoming` into the state of the jump destination `pc` and queues
    /// `pc` when that state is new or widened.
    fn enqueue(self: *ScanStates, allocator: std.mem.Allocator, pc: u16, incoming: AbsStack) error{OutOfMemory}!void {
        try enqueueDest(allocator, &self.map, &self.worklist, pc, incoming);
        setBit(&self.has, pc);
    }

    /// Joins the fallthrough `stack` into the JUMPDEST at `pc`. Returns false
    /// when the state there already covers `stack`, so the walk can stop.
    fn fallInto(self: *ScanStates, allocator: std.mem.Allocator, pc: u16, stack: *AbsStack) error{OutOfMemory}!bool {
        const gop = try self.map.getOrPut(allocator, pc);
        if (!gop.found_existing) {
            gop.value_ptr.* = stack.*;
            setBit(&self.has, pc);
            return true;
        }
        if (!gop.value_ptr.joinInto(stack.*)) return false;
        stack.* = gop.value_ptr.*;
        return true;
    }

    /// Length of the run of JUMPDESTs from `pc` that hold no state. A JUMPDEST
    /// leaves the abstract stack alone, so a walk that just passed one may
    /// pass these too: a later jump into the run records a state at its target
    /// and walks the rest of the run itself.
    fn plainRun(self: *ScanStates, code: []const u8, kinds: *const KindTable, pc: usize) usize {
        if (kinds[0x5B] != .jumpdest) return 0;
        const end = firstSetBit(&self.has, pc, jumpdestRunEnd(code, pc));
        const len = @min(end - pc, self.lazy_left);
        self.lazy_left -= len;
        return len;
    }
};

fn countBits(bits: *const jump_scan.Bits) usize {
    var total: usize = 0;
    for (bits) |byte| total += @popCount(byte);
    return total;
}

/// Sound bounded abstract-stack CFG pass: discovers all reachable static jump targets
/// (including hoisted `PUSH loop_pc; ...; DUPk; JUMPI` targets) while ignoring dead
/// code/metadata after terminators. Bails immediately with `true` (dynamic) on the
/// first unknown or multi-target jump, or when the worklist budget is exceeded.
fn scanJumpTargets(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    valid_jd: *const jump_scan.Bits,
    static_targets: *[(max_code_size + 7) / 8]u8,
    resolved: *std.AutoHashMapUnmanaged(u16, u16),
    param_pushes: ?*const template.ParamMask,
) error{OutOfMemory}!bool {
    if (code.len == 0) return false;
    var states: ScanStates = .{ .lazy_left = 4 * code.len };
    defer states.deinit(allocator);
    try states.enqueue(allocator, 0, .{});

    // Every JUMPDEST may be queued once, plus a fixed allowance for the
    // re-walks after a join; the instruction budget bounds the whole scan.
    const max_worklist_pops = 4096 + countBits(valid_jd);
    var instr_budget: usize = 32 * code.len + 4096;
    var pops: usize = 0;
    while (states.worklist.pop()) |start_pc| {
        pops += 1;
        if (pops > max_worklist_pops) return scanGiveUp(resolved);
        var stack = states.map.get(start_pc) orelse AbsStack{};
        var pc: usize = start_pc;
        var after_jumpdest = false;
        while (pc < code.len) {
            if (instr_budget == 0) return scanGiveUp(resolved);
            instr_budget -= 1;
            const instr = Instr.decode(code, kinds, @intCast(pc));
            if (instr.kind == .jumpdest and pc != start_pc) {
                const run = if (after_jumpdest) states.plainRun(code, kinds, pc) else 0;
                if (run > 0) {
                    pc += run;
                    continue;
                }
                if (!try states.fallInto(allocator, @intCast(pc), &stack)) break;
            }
            after_jumpdest = instr.kind == .jumpdest;
            pc = instr.next();
            if (instr.kind == .jump or instr.kind == .jumpi) {
                const target = stack.pop() orelse return scanGiveUp(resolved);
                if (instr.kind == .jumpi) _ = stack.pop();
                const gop = try resolved.getOrPut(allocator, instr.pc);
                if (!gop.found_existing) {
                    gop.value_ptr.* = target;
                } else if (gop.value_ptr.* != target) {
                    return scanGiveUp(resolved);
                }
                if (target != Analysis.invalid_jump_pc) {
                    setBit(static_targets, target);
                    try states.enqueue(allocator, target, stack);
                }
                if (instr.kind == .jump) break;
                continue;
            }
            stack.step(code, valid_jd, instr, param_pushes);
            if (instr.kind.terminates()) break;
        }
    }
    return false;
}

/// Ends the joining scan as dynamic: no jump stays resolved.
fn scanGiveUp(resolved: *std.AutoHashMapUnmanaged(u16, u16)) bool {
    resolved.clearRetainingCapacity();
    return true;
}

/// Resolves the jumps of `code` into `out.resolved_jumps`, `static_targets`
/// (JUMPDESTs that need a block) and `out.dynamic_dests`. Returns true when
/// some jump operand is not a pushed JUMPDEST pc, so every JUMPDEST is a
/// destination and no jump is resolved.
///
/// The joining scan runs first: it is the cheapest and settles code without
/// internal calls. With `out.call_scan`, the per-site scan then separates
/// polymorphic return jumps from the static jumps around them.
fn resolveJumps(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    static_targets: *jump_scan.Bits,
    out: *Analysis,
    param_pushes: ?*const template.ParamMask,
) error{OutOfMemory}!bool {
    if (code.len == 0) return false;
    const resolved = &out.resolved_jumps;
    // One walk of the code serves the joining scan, the per-site scan and
    // `dynamic_dests`. The walk is serial over every instruction.
    const valid_jd = buildValidJumpdests(code);
    if (!try scanJumpTargets(allocator, code, kinds, &valid_jd, static_targets, resolved, param_pushes)) return false;
    @memset(static_targets, 0);
    out.has_dynamic_jump = true;
    if (!out.call_scan) {
        out.dynamic_dests = valid_jd;
        return true;
    }
    const scan_out = jump_scan.Out{
        .targets = static_targets,
        .dynamic = &out.dynamic_dests,
        .resolved = resolved,
        .sets = &out.jump_sets,
    };
    const outcome = try jump_scan.scan(allocator, code, kinds, &valid_jd, param_pushes, .{}, scan_out);
    out.has_dynamic_jump = outcome != .static;
    if (outcome != .unknown) return false;
    resolved.clearRetainingCapacity();
    out.jump_sets.clear();
    out.dynamic_dests = valid_jd;
    return true;
}

/// Length of the run of JUMPDESTs from `pc` that no jump targets. After a
/// JUMPDEST each one only adds its gas and its count to the open block.
fn plainJumpdestRun(code: []const u8, kinds: *const KindTable, targets: *const jump_scan.Bits, pc: usize) usize {
    if (kinds[0x5B] != .jumpdest) return 0;
    return firstSetBit(targets, pc, jumpdestRunEnd(code, pc)) - pc;
}

/// Splits `code` (at most `max_code_size` bytes) into blocks. Returns false
/// when live code contains an unsupported opcode.
pub fn analyze(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    out: *Analysis,
) error{OutOfMemory}!bool {
    return analyzeWithParams(allocator, code, kinds, out, null, true);
}

/// Like `analyze`, treating any `PUSH32` in `param_pushes` as an unknown
/// runtime value so template compilations never specialize jump targets on it.
/// `entry_consts` selects the block-entry constant pass that fills
/// `block_consts`. Both backends read that table. The pass costs about a
/// fifth of an AArch64 compile (geomean over the `bench/compare` JIT
/// workloads) and halves the run time of a loop that keeps constants on the
/// stack across its header; `docs/performance/TWO-TIER-JIT-DESIGN.md` 8.7.
pub fn analyzeWithParams(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    out: *Analysis,
    param_pushes: ?*const template.ParamMask,
    entry_consts: bool,
) error{OutOfMemory}!bool {
    if (code.len > max_code_size) return false;
    // Pass 1: record every JUMPDEST a jump can reach (including hoisted DUPk
    // targets and the return addresses of internal calls). Unless some jump
    // operand is unknown, a JUMPDEST outside that set can only be entered by
    // fallthrough (or is dead code) and does not need to split basic blocks
    // or emit per-JUMPDEST gas checks/stack flushes.
    var static_targets: jump_scan.Bits = @splat(0);
    const any_dest = try resolveJumps(allocator, code, kinds, &static_targets, out, param_pushes);

    var live = true;
    var open: ?Open = null;
    var seg: SegTracker = .{};
    var pushed: ?Instr = null;
    var dest_count: u32 = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const instr = Instr.decode(code, kinds, @intCast(pc));
        pc = instr.next();
        const end_pc = @min(pc, code.len);
        const before = pushed;
        const is_param_push = if (param_pushes) |mask| mask.contains(instr.pc) else false;
        pushed = if (instr.kind == .push and !is_param_push) instr else null;

        var opens_dest = false;
        if (instr.kind == .jumpdest) {
            const is_target = any_dest or
                ((static_targets[instr.pc >> 3] & (@as(u8, 1) << @intCast(instr.pc & 7))) != 0);
            if (is_target) {
                if (open) |block| try closeBlock(allocator, out, block, &seg, instr.pc, true, false);
                open = null;
                live = true;
                opens_dest = true;
                dest_count += 1;
                out.table_len = @as(u32, instr.pc) + 1;
            }
        }
        if (!live) continue;
        if (instr.kind == .unsupported) return false;
        out.live_instrs += 1;
        if (!instr.kind.isStackOnly()) out.live_non_push += 1;
        if (instr.kind.isHeavy()) out.live_heavy_ops += 1;
        if (instr.kind.isSlowStub()) out.live_slow_ops += 1;
        if (instr.kind == .keccak) out.uses_keccak = true;
        if (instr.kind == .host or instr.kind == .host_exit) {
            out.uses_host = true;
            if (instr.op == 0x54 or instr.op == 0x55 or instr.op == 0x5C or instr.op == 0x5D) {
                out.env_mask.storage = true;
            }
        }
        if (instr.kind == .env_address or instr.kind == .env_word or instr.kind == .env_u64) {
            out.env_mask.record(instr.op);
        }
        var block = open orelse Open{ .start_pc = instr.pc, .is_dest = opens_dest };
        const shape = instr.shape();
        block.add(shape);
        try seg.addInstr(allocator, &out.extra_seg_gas, instr.kind, shape.gas);
        if (instr.kind == .jump or instr.kind == .jumpi) {
            const target_opt: ?u256 = if (before) |push|
                push.immediate(code)
            else
                out.resolvedTarget(instr.pc);
            if (target_opt) |target| {
                if (target <= instr.pc) markLoop(out, &block, target);
            }
        }
        if (instr.kind.terminates()) {
            const is_cold_term = instr.kind == .revert or instr.kind == .invalid;
            try closeBlock(allocator, out, block, &seg, end_pc, false, is_cold_term);
            open = null;
            live = false;
            continue;
        }
        if (instr.kind == .jumpi) {
            try closeBlock(allocator, out, block, &seg, end_pc, true, false);
            open = null;
            continue;
        }
        if (instr.kind == .jumpdest and !any_dest) {
            const run = plainJumpdestRun(code, kinds, &static_targets, pc);
            block.count += @intCast(run);
            seg.cur_gas += @as(u32, @intCast(run)) * shape.gas;
            out.live_instrs += @intCast(run);
            pc += run;
        }
        open = block;
    }
    if (open) |block| try closeBlock(allocator, out, block, &seg, code.len, true, false);
    out.uses_frame_env = out.env_mask.anyFrame();
    out.uses_tx_env = out.env_mask.anyTx();
    if (dest_count >= 16 and out.table_len > 0) {
        const map = try allocator.alloc(u16, out.table_len);
        @memset(map, no_block);
        for (out.blocks.items, 0..) |block, idx| {
            if (block.is_dest) map[block.start_pc] = @intCast(idx);
        }
        out.dest_map = map;
    }
    for (out.blocks.items) |*blk| {
        if (blk.carry > 0) blk.is_cold = false;
    }
    if (entry_consts) try propagateBlockConstants(allocator, code, kinds, out, param_pushes);
    return true;
}

/// Interns distinct `u256` constants observed during `propagateBlockConstants`
/// into 16-bit IDs so each block's `ConstAbsStack` shrinks from 832 B to 40 B
/// (20.8x smaller, fitting L1D even on 2000-block contracts). IDs `0` and `1`
/// represent constants `0` and `1` directly with zero hash-map lookups.
const ConstPool = struct {
    vals: std.ArrayList(u256) = .empty,
    map: std.AutoHashMapUnmanaged(u256, u16) = .empty,
    overflow: bool = false,

    fn deinit(self: *ConstPool, allocator: std.mem.Allocator) void {
        self.vals.deinit(allocator);
        self.map.deinit(allocator);
    }

    fn intern(self: *ConstPool, allocator: std.mem.Allocator, value: u256) error{OutOfMemory}!?u16 {
        if (value <= 1) return @intCast(value);
        if (self.overflow) return null;
        const gop = try self.map.getOrPut(allocator, value);
        if (gop.found_existing) return gop.value_ptr.*;
        if (self.vals.items.len >= std.math.maxInt(u16) - 1) {
            _ = self.map.remove(value);
            self.overflow = true;
            return null;
        }
        errdefer _ = self.map.remove(value);
        try self.vals.append(allocator, value);
        const id: u16 = @intCast(self.vals.items.len + 1); // 2..65535; 0 and 1 are inline
        gop.value_ptr.* = id;
        return id;
    }

    inline fn resolve(self: *const ConstPool, id: u16) u256 {
        return if (id <= 1) id else self.vals.items[id - 2];
    }
};

/// The top `const_depth` stack slots as interned constant IDs, stored as a ring.
/// Stack slot `depth` (0 is the top) lives at `ids[(top + depth) % const_depth]`,
/// with `known_mask` bit `(top + depth) % const_depth` indicating whether that
/// slot holds a known constant. Total size is 40 bytes (vs 832 bytes inline).
const ConstAbsStack = struct {
    ids: [const_depth]u16 = @splat(0),
    /// Bit `i` (0 <= i < const_depth) is set iff ring slot `i` holds a known constant ID.
    known_mask: u32 = 0,
    /// Index in `ids` of the top stack slot.
    top: u8 = 0,
    /// True once at least one CFG path has reached this block.
    reached: bool = false,

    comptime {
        if (const_depth > 32) @compileError("ConstAbsStack.known_mask requires const_depth <= 32");
    }

    inline fn index(self: *const ConstAbsStack, depth: usize) usize {
        invariant.assert(self.top < const_depth and depth < const_depth, "ConstAbsStack index: out of the window");
        const at = self.top + depth;
        return if (at >= const_depth) at - const_depth else at;
    }

    inline fn getId(self: *const ConstAbsStack, depth: usize) ?u16 {
        const slot = self.index(depth);
        return if ((self.known_mask & (@as(u32, 1) << @intCast(slot))) != 0) self.ids[slot] else null;
    }

    fn get(self: *const ConstAbsStack, pool: *const ConstPool, depth: usize) ?u256 {
        return if (self.getId(depth)) |id| pool.resolve(id) else null;
    }

    /// The deepest slot becomes the top slot: its old value leaves the window.
    fn pushId(self: *ConstAbsStack, id: ?u16) void {
        self.top = if (self.top == 0) const_depth - 1 else self.top - 1;
        const bit = @as(u32, 1) << @intCast(self.top);
        if (id) |v| {
            self.ids[self.top] = v;
            self.known_mask |= bit;
        } else {
            self.known_mask &= ~bit;
        }
    }

    /// The top slot becomes the deepest slot, whose value is unknown.
    fn popId(self: *ConstAbsStack) ?u16 {
        const slot = self.top;
        const bit = @as(u32, 1) << @intCast(slot);
        const value: ?u16 = if ((self.known_mask & bit) != 0) self.ids[slot] else null;
        self.known_mask &= ~bit;
        self.top = if (slot + 1 == const_depth) 0 else slot + 1;
        return value;
    }

    fn swapTop(self: *ConstAbsStack, depth: usize) void {
        const a = self.top;
        const b = self.index(depth);
        const bit_a = @as(u32, 1) << @intCast(a);
        const bit_b = @as(u32, 1) << @intCast(b);
        const ka = (self.known_mask & bit_a) != 0;
        const kb = (self.known_mask & bit_b) != 0;
        if (ka != kb) self.known_mask ^= (bit_a | bit_b);
        std.mem.swap(u16, &self.ids[a], &self.ids[b]);
    }

    /// The window in stack order: element 0 is the top.
    fn entryConsts(self: *const ConstAbsStack, pool: *const ConstPool) EntryConsts {
        var out: EntryConsts = undefined;
        for (&out, 0..) |*slot, depth| slot.* = self.get(pool, depth);
        return out;
    }

    fn foldPureBinary(op: u8, a: u256, b: u256) ?u256 {
        return switch (op) {
            0x01 => a +% b,
            0x02 => a *% b,
            0x03 => a -% b,
            0x10 => @intFromBool(a < b),
            0x11 => @intFromBool(a > b),
            0x14 => @intFromBool(a == b),
            0x16 => a & b,
            0x17 => a | b,
            0x18 => a ^ b,
            0x1A => if (a >= 32) 0 else (b >> @intCast((31 - a) * 8)) & 0xFF,
            0x1B => if (a >= 256) 0 else b << @intCast(a),
            0x1C => if (a >= 256) 0 else b >> @intCast(a),
            0x1D => blk: {
                const s: i256 = @bitCast(b);
                if (a >= 256) break :blk if (s < 0) std.math.maxInt(u256) else 0;
                break :blk @bitCast(s >> @intCast(a));
            },
            else => null,
        };
    }

    fn step(
        self: *ConstAbsStack,
        allocator: std.mem.Allocator,
        pool: *ConstPool,
        code: []const u8,
        instr: Instr,
        param_pushes: ?*const template.ParamMask,
    ) error{OutOfMemory}!void {
        if (instr.kind == .push) {
            if (param_pushes) |mask| {
                if (mask.contains(instr.pc)) {
                    self.pushId(null);
                    return;
                }
            }
            self.pushId(try pool.intern(allocator, instr.immediate(code)));
            return;
        }
        if (instr.op == 0x50) {
            _ = self.popId();
            return;
        }
        if (instr.op >= 0x80 and instr.op <= 0x8F) {
            self.pushId(self.getId(instr.op - 0x80));
            return;
        }
        if (instr.op >= 0x90 and instr.op <= 0x9F) {
            self.swapTop(instr.op - 0x8F);
            return;
        }
        if (instr.kind == .jumpdest) return;
        const shape = instr.shape();
        if (shape.pops == 1 and shape.pushes == 1 and (instr.op == 0x15 or instr.op == 0x19)) {
            const a = self.popId();
            const res: ?u16 = if (a) |id| blk: {
                const v = pool.resolve(id);
                const folded: u256 = if (instr.op == 0x15) @intFromBool(v == 0) else ~v;
                break :blk try pool.intern(allocator, folded);
            } else null;
            self.pushId(res);
            return;
        }
        if (shape.pops == 2 and shape.pushes == 1) {
            const a = self.popId();
            const b = self.popId();
            const res: ?u16 = if (a != null and b != null) blk: {
                const folded = foldPureBinary(instr.op, pool.resolve(a.?), pool.resolve(b.?)) orelse break :blk null;
                break :blk try pool.intern(allocator, folded);
            } else null;
            self.pushId(res);
            return;
        }
        for (0..shape.pops) |_| _ = self.popId();
        for (0..shape.pushes) |_| self.pushId(null);
    }

    /// Pairwise meet into `dst`, slot by stack depth, iterating only over
    /// currently-known bits of `dst`. Returns true if any bit widened to unknown.
    fn joinInto(dst: *ConstAbsStack, src: *const ConstAbsStack) bool {
        if (dst.known_mask == 0) return false;
        var changed = false;
        var mask = dst.known_mask;
        while (mask != 0) {
            const d_slot: u5 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const depth: usize = if (d_slot >= dst.top) d_slot - dst.top else @as(usize, d_slot) + const_depth - dst.top;
            const s_slot = src.index(depth);
            const s_known = (src.known_mask & (@as(u32, 1) << @intCast(s_slot))) != 0;
            if (!s_known or dst.ids[d_slot] != src.ids[s_slot]) {
                dst.known_mask &= ~(@as(u32, 1) << d_slot);
                changed = true;
            }
        }
        return changed;
    }

    fn hasAnyIn(self: *const ConstAbsStack, limit: usize) bool {
        if (self.known_mask == 0 or limit == 0) return false;
        const n = @min(limit, const_depth);
        if (n == const_depth) return true;
        const lo_count: usize = @min(n, const_depth - self.top);
        const lo_mask: u32 = ((@as(u32, 1) << @intCast(lo_count)) - 1) << @intCast(self.top);
        const hi_count: usize = n - lo_count;
        const hi_mask: u32 = if (hi_count > 0) (@as(u32, 1) << @intCast(hi_count)) - 1 else 0;
        return (self.known_mask & (lo_mask | hi_mask)) != 0;
    }
};

const max_const_prop_blocks = 2048;

fn enqueueConstBlock(
    allocator: std.mem.Allocator,
    states: []ConstAbsStack,
    worklist: *std.ArrayList(u32),
    in_worklist: *[max_const_prop_blocks / 64]u64,
    idx: u32,
    incoming: *const ConstAbsStack,
) error{OutOfMemory}!void {
    const cur = &states[idx];
    const should_enqueue = if (cur.reached) cur.joinInto(incoming) else blk: {
        cur.* = incoming.*;
        cur.reached = true;
        break :blk true;
    };
    if (!should_enqueue) return;
    const word = idx >> 6;
    const bit = @as(u64, 1) << @intCast(idx & 63);
    if ((in_worklist[word] & bit) == 0) {
        in_worklist[word] |= bit;
        try worklist.append(allocator, idx);
    }
}

/// Sound monotone dataflow pass over `out.blocks`: discovers stack slots in
/// `0..const_depth` whose value is an identical compile-time constant on every
/// path entering a block (e.g. hoisted bitmasks and shift amounts across loops).
fn propagateBlockConstants(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    out: *Analysis,
    param_pushes: ?*const template.ParamMask,
) error{OutOfMemory}!void {
    const blocks = out.blocks.items;
    if (blocks.len <= 1 or blocks.len > max_const_prop_blocks) return;
    const states = try allocator.alloc(ConstAbsStack, blocks.len);
    defer allocator.free(states);
    @memset(states, .{});
    var pool: ConstPool = .{};
    defer pool.deinit(allocator);
    var worklist: std.ArrayList(u32) = .empty;
    defer worklist.deinit(allocator);
    var in_worklist: [max_const_prop_blocks / 64]u64 = @splat(0);

    const unknown: ConstAbsStack = .{};
    try enqueueConstBlock(allocator, states, &worklist, &in_worklist, 0, &unknown);
    if (out.has_dynamic_jump) {
        for (blocks, 0..) |blk, i| {
            if (out.dynamicDest(blk)) try enqueueConstBlock(allocator, states, &worklist, &in_worklist, @intCast(i), &unknown);
        }
    }

    var steps: usize = 0;
    const max_worklist_pops = 4096;
    while (worklist.items.len > 0) {
        steps += 1;
        if (steps > max_worklist_pops) return;
        const idx = worklist.pop().?;
        in_worklist[idx >> 6] &= ~(@as(u64, 1) << @intCast(idx & 63));
        const blk = blocks[idx];
        var stack = states[idx];
        var pc: u32 = blk.start_pc;
        var jumped = false;
        while (pc < blk.end_pc) {
            const instr = Instr.decode(code, kinds, pc);
            pc = instr.next();
            if (instr.kind == .jump or instr.kind == .jumpi) {
                const popped_id = stack.popId();
                if (instr.kind == .jumpi) _ = stack.popId();
                const target_opt: ?u256 = if (popped_id) |id| pool.resolve(id) else out.resolvedTarget(@intCast(instr.pc));
                if (target_opt) |target| {
                    if (out.destBlock(target)) |dst_idx| {
                        try enqueueConstBlock(allocator, states, &worklist, &in_worklist, dst_idx, &stack);
                    }
                }
                if (instr.kind == .jumpi and blk.falls_through and idx + 1 < blocks.len) {
                    try enqueueConstBlock(allocator, states, &worklist, &in_worklist, idx + 1, &stack);
                }
                jumped = true;
                break;
            }
            try stack.step(allocator, &pool, code, instr, param_pushes);
        }
        if (!jumped and blk.falls_through and idx + 1 < blocks.len) {
            try enqueueConstBlock(allocator, states, &worklist, &in_worklist, idx + 1, &stack);
        }
    }

    for (blocks, states, 0..) |blk, *state, i| {
        if (blk.min_stack == 0 or !state.reached) continue;
        if (state.hasAnyIn(blk.min_stack)) {
            try out.block_consts.put(allocator, @intCast(i), state.entryConsts(&pool));
        }
    }
}

test "analysis splits blocks and drops dead code" {
    const allocator = std.testing.allocator;
    // PUSH1 4 JUMP INVALID(dead SLOAD) JUMPDEST STOP
    const code = [_]u8{ 0x60, 0x04, 0x56, 0x54, 0x5B, 0x00 };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(usize, 2), an.blocks.items.len);
    try std.testing.expectEqual(@as(?u32, 1), an.destBlock(4));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(0));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(3));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(5));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(std.math.maxInt(u256)));
    try std.testing.expectEqual(@as(u32, 5), an.table_len);
    try std.testing.expectEqual(@as(u16, 1), an.blocks.items[0].max_growth);
    try std.testing.expectEqual(Block{
        .first_seg_gas = 11,
        .start_pc = 0,
        .end_pc = 3,
        .count = 2,
        .min_stack = 0,
        .max_growth = 1,
        .is_dest = false,
        .falls_through = false,
    }, an.blocks.items[0]);
}

test "analysis rejects live unsupported opcodes" {
    const allocator = std.testing.allocator;
    const code = [_]u8{ 0x60, 0x00, 0x54, 0x00 }; // PUSH1 0 SLOAD STOP
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(!try analyze(allocator, &code, &kinds, &an));
}

test "analysis stack bounds" {
    const allocator = std.testing.allocator;
    // DUP2 ADD POP PUSH1 1 PUSH1 2 STOP: needs 2, peaks +1
    const code = [_]u8{ 0x81, 0x01, 0x50, 0x60, 0x01, 0x60, 0x02, 0x00 };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(u16, 2), an.blocks.items[0].min_stack);
    try std.testing.expectEqual(@as(u16, 1), an.blocks.items[0].max_growth);
}

test "analysis caps stack bounds that can never be met" {
    const allocator = std.testing.allocator;
    const code = try allocator.alloc(u8, max_code_size);
    defer allocator.free(code);
    const kinds = kindTable(.{});
    for ([_]u8{ 0x50, 0x5F }) |op| {
        @memset(code, op);
        var an: Analysis = .{};
        defer an.deinit(allocator);
        try std.testing.expect(try analyze(allocator, code, &kinds, &an));
        const block = an.blocks.items[0];
        try std.testing.expectEqual(@as(u16, max_code_size), block.count);
        const capped: u16 = root.stack_capacity + 1;
        try std.testing.expectEqual(if (op == 0x50) capped else 0, block.min_stack);
        try std.testing.expectEqual(if (op == 0x5F) capped else 0, block.max_growth);
    }
}

test "a truncated PUSH ends its block at the code length and pads its immediate" {
    const allocator = std.testing.allocator;
    const code = [_]u8{ 0x5B, 0x7F, 0xAB, 0xCD };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(u16, 4), an.blocks.items[0].end_pc);
    try std.testing.expect(an.blocks.items[0].falls_through);
    const push = Instr.decode(&code, &kinds, 1);
    try std.testing.expectEqual(@as(u32, 34), push.next());
    try std.testing.expectEqual(@as(u256, 0xABCD) << 240, push.immediate(&code));
}

test "options turn fork-gated opcodes into invalid and KECCAK256 into unsupported" {
    const all = kindTable(.{ .clz = true });
    const none = kindTable(.{ .push0 = false, .mcopy = false, .shifts = false, .revert = false, .keccak256 = false });
    for ([_]u8{ 0x1B, 0x1C, 0x1D, 0x1E, 0x5E, 0x5F, 0xFD }) |op| {
        try std.testing.expect(all[op] != .invalid and all[op] != .unsupported);
        try std.testing.expectEqual(Kind.invalid, none[op]);
        const disabled = Instr{ .pc = 0, .op = op, .kind = none[op] };
        try std.testing.expectEqual(@as(u8, 0), disabled.shape().gas);
        try std.testing.expectEqual(@as(u8, 0), disabled.shape().pops);
    }
    try std.testing.expectEqual(Kind.keccak, all[0x20]);
    try std.testing.expectEqual(Kind.unsupported, none[0x20]);
    try std.testing.expectEqual(Kind.unsupported, all[0x54]);
    try std.testing.expectEqual(Kind.invalid, all[0xFE]);
}

test "a backward static jump marks its JUMPDEST as a loop header" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    // The fibonacci loop: the header at pc 5 reads three items and is the
    // target of `PUSH1 5 JUMP`; the exit at pc 26 is only jumped to forward.
    const fibonacci = [_]u8{
        0x5F, 0x35, 0x5F, 0x60, 0x01, 0x5B, 0x82, 0x15, 0x60, 0x1A, 0x57, 0x81, 0x81,
        0x01, 0x91, 0x50, 0x90, 0x91, 0x60, 0x01, 0x90, 0x03, 0x91, 0x60, 0x05, 0x56,
        0x5B, 0x91, 0x50, 0x50, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3,
    };
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &fibonacci, &kinds, &an));
    try std.testing.expectEqual(@as(usize, 4), an.blocks.items.len);
    try std.testing.expectEqual(@as(u8, 0), an.blocks.items[0].carry);
    try std.testing.expectEqual(@as(u16, 3), an.blocks.items[1].min_stack);
    try std.testing.expectEqual(@as(u8, max_carry), an.blocks.items[1].carry);
    try std.testing.expectEqual(@as(u8, 0), an.blocks.items[2].carry);
    try std.testing.expectEqual(@as(u8, 0), an.blocks.items[3].carry);

    // A block that jumps back to its own JUMPDEST: JUMPDEST DUP1 PUSH0 JUMPI STOP.
    const self_loop = [_]u8{ 0x5B, 0x80, 0x5F, 0x57, 0x00 };
    var own: Analysis = .{};
    defer own.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &self_loop, &kinds, &own));
    try std.testing.expectEqual(@as(u8, 1), own.blocks.items[0].carry);

    // A header that reads nothing carries nothing; a PUSH in another block
    // or a jump to a non-JUMPDEST marks nothing.
    const plain = [_]u8{ 0x5B, 0x5F, 0x56, 0x5B, 0x60, 0x01, 0x5B, 0x56, 0x00 };
    var none: Analysis = .{};
    defer none.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &plain, &kinds, &none));
    for (none.blocks.items) |block| try std.testing.expectEqual(@as(u8, 0), block.carry);
}

test "non-target JUMPDESTs without dynamic jumps coalesce into enclosing block" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    // PUSH1 5; JUMPDEST(pc=2); [1000 x JUMPDEST]; PUSH1 1; SWAP1; SUB; DUP1; PUSH1 2; JUMPI; STOP
    var code: [2 + 1 + 1000 + 8]u8 = undefined;
    code[0] = 0x60;
    code[1] = 0x05;
    code[2] = 0x5B;
    @memset(code[3..1003], 0x5B);
    code[1003] = 0x60;
    code[1004] = 0x01;
    code[1005] = 0x90;
    code[1006] = 0x03;
    code[1007] = 0x80;
    code[1008] = 0x60;
    code[1009] = 0x02;
    code[1010] = 0x57;
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    // Only 2 blocks: entry (pc 0..2) and the entire loop body (pc 2..1011)!
    try std.testing.expectEqual(@as(usize, 2), an.blocks.items.len);
    try std.testing.expectEqual(@as(u16, 1007), an.blocks.items[1].count);
    try std.testing.expectEqual(@as(?u32, 1), an.destBlock(2));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(3));
}

test "scanJumpTargets resolves hoisted DUP loop targets, ignores dead metadata, and detects dynamic jumps" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});

    // Hoisted loop PC: PUSH1 4; PUSH1 5; JUMPDEST(pc=4); [30 x JUMPDEST]; PUSH1 1; SWAP1; SUB; DUP1; DUP3; JUMPI; STOP;
    // followed by unreachable CBOR-like metadata bytes containing 0x56 (JUMP) and 0x57 (JUMPI).
    var hoisted: [4 + 1 + 30 + 8 + 4]u8 = undefined;
    hoisted[0] = 0x60;
    hoisted[1] = 0x04;
    hoisted[2] = 0x60;
    hoisted[3] = 0x05;
    @memset(hoisted[4..35], 0x5B);
    hoisted[35] = 0x60;
    hoisted[36] = 0x01;
    hoisted[37] = 0x90;
    hoisted[38] = 0x03;
    hoisted[39] = 0x80;
    hoisted[40] = 0x82; // DUP3 -> hoisted loop target pc=4
    hoisted[41] = 0x57; // JUMPI
    hoisted[42] = 0x00; // STOP
    hoisted[43] = 0x56; // dead metadata JUMP
    hoisted[44] = 0x57; // dead metadata JUMPI
    hoisted[45] = 0x5B; // dead JUMPDEST
    hoisted[46] = 0xFE;
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &hoisted, &kinds, &an));
    try std.testing.expectEqual(@as(?u256, 4), an.resolvedTarget(41));
    // All 30 fallthrough JUMPDESTs coalesce into the loop block (only 3 blocks: entry, loop, STOP).
    try std.testing.expectEqual(@as(usize, 3), an.blocks.items.len);
    try std.testing.expectEqual(@as(?u32, 1), an.destBlock(4));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(5));

    // PUSH1 0x5B inside immediate is NOT a valid JUMPDEST; jumping to pc=1 resolves to invalid_jump_pc.
    const bad_imm = [_]u8{ 0x60, 0x5B, 0x60, 0x01, 0x56 };
    var an_bad: Analysis = .{};
    defer an_bad.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &bad_imm, &kinds, &an_bad));
    try std.testing.expectEqual(@as(?u256, std.math.maxInt(u256)), an_bad.resolvedTarget(4));

    // Dynamic jump from CALLDATALOAD must clear resolved_jumps and split all JUMPDESTs.
    const dyn = [_]u8{ 0x5F, 0x35, 0x56, 0x5B, 0x5B, 0x00 };
    var an_dyn: Analysis = .{};
    defer an_dyn.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &dyn, &kinds, &an_dyn));
    try std.testing.expectEqual(@as(?u256, null), an_dyn.resolvedTarget(2));
    try std.testing.expect(an_dyn.destBlock(3) != null);
    try std.testing.expect(an_dyn.destBlock(4) != null);

    // Forward diamond merge must keep carry == 0 (no carry ping-pong).
    const fwd = [_]u8{
        0x60, 0x01, // 0: PUSH1 1
        0x5F, 0x35, // 2: PUSH0 CALLDATALOAD
        0x60, 0x0C, 0x57, // 4: PUSH1 12 JUMPI
        0x60, 0x02, // 7: PUSH1 2
        0x60, 0x0F, 0x56, // 9: PUSH1 15 JUMP
        0x5B, // 12: JUMPDEST
        0x60, 0x03, // 13: PUSH1 3
        0x5B, // 15: JUMPDEST (forward merge)
        0x01, 0x50, 0x00, // 16: ADD POP STOP
    };
    var an_fwd: Analysis = .{};
    defer an_fwd.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &fwd, &kinds, &an_fwd));
    for (an_fwd.blocks.items) |block| try std.testing.expectEqual(@as(u8, 0), block.carry);
}

test "a polymorphic return jump leaves static jumps resolved and unreached JUMPDESTs merged" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    //  0: PUSH1 9 PUSH1 23 JUMP                    call f, return to 9
    //  5: JUMPDEST INVALID INVALID INVALID         dead
    //  9: JUMPDEST JUMPDEST PUSH1 17 PUSH1 23 JUMP call f, return to 17
    // 16: INVALID
    // 17: JUMPDEST PUSH1 21 JUMP                   static jump
    // 21: JUMPDEST STOP
    // 23: JUMPDEST JUMP                            f returns to 9 or 17
    const code = [_]u8{
        0x60, 0x09, 0x60, 0x17, 0x56, 0x5B, 0xFE, 0xFE, 0xFE, 0x5B, 0x5B, 0x60, 0x11,
        0x60, 0x17, 0x56, 0xFE, 0x5B, 0x60, 0x15, 0x56, 0x5B, 0x00, 0x5B, 0x56,
    };
    var an: Analysis = .{ .call_scan = true };
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expect(an.has_dynamic_jump);
    try std.testing.expectEqual(@as(?u256, 23), an.resolvedTarget(4));
    try std.testing.expectEqual(@as(?u256, 23), an.resolvedTarget(15));
    try std.testing.expectEqual(@as(?u256, 21), an.resolvedTarget(20));
    try std.testing.expectEqual(@as(?u256, null), an.resolvedTarget(24));
    // The dead JUMPDEST at 5 and the fallthrough JUMPDEST at 10 start no block.
    try std.testing.expectEqual(@as(usize, 5), an.blocks.items.len);
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(5));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(10));
    try std.testing.expectEqual(@as(u16, 5), an.blocks.items[1].count);
    try std.testing.expectEqualSlices(u16, &.{ 9, 17 }, an.jump_sets.of(24).?);
    // Only the two return addresses are jump-table destinations.
    for ([_]u16{ 9, 17 }) |pc| try std.testing.expect(an.dynamicDest(an.blocks.items[an.destBlock(pc).?]));
    for ([_]u16{ 21, 23 }) |pc| try std.testing.expect(!an.dynamicDest(an.blocks.items[an.destBlock(pc).?]));
    try std.testing.expect(!an.dynamicDest(an.blocks.items[0]));

    // One computed destination makes every JUMPDEST a destination and resolves nothing.
    const open = [_]u8{ 0x5F, 0x35, 0x56 } ++ code;
    var an_open: Analysis = .{ .call_scan = true };
    defer an_open.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &open, &kinds, &an_open));
    try std.testing.expect(an_open.has_dynamic_jump);
    try std.testing.expectEqual(@as(usize, 0), an_open.resolved_jumps.count());
    try std.testing.expectEqual(@as(usize, 0), an_open.jump_sets.runs.count());
    for ([_]u16{ 8, 12, 13, 20, 24, 26 }) |pc| {
        try std.testing.expect(an_open.dynamicDest(an_open.blocks.items[an_open.destBlock(pc).?]));
    }

    // Without a second call site the return jump is static and nothing is dynamic.
    const single = [_]u8{ 0x60, 0x05, 0x60, 0x07, 0x56, 0x5B, 0x00, 0x5B, 0x56 };
    var an_single: Analysis = .{ .call_scan = true };
    defer an_single.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &single, &kinds, &an_single));
    try std.testing.expect(!an_single.has_dynamic_jump);
    try std.testing.expectEqual(@as(?u256, 5), an_single.resolvedTarget(8));
    for (an_single.blocks.items) |block| try std.testing.expect(!an_single.dynamicDest(block));

    // Without `call_scan` the polymorphic return keeps every JUMPDEST a destination.
    var an_off: Analysis = .{};
    defer an_off.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an_off));
    try std.testing.expect(an_off.has_dynamic_jump);
    try std.testing.expectEqual(@as(usize, 0), an_off.resolved_jumps.count());
    try std.testing.expectEqual(@as(usize, 7), an_off.blocks.items.len);
    for ([_]u16{ 5, 9, 10, 17, 21, 23 }) |pc| {
        try std.testing.expect(an_off.dynamicDest(an_off.blocks.items[an_off.destBlock(pc).?]));
    }
}

test "scanJumpTargets handles multi-callsite bailout, SWAP16 widening, and coalesced JUMPDEST with truncated PUSH" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(Options.forFork(.osaka));

    // 1. Multi-callsite subroutine: two callsites push distinct return PCs (16 and 18)
    // and jump to shared helper at 20 (`JUMPDEST; JUMP`). Must bail to dynamic and preserve
    // all JUMPDESTs in `dest_map`.
    const sub_code = [_]u8{
        0x5F, 0x35, // 0: PUSH0 CALLDATALOAD
        0x60, 10, 0x57, // 2: PUSH1 10 JUMPI
        0x60, 16, 0x60, 20, 0x56, // 5: PUSH1 16 PUSH1 20 JUMP (callsite 1 -> helper)
        0x5B, // 10: JUMPDEST
        0x60, 18, 0x60, 20, 0x56, // 11: PUSH1 18 PUSH1 20 JUMP (callsite 2 -> helper)
        0x5B, 0x00, // 16: JUMPDEST STOP (return 1)
        0x5B, 0x00, // 18: JUMPDEST STOP (return 2)
        0x5B, 0x56, // 20: JUMPDEST JUMP (shared helper)
    };

    var an_sub: Analysis = .{};
    defer an_sub.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &sub_code, &kinds, &an_sub));
    try std.testing.expectEqual(@as(?u256, null), an_sub.resolvedTarget(21));
    try std.testing.expect(an_sub.destBlock(10) != null);
    try std.testing.expect(an_sub.destBlock(16) != null);
    try std.testing.expect(an_sub.destBlock(18) != null);
    try std.testing.expect(an_sub.destBlock(20) != null);

    // 2. SWAP16 widening: valid target pushed at depth 16 (>= AbsStack.abs_depth),
    // swapped to top via SWAP16 (0x9F), then JUMP. AbsStack must widen top to null
    // and bail to dynamic rather than resolving a stale target.
    var swap16_code: std.ArrayList(u8) = .empty;
    defer swap16_code.deinit(allocator);
    try swap16_code.appendSlice(allocator, &.{ 0x60, 21 }); // push target pc 21 (depth 16 after 16 PUSH0s)
    for (0..16) |_| try swap16_code.append(allocator, 0x5F); // 16x PUSH0
    try swap16_code.appendSlice(allocator, &.{ 0x9F, 0x56 }); // SWAP16 (pc 18), JUMP (pc 19)
    try swap16_code.appendSlice(allocator, &.{ 0x00, 0x5B, 0x00 }); // STOP (20), JUMPDEST (21), STOP (22)

    var an_swap: Analysis = .{};
    defer an_swap.deinit(allocator);
    try std.testing.expect(try analyze(allocator, swap16_code.items, &kinds, &an_swap));
    try std.testing.expectEqual(@as(?u256, null), an_swap.resolvedTarget(19));
    try std.testing.expect(an_swap.destBlock(21) != null);

    // 3. Coalesced JUMPDEST followed by truncated PUSH32 at end of code.
    const trunc_code = [_]u8{
        0x5F, // 0: PUSH0
        0x5B, // 1: JUMPDEST (coalesced — no static jump targets it)
        0x7F, 0xAA, 0xBB, // 2: truncated PUSH32 (only 2 immediate bytes)
    };
    var an_trunc: Analysis = .{};
    defer an_trunc.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &trunc_code, &kinds, &an_trunc));
    try std.testing.expectEqual(@as(usize, 1), an_trunc.blocks.items.len);
}

test "propagateBlockConstants preserves hoisted masks/shifts across loops and widens conflicting or dynamic paths" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(Options.forFork(.osaka));

    // 1. Hoisted computed mask ((1 << 64) - 1) and shift (16) above a loop counter.
    const code = [_]u8{
        0x60, 0x01, 0x60, 0x01, 0x60, 0x40, 0x1B, 0x03, // 0..7: (1<<64) - 1 = 0xffff_ffff_ffff_ffff
        0x60, 0x10, // 8..9: shift = 16
        0x60, 0x08, // 10..11: counter = 8
        0x5B, // 12: JUMPDEST (block 1)
        0x80, 0x83, 0x16, 0x82, 0x1C, 0x50, // DUP1, DUP4(mask), AND, DUP3(shift), SHR, POP
        0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x0C, 0x57, // PUSH1 1, SWAP1, SUB, DUP1, PUSH1 12, JUMPI
        0x00,
    };
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    const blk1 = an.destBlock(12).?;
    const consts = an.blockEntryConsts(blk1).?;
    try std.testing.expectEqual(@as(?u256, null), consts[0]);
    try std.testing.expectEqual(@as(?u256, 16), consts[1]);
    try std.testing.expectEqual(@as(?u256, std.math.maxInt(u64)), consts[2]);

    // 2. Diamond merge: slot 1 agrees (0xAA), slot 0 disagrees (1 vs 2 -> widened to null).
    const diamond_code = [_]u8{
        0x60, 0xAA, // 0..1: shared constant 0xAA
        0x5F, 0x35, // 2..3: CALLDATALOAD(0)
        0x60, 12, 0x57, // 4..6: PUSH1 12 JUMPI
        0x60, 0x01, 0x60, 15, 0x56, // 7..11: PUSH1 1; PUSH1 15; JUMP
        0x5B, 0x60, 0x02, // 12..14: JUMPDEST; PUSH1 2 (falls through to 15)
        0x5B, 0x01, 0x00, // 15..17: JUMPDEST; ADD; STOP
    };
    var an_d: Analysis = .{};
    defer an_d.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &diamond_code, &kinds, &an_d));
    const merge_blk = an_d.destBlock(15).?;
    const dconsts = an_d.blockEntryConsts(merge_blk).?;
    try std.testing.expectEqual(@as(?u256, null), dconsts[0]);
    try std.testing.expectEqual(@as(?u256, 0xAA), dconsts[1]);
}

test "ConstAbsStack ring matches a shifting 17-slot window over PUSH, POP, DUP, SWAP and joins" {
    // The model is the array the interned ring replaced: slot 0 is the top and every push or pop shifts.
    const allocator = std.testing.allocator;
    const Model = struct {
        vals: EntryConsts = @splat(null),

        fn push(self: *@This(), v: ?u256) void {
            var i: usize = const_depth - 1;
            while (i > 0) : (i -= 1) self.vals[i] = self.vals[i - 1];
            self.vals[0] = v;
        }

        fn pop(self: *@This()) ?u256 {
            const top = self.vals[0];
            for (0..const_depth - 1) |i| self.vals[i] = self.vals[i + 1];
            self.vals[const_depth - 1] = null;
            return top;
        }
    };
    try std.testing.expect(@sizeOf(ConstAbsStack) <= 44);
    var pool: ConstPool = .{};
    defer pool.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(0x5eed_c0de);
    const random = prng.random();
    var ring: ConstAbsStack = .{};
    var model: Model = .{};
    var other: ConstAbsStack = .{};
    var other_model: Model = .{};
    for (0..20_000) |step_index| {
        switch (random.uintLessThan(u8, 6)) {
            0, 1 => {
                const value: ?u256 = if (random.boolean()) switch (random.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => 1,
                    2 => random.int(u8),
                    else => (@as(u256, random.int(u16)) << 192) | random.int(u8),
                } else null;
                const id = if (value) |v| try pool.intern(allocator, v) else null;
                ring.pushId(id);
                model.push(value);
            },
            2 => {
                const popped = if (ring.popId()) |id| pool.resolve(id) else null;
                try std.testing.expectEqual(model.pop(), popped);
            },
            3 => {
                const depth = random.uintLessThan(u8, 16);
                ring.pushId(ring.getId(depth));
                model.push(model.vals[depth]);
            },
            4 => {
                const depth = 1 + random.uintLessThan(u8, 16);
                ring.swapTop(depth);
                std.mem.swap(?u256, &model.vals[0], &model.vals[depth]);
            },
            else => {
                // Join a second stack that took a different path to the same block.
                const value: u256 = random.int(u8);
                other.pushId(try pool.intern(allocator, value));
                other_model.push(value);
                var changed = false;
                for (&other_model.vals, model.vals) |*d, s| {
                    if (d.* != null and d.* != s) {
                        d.* = null;
                        changed = true;
                    }
                }
                try std.testing.expectEqual(changed, other.joinInto(&ring));
                try std.testing.expectEqual(other_model.vals, other.entryConsts(&pool));
            },
        }
        try std.testing.expectEqual(model.vals, ring.entryConsts(&pool));
        const limit = step_index % (const_depth + 2);
        var any = false;
        for (model.vals[0..@min(limit, const_depth)]) |v| any = any or v != null;
        try std.testing.expectEqual(any, ring.hasAnyIn(limit));
    }
}

test "analyzeWithParams without entry constants yields the same blocks and an empty constant table" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(Options.forFork(.osaka));
    // The hoisted mask and shift loop of the test above.
    const code = [_]u8{
        0x60, 0x01, 0x60, 0x01, 0x60, 0x40, 0x1B, 0x03,
        0x60, 0x10, 0x60, 0x08, 0x5B, 0x80, 0x83, 0x16,
        0x82, 0x1C, 0x50, 0x60, 0x01, 0x90, 0x03, 0x80,
        0x60, 0x0C, 0x57, 0x00,
    };
    var with: Analysis = .{};
    defer with.deinit(allocator);
    try std.testing.expect(try analyzeWithParams(allocator, &code, &kinds, &with, null, true));
    var without: Analysis = .{};
    defer without.deinit(allocator);
    try std.testing.expect(try analyzeWithParams(allocator, &code, &kinds, &without, null, false));

    try std.testing.expect(with.block_consts.count() > 0);
    try std.testing.expectEqual(@as(u32, 0), without.block_consts.count());
    try std.testing.expectEqual(@as(?*const EntryConsts, null), without.blockEntryConsts(with.destBlock(12).?));
    try std.testing.expectEqualSlices(Block, with.blocks.items, without.blocks.items);
    try std.testing.expectEqual(with.table_len, without.table_len);
    try std.testing.expectEqual(with.has_dynamic_jump, without.has_dynamic_jump);
    try std.testing.expectEqual(with.live_instrs, without.live_instrs);
    try std.testing.expectEqual(with.resolved_jumps.count(), without.resolved_jumps.count());
}

test "a JUMPDEST run in a loop body is one block charged once" {
    const allocator = std.testing.allocator;
    // PUSH2 n; JUMPDEST x1000; PUSH1 1; SWAP1; SUB; DUP1; PUSH1 3; JUMPI; STOP
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{ 0x61, 0x01, 0x00 });
    try code.appendNTimes(allocator, 0x5B, 1000);
    try code.appendSlice(allocator, &.{ 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57, 0x00 });
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, code.items, &kinds, &an));
    try std.testing.expect(!an.has_dynamic_jump);
    try std.testing.expectEqual(@as(usize, 3), an.blocks.items.len);
    const body = an.blocks.items[1];
    try std.testing.expectEqual(@as(u16, 3), body.start_pc);
    try std.testing.expect(body.is_dest);
    try std.testing.expectEqual(@as(u16, 1006), body.count);
    try std.testing.expectEqual(@as(u32, 1000 + 3 + 3 + 3 + 3 + 3 + 10), body.first_seg_gas);
    try std.testing.expectEqual(@as(u8, 1), body.carry);
    try std.testing.expectEqual(@as(u32, 1 + 1006 + 1), an.live_instrs);
    try std.testing.expectEqual(@as(?u256, 3), an.resolvedTarget(1010));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(4));
}

test "a jump into the middle of a JUMPDEST run splits the run at its target" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    // JUMPDEST x4; PUSH1 2; JUMP: the walk from pc 0 passes pc 2 before the jump targets it.
    const loop = [_]u8{ 0x5B, 0x5B, 0x5B, 0x5B, 0x60, 0x02, 0x56 };
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &loop, &kinds, &an));
    try std.testing.expect(!an.has_dynamic_jump);
    try std.testing.expectEqual(@as(usize, 2), an.blocks.items.len);
    try std.testing.expectEqual(@as(u16, 2), an.blocks.items[0].count);
    try std.testing.expectEqual(@as(u32, 2), an.blocks.items[0].first_seg_gas);
    try std.testing.expect(!an.blocks.items[0].is_dest);
    try std.testing.expectEqual(@as(?u32, 1), an.destBlock(2));
    try std.testing.expectEqual(@as(u16, 4), an.blocks.items[1].count);
    try std.testing.expectEqual(@as(u32, 2 + 3 + 8), an.blocks.items[1].first_seg_gas);

    // PUSH1 7; JUMP; JUMPDEST x10; STOP: the four JUMPDESTs before the target are dead.
    var skip: [14]u8 = @splat(0x5B);
    skip[0..3].* = .{ 0x60, 0x07, 0x56 };
    skip[13] = 0x00;
    var an_skip: Analysis = .{};
    defer an_skip.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &skip, &kinds, &an_skip));
    try std.testing.expectEqual(@as(usize, 2), an_skip.blocks.items.len);
    try std.testing.expectEqual(@as(?u32, 1), an_skip.destBlock(7));
    try std.testing.expectEqual(@as(?u32, null), an_skip.destBlock(3));
    try std.testing.expectEqual(@as(u16, 7), an_skip.blocks.items[1].count);
    try std.testing.expectEqual(@as(u32, 6), an_skip.blocks.items[1].first_seg_gas);
    try std.testing.expectEqual(@as(u32, 2 + 7), an_skip.live_instrs);
}

test "a jump into a JUMPDEST run with a conflicting stack makes the later jump dynamic" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    // PUSH1 5; JUMPDEST(2); JUMPDEST(3); JUMP; JUMPDEST(5); PUSH1 11; PUSH1 3; JUMP; JUMPDEST(11); STOP
    // Falling through the run, the JUMP at pc 4 goes to 5; entered at pc 3 it goes to 11.
    const code = [_]u8{ 0x60, 0x05, 0x5B, 0x5B, 0x56, 0x5B, 0x60, 0x0B, 0x60, 0x03, 0x56, 0x5B, 0x00 };
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expect(an.has_dynamic_jump);
    try std.testing.expectEqual(@as(?u256, null), an.resolvedTarget(4));
    for ([_]u256{ 2, 3, 5, 11 }) |pc| try std.testing.expect(an.destBlock(pc) != null);
}

test "more single-jump blocks than the fixed worklist allowance still resolve" {
    const allocator = std.testing.allocator;
    const kinds = kindTable(.{});
    const blocks = 4500;
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    for (0..blocks) |index| {
        const next: u16 = @intCast((index + 1) * 5);
        try code.appendSlice(allocator, &.{ 0x5B, 0x61, @intCast(next >> 8), @truncate(next), 0x56 });
    }
    try code.appendSlice(allocator, &.{ 0x5B, 0x00 });
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, code.items, &kinds, &an));
    try std.testing.expect(!an.has_dynamic_jump);
    try std.testing.expectEqual(@as(u32, blocks), an.resolved_jumps.count());
    try std.testing.expectEqual(@as(usize, blocks + 1), an.blocks.items.len);
}

test "JUMPDEST run and bit range helpers match a byte-at-a-time scan" {
    var code: [200]u8 = @splat(0x5B);
    for ([_]usize{ 0, 1, 31, 32, 33, 63, 64, 65, 100, 199 }) |stop| {
        code[stop] = 0x00;
        for ([_]usize{ 0, 1, 7, 8, 30, 33, 70 }) |from| {
            var want = from;
            while (want < code.len and code[want] == 0x5B) want += 1;
            try std.testing.expectEqual(want, jumpdestRunEnd(&code, from));
        }
        code[stop] = 0x5B;
    }
    try std.testing.expectEqual(@as(usize, 200), jumpdestRunEnd(&code, 3));
    try std.testing.expectEqual(@as(usize, 200), jumpdestRunEnd(&code, 200));
    for ([_]usize{ 0, 3, 8, 9, 16 }) |from| {
        for ([_]usize{ 0, 5, 8, 17, 64, 67 }) |to| {
            var bits: jump_scan.Bits = @splat(0);
            setBitRange(&bits, from, to);
            for (0..80) |idx| try std.testing.expectEqual(idx >= from and idx < to, isBitSet(&bits, idx));
            try std.testing.expectEqual(if (from < to) from else to, firstSetBit(&bits, 0, to));
            try std.testing.expectEqual(@as(usize, 80), firstSetBit(&bits, @max(from, to), 80));
        }
    }
}

test "EnvMask tracks returndatasize and storage independently of env_fields any()" {
    var mask: EnvMask = .{};
    try std.testing.expect(!mask.any());
    mask.record(0x3D);
    try std.testing.expect(mask.returndatasize);
    try std.testing.expect(!mask.storage);
    try std.testing.expect(!mask.any());
    mask.record(0x54);
    try std.testing.expect(mask.storage);
    try std.testing.expect(!mask.any());
    mask.record(0x33);
    try std.testing.expect(mask.caller);
    try std.testing.expect(mask.any());

    const allocator = std.testing.allocator;
    var opts = Options.forFork(.cancun);
    opts.stateful = true;
    const kinds = kindTable(opts);
    // Pure storage + returndatasize contract: SLOAD(0), POP, RETURNDATASIZE, POP, STOP
    const code = [_]u8{ 0x5F, 0x54, 0x50, 0x3D, 0x50, 0x00 };
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expect(an.env_mask.storage);
    try std.testing.expect(an.env_mask.returndatasize);
    try std.testing.expect(!an.env_mask.any());

    // Pure arithmetic contract: PUSH1 1, PUSH1 2, ADD, POP, STOP
    const arith_code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x50, 0x00 };
    var an_arith: Analysis = .{};
    defer an_arith.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &arith_code, &kinds, &an_arith));
    try std.testing.expect(!an_arith.env_mask.storage);
    try std.testing.expect(!an_arith.env_mask.returndatasize);
    try std.testing.expect(!an_arith.env_mask.any());
}
