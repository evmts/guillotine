//! Comptime opcode-to-handler dispatch table for standard and synthetic EVM opcodes.
//!
//! Binds every `Opcode` and `OpcodeSynthetic` variant to its `handler_abi.handler_cc` handler.
const std = @import("std");
const opcode_data = @import("../opcodes/opcode_data.zig");
const fork_gas = @import("fork_gas.zig");
const Opcode = opcode_data.Opcode;
const handler_abi = @import("../preprocessor/handler_abi.zig");
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const stack_frame_arithmetic = @import("../instructions/handlers_arithmetic.zig");
const stack_frame_comparison = @import("../instructions/handlers_comparison.zig");
const stack_frame_bitwise = @import("../instructions/handlers_bitwise.zig");
const stack_frame_stack = @import("../instructions/handlers_stack.zig");
const stack_frame_memory = @import("../instructions/handlers_memory.zig");
const stack_frame_storage = @import("../instructions/handlers_storage.zig");
const stack_frame_jump = @import("../instructions/handlers_jump.zig");
const stack_frame_system = @import("../instructions/handlers_system.zig");
const stack_frame_context = @import("../instructions/handlers_context.zig");
const stack_frame_keccak = @import("../instructions/handlers_keccak.zig");
const stack_frame_log = @import("../instructions/handlers_log.zig");
const stack_frame_frame = @import("../instructions/handlers_frame.zig");
// Synthetic handler modules
const stack_frame_arithmetic_synthetic = @import("../instructions/handlers_arithmetic_synthetic.zig");
const stack_frame_bitwise_synthetic = @import("../instructions/handlers_bitwise_synthetic.zig");
const stack_frame_memory_synthetic = @import("../instructions/handlers_memory_synthetic.zig");
const stack_frame_jump_synthetic = @import("../instructions/handlers_jump_synthetic.zig");
const stack_frame_advanced_synthetic = @import("../instructions/handlers_advanced_synthetic.zig");
const stack_frame_repeat_synthetic = @import("../instructions/handlers_repeat_synthetic.zig");

/// Type for handler overrides that depends on FrameType
pub fn HandlerOverride(FrameType: type) type {
    return struct {
        opcode: u8,
        handler: FrameType.OpcodeHandler,
    };
}

/// The handler of the designated `INVALID` (0xFE) instruction.
/// Written against the register ABI: it does no host work. An invalid opcode
/// consumes all remaining gas, so the frame's gas is written back as zero.
/// Every call with the same `FrameType` returns the same pointer.
pub fn invalidHandler(comptime FrameType: type) FrameType.OpcodeHandler {
    return &InvalidHandler(FrameType, .invalid_opcode).handler;
}

/// The handler of every byte that is not a defined instruction on the configured fork.
/// Halts identically to `invalidHandler` (consuming all remaining gas) while distinguishing
/// `EVMC_UNDEFINED_INSTRUCTION` from `0xFE` (`EVMC_INVALID_INSTRUCTION`).
pub fn undefinedHandler(comptime FrameType: type) FrameType.OpcodeHandler {
    return &InvalidHandler(FrameType, .undefined_opcode).handler;
}

fn InvalidHandler(comptime FrameType: type, comptime exit_code: handler_abi.ExitCode) type {
    return struct {
        fn handler(
            frame: *FrameType,
            cursor: [*]const FrameType.Dispatch.Item,
            sp: [*]FrameType.WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const N = handler_abi.Native(FrameType);
            // Tracing: the sidecar takes this instruction too, so both interpreters
            // are seen to halt on it. Compiled out when the frame is not traced.
            N.before(frame, .INVALID, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            N.flush(frame, N.StackView.init(sp, t0, t1, t2, t3), 0);
            return exit_code;
        }
    };
}

/// Returns opcode handlers array with optional custom overrides
pub fn getOpcodeHandlers(
    comptime FrameType: type,
    comptime overrides: []const HandlerOverride(FrameType),
) [256]FrameType.OpcodeHandler {
    // Import handler modules with FrameType
    const ArithmeticHandlers = stack_frame_arithmetic.Handlers(FrameType);
    const ComparisonHandlers = stack_frame_comparison.Handlers(FrameType);
    const BitwiseHandlers = stack_frame_bitwise.Handlers(FrameType);
    const StackHandlers = stack_frame_stack.Handlers(FrameType);
    const MemoryHandlers = stack_frame_memory.Handlers(FrameType);
    const StorageHandlers = stack_frame_storage.Handlers(FrameType);
    const JumpHandlers = stack_frame_jump.Handlers(FrameType);
    const SystemHandlers = stack_frame_system.Handlers(FrameType);
    const ContextHandlers = stack_frame_context.Handlers(FrameType);
    const KeccakHandlers = stack_frame_keccak.Handlers(FrameType);
    const LogHandlers = stack_frame_log.Handlers(FrameType);
    const FrameTxHandlers = stack_frame_frame.Handlers(FrameType);

    const invalid = invalidHandler(FrameType);
    const undef = undefinedHandler(FrameType);

    var h: [256]FrameType.OpcodeHandler = undefined;
    @setEvalBranchQuota(10000);
    for (&h) |*handler| handler.* = undef;

    h[@backingInt(Opcode.STOP)] = &SystemHandlers.stop;
    h[@backingInt(Opcode.ADD)] = &ArithmeticHandlers.add;
    h[@backingInt(Opcode.MUL)] = &ArithmeticHandlers.mul;
    h[@backingInt(Opcode.SUB)] = &ArithmeticHandlers.sub;
    h[@backingInt(Opcode.DIV)] = &ArithmeticHandlers.div;
    h[@backingInt(Opcode.SDIV)] = &ArithmeticHandlers.sdiv;
    h[@backingInt(Opcode.MOD)] = &ArithmeticHandlers.mod;
    h[@backingInt(Opcode.SMOD)] = &ArithmeticHandlers.smod;
    h[@backingInt(Opcode.ADDMOD)] = &ArithmeticHandlers.addmod;
    h[@backingInt(Opcode.MULMOD)] = &ArithmeticHandlers.mulmod;
    h[@backingInt(Opcode.EXP)] = &ArithmeticHandlers.exp;
    h[@backingInt(Opcode.SIGNEXTEND)] = &ArithmeticHandlers.signextend;
    h[@backingInt(Opcode.LT)] = &ComparisonHandlers.lt;
    h[@backingInt(Opcode.GT)] = &ComparisonHandlers.gt;
    h[@backingInt(Opcode.SLT)] = &ComparisonHandlers.slt;
    h[@backingInt(Opcode.SGT)] = &ComparisonHandlers.sgt;
    h[@backingInt(Opcode.EQ)] = &ComparisonHandlers.eq;
    h[@backingInt(Opcode.ISZERO)] = &ComparisonHandlers.iszero;
    h[@backingInt(Opcode.AND)] = &BitwiseHandlers.@"and";
    h[@backingInt(Opcode.OR)] = &BitwiseHandlers.@"or";
    h[@backingInt(Opcode.XOR)] = &BitwiseHandlers.xor;
    h[@backingInt(Opcode.NOT)] = &BitwiseHandlers.not;
    h[@backingInt(Opcode.BYTE)] = &BitwiseHandlers.byte;
    h[@backingInt(Opcode.SHL)] = &BitwiseHandlers.shl;
    h[@backingInt(Opcode.SHR)] = &BitwiseHandlers.shr;
    h[@backingInt(Opcode.SAR)] = &BitwiseHandlers.sar;
    h[@backingInt(Opcode.CLZ)] = &BitwiseHandlers.clz;
    h[@backingInt(Opcode.KECCAK256)] = &KeccakHandlers.keccak;
    h[@backingInt(Opcode.ADDRESS)] = &ContextHandlers.address;
    h[@backingInt(Opcode.BALANCE)] = handler_abi.wrap(FrameType, ContextHandlers.balance);
    h[@backingInt(Opcode.ORIGIN)] = &ContextHandlers.origin;
    h[@backingInt(Opcode.CALLER)] = &ContextHandlers.caller;
    h[@backingInt(Opcode.CALLVALUE)] = &ContextHandlers.callvalue;
    h[@backingInt(Opcode.CALLDATALOAD)] = &ContextHandlers.calldataload;
    h[@backingInt(Opcode.CALLDATASIZE)] = &ContextHandlers.calldatasize;
    h[@backingInt(Opcode.CALLDATACOPY)] = &ContextHandlers.calldatacopy;
    h[@backingInt(Opcode.CODESIZE)] = &ContextHandlers.codesize;
    h[@backingInt(Opcode.CODECOPY)] = handler_abi.wrap(FrameType, ContextHandlers.codecopy);
    h[@backingInt(Opcode.GASPRICE)] = &ContextHandlers.gasprice;
    h[@backingInt(Opcode.EXTCODESIZE)] = handler_abi.wrap(FrameType, ContextHandlers.extcodesize);
    h[@backingInt(Opcode.EXTCODECOPY)] = handler_abi.wrap(FrameType, ContextHandlers.extcodecopy);
    h[@backingInt(Opcode.RETURNDATASIZE)] = &ContextHandlers.returndatasize;
    h[@backingInt(Opcode.RETURNDATACOPY)] = &ContextHandlers.returndatacopy;
    h[@backingInt(Opcode.EXTCODEHASH)] = handler_abi.wrap(FrameType, ContextHandlers.extcodehash);
    h[@backingInt(Opcode.BLOCKHASH)] = handler_abi.wrap(FrameType, ContextHandlers.blockhash);
    h[@backingInt(Opcode.COINBASE)] = &ContextHandlers.coinbase;
    h[@backingInt(Opcode.TIMESTAMP)] = &ContextHandlers.timestamp;
    h[@backingInt(Opcode.NUMBER)] = &ContextHandlers.number;
    h[@backingInt(Opcode.DIFFICULTY)] = &ContextHandlers.difficulty;
    h[@backingInt(Opcode.GASLIMIT)] = &ContextHandlers.gaslimit;
    h[@backingInt(Opcode.CHAINID)] = &ContextHandlers.chainid;
    h[@backingInt(Opcode.SELFBALANCE)] = handler_abi.wrap(FrameType, ContextHandlers.selfbalance);
    h[@backingInt(Opcode.BASEFEE)] = &ContextHandlers.basefee;
    h[@backingInt(Opcode.BLOBHASH)] = &ContextHandlers.blobhash;
    h[@backingInt(Opcode.BLOBBASEFEE)] = &ContextHandlers.blobbasefee;
    h[@backingInt(Opcode.SLOTNUM)] = &ContextHandlers.slotnum;
    h[@backingInt(Opcode.POP)] = &StackHandlers.pop;
    h[@backingInt(Opcode.MLOAD)] = &MemoryHandlers.mload;
    h[@backingInt(Opcode.MSTORE)] = &MemoryHandlers.mstore;
    h[@backingInt(Opcode.MSTORE8)] = &MemoryHandlers.mstore8;
    h[@backingInt(Opcode.SLOAD)] = &StorageHandlers.sload;
    h[@backingInt(Opcode.SSTORE)] = &StorageHandlers.sstore;
    h[@backingInt(Opcode.JUMP)] = &JumpHandlers.jump;
    h[@backingInt(Opcode.JUMPI)] = &JumpHandlers.jumpi;
    h[@backingInt(Opcode.PC)] = &ContextHandlers.pc;
    h[@backingInt(Opcode.MSIZE)] = &MemoryHandlers.msize;
    h[@backingInt(Opcode.MCOPY)] = &MemoryHandlers.mcopy;
    h[@backingInt(Opcode.GAS)] = &ContextHandlers.gas;
    h[@backingInt(Opcode.JUMPDEST)] = &JumpHandlers.jumpdest;
    h[@backingInt(Opcode.TLOAD)] = &StorageHandlers.tload;
    h[@backingInt(Opcode.TSTORE)] = &StorageHandlers.tstore;
    // PUSH
    h[@backingInt(Opcode.PUSH0)] = &StackHandlers.push0;
    inline for (1..33) |i| {
        const push_n = @as(u8, @intCast(i));
        const opcode = @as(Opcode, @fromBackingInt(@intCast(@backingInt(Opcode.PUSH0) + push_n)));
        h[@backingInt(opcode)] = StackHandlers.generatePushHandler(push_n);
    }
    // DUP
    inline for (1..17) |i| {
        const dup_n = @as(u8, @intCast(i));
        const opcode = @as(Opcode, @fromBackingInt(@intCast(@backingInt(Opcode.DUP1) + dup_n - 1)));
        h[@backingInt(opcode)] = StackHandlers.generateDupHandler(dup_n);
    }
    // SWAP
    inline for (1..17) |i| {
        const swap_n = @as(u8, @intCast(i));
        const opcode = @as(Opcode, @fromBackingInt(@intCast(@backingInt(Opcode.SWAP1) + swap_n - 1)));
        h[@backingInt(opcode)] = StackHandlers.generateSwapHandler(swap_n);
    }
    h[@backingInt(Opcode.LOG0)] = LogHandlers.log0;
    h[@backingInt(Opcode.LOG1)] = LogHandlers.log1;
    h[@backingInt(Opcode.LOG2)] = LogHandlers.log2;
    h[@backingInt(Opcode.LOG3)] = LogHandlers.log3;
    h[@backingInt(Opcode.LOG4)] = LogHandlers.log4;
    // EIP-8141 Frame Transaction opcodes (active on BOGOTA; cleared to invalid on earlier forks below)
    h[@backingInt(Opcode.APPROVE)] = handler_abi.wrap(FrameType, FrameTxHandlers.approve);
    h[@backingInt(Opcode.TXPARAMLOAD)] = handler_abi.wrap(FrameType, FrameTxHandlers.txparamload);
    h[@backingInt(Opcode.TXPARAMSIZE)] = handler_abi.wrap(FrameType, FrameTxHandlers.txparamsize);
    h[@backingInt(Opcode.TXPARAMCOPY)] = handler_abi.wrap(FrameType, FrameTxHandlers.txparamcopy);
    h[@backingInt(Opcode.FRAMEDATALOAD)] = handler_abi.wrap(FrameType, FrameTxHandlers.framedataload);
    h[@backingInt(Opcode.FRAMEDATACOPY)] = handler_abi.wrap(FrameType, FrameTxHandlers.framedatacopy);
    h[@backingInt(Opcode.FRAMEPARAM)] = handler_abi.wrap(FrameType, FrameTxHandlers.frameparam);
    h[@backingInt(Opcode.CREATE)] = handler_abi.wrap(FrameType, SystemHandlers.create);
    h[@backingInt(Opcode.CALL)] = &SystemHandlers.call;
    h[@backingInt(Opcode.CREATE2)] = handler_abi.wrap(FrameType, SystemHandlers.create2);
    h[@backingInt(Opcode.CALLCODE)] = handler_abi.wrap(FrameType, SystemHandlers.callcode);
    h[@backingInt(Opcode.RETURN)] = &SystemHandlers.@"return";
    h[@backingInt(Opcode.DELEGATECALL)] = &SystemHandlers.delegatecall;
    h[@backingInt(Opcode.STATICCALL)] = &SystemHandlers.staticcall;
    h[@backingInt(Opcode.REVERT)] = &SystemHandlers.revert;
    h[@backingInt(Opcode.INVALID)] = invalid;
    h[@backingInt(Opcode.SELFDESTRUCT)] = handler_abi.wrap(FrameType, SystemHandlers.selfdestruct);
    // 0xF6 and 0xF7 (AUTH/AUTHCALL) belonged to EIP-3074, which was withdrawn and never
    // activated: EIP-7702 replaced it in Prague. Both are undefined on every mainnet fork.
    h[@backingInt(Opcode.AUTH)] = undef;
    h[@backingInt(Opcode.AUTHCALL)] = undef;
    // Note: Synthetic opcodes (0xa5-0xef) are NOT mapped here because they should only be used
    // internally by the dispatch system during optimization. Raw bytecode containing these values
    // should be treated as undefined opcodes and use the default undefined handler.

    // Opcodes a later fork introduces are undefined on this one.
    for (&h, 0..) |*handler, opcode| {
        if (!fork_gas.isOpcodeDefined(FrameType.config.hardfork, @intCast(opcode))) {
            handler.* = if (opcode == @backingInt(Opcode.INVALID)) invalid else undef;
        }
    }

    // Apply custom overrides
    inline for (overrides) |override| {
        h[override.opcode] = override.handler;
    }

    return h;
}

pub fn syntheticEnabled(comptime FrameType: type, comptime tag: OpcodeSynthetic) bool {
    return tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET or
        (!FrameType.config.disable_fusion and FrameType.config.fusion_profile.has(tag));
}

/// Get a synthetic opcode handler by its enum tag (exhaustive at compile time).
/// This is separate from the main handlers array to ensure synthetic opcodes are only used internally.
pub fn getSyntheticHandler(FrameType: type, synthetic_opcode: OpcodeSynthetic) FrameType.OpcodeHandler {
    return switch (synthetic_opcode) {
        inline else => |tag| if (comptime syntheticEnabled(FrameType, tag))
            selectedHandler(FrameType, tag)
        else
            invalidHandler(FrameType),
    };
}

fn selectedHandler(FrameType: type, comptime synthetic_opcode: OpcodeSynthetic) FrameType.OpcodeHandler {
    // Import synthetic handler modules
    const ArithmeticSyntheticHandlers = stack_frame_arithmetic_synthetic.Handlers(FrameType);
    const BitwiseSyntheticHandlers = stack_frame_bitwise_synthetic.Handlers(FrameType);
    const MemorySyntheticHandlers = stack_frame_memory_synthetic.Handlers(FrameType);
    const JumpSyntheticHandlers = stack_frame_jump_synthetic.Handlers(FrameType);
    const AdvancedSyntheticHandlers = stack_frame_advanced_synthetic.Handlers(FrameType);
    const RepeatSyntheticHandlers = stack_frame_repeat_synthetic.Handlers(FrameType);

    return switch (synthetic_opcode) {
        .PUSH_ADD_INLINE => &ArithmeticSyntheticHandlers.push_add_inline,
        .PUSH_MUL_INLINE => &ArithmeticSyntheticHandlers.push_mul_inline,
        .PUSH_DIV_INLINE => &ArithmeticSyntheticHandlers.push_div_inline,
        .PUSH_SUB_INLINE => &ArithmeticSyntheticHandlers.push_sub_inline,
        inline .PUSH_ADD_LIMBS2,
        .PUSH_ADD_LIMBS3,
        .PUSH_ADD_LIMBS4,
        .PUSH_MUL_LIMBS2,
        .PUSH_MUL_LIMBS3,
        .PUSH_MUL_LIMBS4,
        .PUSH_DIV_LIMBS2,
        .PUSH_DIV_LIMBS3,
        .PUSH_DIV_LIMBS4,
        .PUSH_SUB_LIMBS2,
        .PUSH_SUB_LIMBS3,
        .PUSH_SUB_LIMBS4,
        => |wide| ArithmeticSyntheticHandlers.wide(wide),
        .JUMP_TO_STATIC_LOCATION => &JumpSyntheticHandlers.jump_to_static_location,
        .JUMPI_TO_STATIC_LOCATION => &JumpSyntheticHandlers.jumpi_to_static_location,
        .PUSH_MLOAD_INLINE => &MemorySyntheticHandlers.push_mload_inline,
        .PUSH_MSTORE_INLINE => &MemorySyntheticHandlers.push_mstore_inline,
        .PUSH_MSTORE8_INLINE => &MemorySyntheticHandlers.push_mstore8_inline,
        .PUSH_MEMORY_OUT_OF_BOUNDS => &MemorySyntheticHandlers.push_memory_out_of_bounds,
        .PUSH_AND_INLINE => &BitwiseSyntheticHandlers.push_and_inline,
        .PUSH_OR_INLINE => &BitwiseSyntheticHandlers.push_or_inline,
        .PUSH_XOR_INLINE => &BitwiseSyntheticHandlers.push_xor_inline,
        inline .PUSH_AND_LIMBS2,
        .PUSH_AND_LIMBS3,
        .PUSH_AND_LIMBS4,
        .PUSH_OR_LIMBS2,
        .PUSH_OR_LIMBS3,
        .PUSH_OR_LIMBS4,
        .PUSH_XOR_LIMBS2,
        .PUSH_XOR_LIMBS3,
        .PUSH_XOR_LIMBS4,
        => |wide| BitwiseSyntheticHandlers.wide(wide),
        .AND_MASK160 => &BitwiseSyntheticHandlers.and_mask160,
        .PUSH_SHL_INLINE => &BitwiseSyntheticHandlers.push_shl_inline,
        .PUSH_SHR_INLINE => &BitwiseSyntheticHandlers.push_shr_inline,
        .PUSH_SAR_INLINE => &BitwiseSyntheticHandlers.push_sar_inline,
        .ISZERO_JUMPI => &AdvancedSyntheticHandlers.iszero_jumpi,
        inline .EQ_JUMPI,
        .LT_JUMPI,
        .GT_JUMPI,
        .NOT_EQ_JUMPI,
        .LT_ISZERO_JUMPI,
        .GT_ISZERO_JUMPI,
        => |compare| AdvancedSyntheticHandlers.compareJumpi(compare),
        .DUP1_PUSH_EQ_JUMPI => &AdvancedSyntheticHandlers.dup1_push_eq_jumpi,
        .PUSH_DUP2_INLINE => &AdvancedSyntheticHandlers.push_dup2_inline,
        .PUSH_DUP1_INLINE => &AdvancedSyntheticHandlers.push_dup1_inline,
        .CONST_FOLD5_WIDE => &AdvancedSyntheticHandlers.const_fold5_wide,
        .CONST_FOLD5_AND_MASK160 => &AdvancedSyntheticHandlers.const_fold5_and_mask160,
        .DUP_AND => &AdvancedSyntheticHandlers.dup_and,
        .SWAP2_SWAP1 => &AdvancedSyntheticHandlers.swap2_swap1,
        .DUP_ADD_REPEAT => &RepeatSyntheticHandlers.dup_add_repeat,
        .DUP_MUL_REPEAT => &RepeatSyntheticHandlers.dup_mul_repeat,
        .DUP_SUB_REPEAT => &RepeatSyntheticHandlers.dup_sub_repeat,
        .DUP_AND_REPEAT => &RepeatSyntheticHandlers.dup_and_repeat,
        .DUP_OR_REPEAT => &RepeatSyntheticHandlers.dup_or_repeat,
        .DUP_XOR_REPEAT => &RepeatSyntheticHandlers.dup_xor_repeat,
        .DUP_SWAP1_SUB_REPEAT => &RepeatSyntheticHandlers.dup_swap1_sub_repeat,
        .COUNTDOWN_JUMPI => &AdvancedSyntheticHandlers.countdown_jumpi,
        .DUP1_ISZERO_JUMPI => &AdvancedSyntheticHandlers.dup1_iszero_jumpi,
        .DUPN_ISZERO_JUMPI => &AdvancedSyntheticHandlers.dupn_iszero_jumpi,
        .PUSH_SWAP1_SUB_INLINE => &ArithmeticSyntheticHandlers.push_swap1_sub_inline,
        .PUSH_SWAP1_DIV_INLINE => &ArithmeticSyntheticHandlers.push_swap1_div_inline,
        .PUSH_SWAP1_MOD_INLINE => &ArithmeticSyntheticHandlers.push_swap1_mod_inline,
        .SWAP1_POP => &AdvancedSyntheticHandlers.swap1_pop,
        .SWAP2_POP => &AdvancedSyntheticHandlers.swap2_pop,
        .POP2 => &AdvancedSyntheticHandlers.pop2,
        .POP3 => &AdvancedSyntheticHandlers.pop3,
        .PUSH_PUSH_INLINE => &AdvancedSyntheticHandlers.push_push_inline,
        .CONST_FOLD3_INLINE => &AdvancedSyntheticHandlers.const_fold3_inline,
        .CONST_FOLD3_WIDE => &AdvancedSyntheticHandlers.const_fold3_wide,
        .DUP_ADD => &AdvancedSyntheticHandlers.dup_add,
        .ISZERO_ISZERO => &AdvancedSyntheticHandlers.iszero_iszero,
        .DUP2_MSTORE => &MemorySyntheticHandlers.dup2_mstore,
        .ADD_MSTORE => &MemorySyntheticHandlers.add_mstore,
        .PUSH_ADD_DUP1_INLINE => &AdvancedSyntheticHandlers.push_add_dup1_inline,
        inline .PUSH_ADD_DUP1_LIMBS2,
        .PUSH_ADD_DUP1_LIMBS3,
        .PUSH_ADD_DUP1_LIMBS4,
        => |wide| AdvancedSyntheticHandlers.pushAddDup1Wide(wide),
        .BLOCK_BEGIN => &JumpSyntheticHandlers.block_begin,
        .INVALID_JUMP_TARGET => &JumpSyntheticHandlers.invalid_jump_target,
    };
}

/// Synthetic handler for a raw byte. A byte that names no synthetic opcode maps to the
/// invalid handler, so an unvalidated value can never reach an illegal enum conversion.
pub fn getSyntheticHandlerForByte(comptime FrameType: type, synthetic_byte: u8) FrameType.OpcodeHandler {
    inline for (comptime std.meta.tags(OpcodeSynthetic)) |synthetic_opcode| {
        if (synthetic_byte == @backingInt(synthetic_opcode)) {
            return getSyntheticHandler(FrameType, synthetic_opcode);
        }
    }
    return invalidHandler(FrameType);
}

test "frame_handlers exports handler lookup function" {
    try std.testing.expect(@typeInfo(@TypeOf(getOpcodeHandlers)) == .@"fn");
}

test "raw synthetic bytes respect the compiled profile and preserve schedule infrastructure" {
    const profiles = @import("../opcodes/fusion_profile.zig");
    const Vm = @import("../evm.zig").Evm(.{ .fusion_profile = .{
        .mask = profiles.FusionMask.initOne(.PUSH_DIV_LIMBS2),
    } });
    const Frame = Vm.Frame;
    inline for (comptime std.meta.tags(OpcodeSynthetic)) |tag| {
        const handler = getSyntheticHandlerForByte(Frame, @backingInt(tag));
        const enabled = tag == .PUSH_DIV_LIMBS2 or tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET;
        try std.testing.expectEqual(enabled, handler != invalidHandler(Frame));
    }
}
