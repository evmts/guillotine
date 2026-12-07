//! Arithmetic opcode handlers (ADD, MUL, SUB, DIV, SDIV, MOD, SMOD, ADDMOD, MULMOD, EXP, SIGNEXTEND).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const GasConstants = @import("voltaire").GasConstants;
const log = @import("../log.zig");
const eips = @import("../eips_and_hardforks/eips.zig");
const verified_ops = @import("../core/verified_ops.zig");
const wide_arith = @import("../core/wide_arith.zig");

/// Arithmetic opcode handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;

        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// ADD opcode (0x01) - Addition with overflow wrapping.
        pub fn add(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ADD, cursor, s, gas);

            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top +% second;
                }
            }.op);

            return N.next(self, .ADD, cursor, s, gas);
        }

        inline fn fitsI64Limbs(l: [4]u64) bool {
            const sign: u64 = @bitCast(@as(i64, @bitCast(l[0])) >> 63);
            return ((l[1] ^ sign) | (l[2] ^ sign) | (l[3] ^ sign)) == 0;
        }

        /// MUL opcode (0x02) - Multiplication with overflow wrapping.
        /// Fast inline 64x64->128 path (zero spills); wider operands tail-call `mul_wide`.
        pub fn mul(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .MUL, cursor, s, gas);
            if (comptime WordType == u256) {
                const second = s.sp[1];
                const bl = handler_abi.toLimbs(u256, second);
                if ((t1 | t2 | t3 | bl[1] | bl[2] | bl[3]) == 0) {
                    @branchHint(.likely);
                    s.sp += 1;
                    s.tos = @as(u128, t0) * @as(u128, bl[0]);
                    return N.next(self, .MUL, cursor, s, gas);
                }
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&mul_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top *% second;
                }
            }.op);
            return N.next(self, .MUL, cursor, s, gas);
        }

        fn mul_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const top = s.pop_unsafe();
            const second = s.peek_unsafe();
            const al = [4]u64{ t0, t1, t2, t3 };
            const bl = handler_abi.toLimbs(u256, second);
            const result: u256 = if (fitsI64Limbs(al) and fitsI64Limbs(bl))
                @bitCast(@as(i256, @as(i128, @as(i64, @bitCast(t0))) * @as(i128, @as(i64, @bitCast(bl[0])))))
            else if ((t1 | t2 | t3) == 0)
                @as(u256, t0) *% second
            else if ((bl[1] | bl[2] | bl[3]) == 0)
                top *% @as(u256, bl[0])
            else
                top *% second;
            s.set_top_unsafe(result);
            return N.next(self, .MUL, cursor, s, gas);
        }

        /// SUB opcode (0x03) - Subtraction with underflow wrapping.
        pub fn sub(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .SUB, cursor, s, gas);

            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top -% second; // SUB: µs[0] - µs[1] = top - second
                }
            }.op);

            return N.next(self, .SUB, cursor, s, gas);
        }

        const Handler = handler_abi.ExitCode;

        /// True when any of `words` has bits above bit 63. Operands that all fit one limb
        /// take the inline path of a division handler: one hardware divide, no call and
        /// no stack frame. Everything else tail-calls the handler's `*_wide` twin.
        inline fn anyWide(words: anytype) bool {
            var merged: WordType = 0;
            inline for (words) |word| merged |= word;
            return !wide_arith.fitsU64(merged);
        }

        /// DIV opcode (0x04) - Integer division. Division by zero returns 0.
        pub fn div(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DIV, cursor, s, gas);
            const top = s.tos;
            const second = s.sp[1];
            if (anyWide(.{ top, second })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&div_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 1;
            s.tos = wide_arith.div64(@truncate(top), @truncate(second));
            return N.next(self, .DIV, cursor, s, gas);
        }

        /// DIV for operands wider than 64 bits. Entered by tail call from `div`, after
        /// `div` has run the pre-instruction hooks, with the operands still on the stack.
        fn div_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return @intCast(wide_arith.div(top, second));
                }
            }.op);
            return N.next(self, .DIV, cursor, s, gas);
        }

        /// SDIV opcode (0x05) - Signed integer division.
        ///
        /// Operands below 2^64 are non-negative, so their signed quotient is the unsigned
        /// one. `sdiv_wide` handles every other input.
        pub fn sdiv(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .SDIV, cursor, s, gas);
            const top = s.tos;
            const second = s.sp[1];
            if (anyWide(.{ top, second })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&sdiv_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 1;
            s.tos = wide_arith.div64(@truncate(top), @truncate(second));
            return N.next(self, .SDIV, cursor, s, gas);
        }

        /// SDIV for operands wider than 64 bits, which includes every negative operand.
        ///
        /// Branchless: unsigned division of the operands' magnitudes, then the sign is
        /// re-applied by `verified_ops.sdivFromUnsignedQuotient`. That function is the
        /// one the SMT and Lean proofs cover (`sdiv_branchless_equiv`); with
        /// `wide_arith.div(x, 0) == 0` it yields 0 for a zero divisor and `MIN_SIGNED` for
        /// `MIN_SIGNED / -1` without a special case.
        fn sdiv_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const top = s.pop_unsafe();
            const second = s.peek_unsafe();
            if (comptime WordType == u256) {
                if (second == 0) {
                    s.set_top_unsafe(0);
                    return N.next(self, .SDIV, cursor, s, gas);
                }
                const al = [4]u64{ t0, t1, t2, t3 };
                const bl = handler_abi.toLimbs(u256, second);
                if (fitsI64Limbs(al) and fitsI64Limbs(bl)) {
                    const a64: i64 = @bitCast(t0);
                    const b64: i64 = @bitCast(bl[0]);
                    if (!(a64 == std.math.minInt(i64) and b64 == -1)) {
                        s.set_top_unsafe(@bitCast(@as(i256, @divTrunc(a64, b64))));
                        return N.next(self, .SDIV, cursor, s, gas);
                    }
                }
            }

            const quotient = wide_arith.div(verified_ops.absTwoComp(top), verified_ops.absTwoComp(second));

            s.set_top_unsafe(verified_ops.sdivFromUnsignedQuotient(top, second, quotient));
            return N.next(self, .SDIV, cursor, s, gas);
        }

        /// MOD opcode (0x06) - Modulo operation. Modulo by zero returns 0.
        pub fn mod(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .MOD, cursor, s, gas);
            const top = s.tos;
            const second = s.sp[1];
            if (anyWide(.{ top, second })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&mod_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 1;
            s.tos = wide_arith.rem64(@truncate(top), @truncate(second));
            return N.next(self, .MOD, cursor, s, gas);
        }

        /// MOD for operands wider than 64 bits. Entered by tail call from `mod`.
        fn mod_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return @intCast(wide_arith.rem(top, second));
                }
            }.op);
            return N.next(self, .MOD, cursor, s, gas);
        }

        /// SMOD opcode (0x07) - Signed modulo operation.
        ///
        /// Operands below 2^64 are non-negative, so their signed remainder is the unsigned
        /// one. `smod_wide` handles every other input.
        pub fn smod(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .SMOD, cursor, s, gas);
            const top = s.tos;
            const second = s.sp[1];
            if (anyWide(.{ top, second })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&smod_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 1;
            s.tos = wide_arith.rem64(@truncate(top), @truncate(second));
            return N.next(self, .SMOD, cursor, s, gas);
        }

        /// SMOD for operands wider than 64 bits, which includes every negative operand.
        ///
        /// Branchless: unsigned remainder of the operands' magnitudes, then the dividend's
        /// sign is re-applied by `verified_ops.smodFromUnsignedRem`, the function the SMT
        /// and Lean proofs cover (`smod_branchless_equiv`). With `wide_arith.rem(x, 0) == 0`
        /// it yields 0 for a zero divisor and for `MIN_SIGNED % -1` without a special case.
        fn smod_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const top = s.pop_unsafe();
            const second = s.peek_unsafe();
            if (comptime WordType == u256) {
                if (second == 0) {
                    s.set_top_unsafe(0);
                    return N.next(self, .SMOD, cursor, s, gas);
                }
                const al = [4]u64{ t0, t1, t2, t3 };
                const bl = handler_abi.toLimbs(u256, second);
                if (fitsI64Limbs(al) and fitsI64Limbs(bl)) {
                    const a64: i64 = @bitCast(t0);
                    const b64: i64 = @bitCast(bl[0]);
                    if (!(a64 == std.math.minInt(i64) and b64 == -1)) {
                        s.set_top_unsafe(@bitCast(@as(i256, @rem(a64, b64))));
                        return N.next(self, .SMOD, cursor, s, gas);
                    }
                }
            }

            const remainder = wide_arith.rem(verified_ops.absTwoComp(top), verified_ops.absTwoComp(second));

            s.set_top_unsafe(verified_ops.smodFromUnsignedRem(top, remainder));
            return N.next(self, .SMOD, cursor, s, gas);
        }

        /// ADDMOD opcode (0x08) - (a + b) % N. All intermediate calculations are performed with arbitrary precision.
        pub fn addmod(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ADDMOD, cursor, s, gas);
            const addend1 = s.tos; // Top of stack (a)
            const addend2 = s.sp[1]; // Second on stack (b)
            const modulus = s.sp[2]; // Third on stack (N)
            // Inline path handles all one-limb operands, including overflowing sums
            // (`a + b >= 2^64`), with branchless conditional subtraction when reduced.
            if (anyWide(.{ addend1, addend2, modulus })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&addmod_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 2;
            s.tos = wide_arith.addmod64(@truncate(addend1), @truncate(addend2), @truncate(modulus));
            return N.next(self, .ADDMOD, cursor, s, gas);
        }

        /// ADDMOD for operands or sums wider than 64 bits. Entered by tail call from
        /// `addmod`. The sum is reduced as a 257-bit value, so it never wraps.
        fn addmod_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const addend1 = s.pop_unsafe(); // Top of stack (a)
            const addend2 = s.pop_unsafe(); // Second on stack (b)
            const modulus = s.peek_unsafe(); // Third on stack (N)
            s.set_top_unsafe(@intCast(wide_arith.addmod(addend1, addend2, modulus)));
            return N.next(self, .ADDMOD, cursor, s, gas);
        }

        /// MULMOD opcode (0x09) - (a * b) % N. All intermediate calculations are performed with arbitrary precision.
        pub fn mulmod(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .MULMOD, cursor, s, gas);
            const factor1 = s.tos; // Top of stack (a)
            const factor2 = s.sp[1]; // Second on stack (b)
            const modulus = s.sp[2]; // Third on stack (N)
            if (anyWide(.{ factor1, factor2, modulus })) {
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&mulmod_wide),
                    .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                );
            }

            s.sp += 2;
            s.tos = wide_arith.mulmod64(@truncate(factor1), @truncate(factor2), @truncate(modulus));
            return N.next(self, .MULMOD, cursor, s, gas);
        }

        /// MULMOD for operands wider than 64 bits. Entered by tail call from `mulmod`.
        /// The product is reduced as a 512-bit value, so it never wraps.
        fn mulmod_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const factor1 = s.pop_unsafe(); // Top of stack (a)
            const factor2 = s.pop_unsafe(); // Second on stack (b)
            const modulus = s.peek_unsafe(); // Third on stack (N)
            s.set_top_unsafe(@intCast(wide_arith.mulmod(factor1, factor2, modulus)));
            return N.next(self, .MULMOD, cursor, s, gas);
        }

        /// EXP opcode (0x0a) - `base ^ exponent` modulo 2^256.
        /// Stack: [base, exponent] → [result], base on top.
        ///
        /// EXP costs 10 + byte_gas * byte_len(exponent), where byte_gas is 10 before
        /// EIP-160 (Spurious Dragon) and 50 from then on. The 10 gas base is static and
        /// already charged with the basic block (OPCODE_INFO[EXP].gas_cost); the handler
        /// charges only the dynamic part, from the verified branchless byte length
        /// Single-limb exponentiation (`exponent <= maxInt(u64)`) with zero-bloat
        /// special-case shortcuts (`exponent == 0`, `base <= 1`, `even^>=256`) and no
        /// wasted trailing squaring.
        inline fn expU64(base: u256, exponent: u64) u256 {
            if (exponent == 0) return 1;
            if (base <= 1) return base;
            if ((base & 1) == 0 and exponent >= 256) return 0;
            var result: u256 = 1;
            var b = base;
            var e = exponent;
            while (true) {
                if ((e & 1) != 0) result *%= b;
                e >>= 1;
                if (e == 0) return result;
                b *%= b;
            }
        }

        /// EXP opcode (0x0a) - Exponential operation.
        /// Native `preserve_none` handler: charges dynamic EIP-160 gas directly in registers,
        /// handles single-limb exponents inline without wasted trailing squaring, and
        /// tail-calls `exp_wide` for multi-limb exponents (> 2^64 - 1).
        pub fn exp(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .EXP, cursor, s, gas);
            const base = s.tos; // Top of stack (base)
            const exponent = s.sp[1]; // Below top (exponent)

            const exp_bytes: u64 = verified_ops.expGasByteLenFast(exponent);
            const fork_eips = comptime eips.Eips{ .hardfork = FrameType.config.hardfork };
            const exp_byte_gas: u64 = comptime @intCast(fork_eips.eip_160_exp_byte_gas_cost());
            const gas_after = if (comptime FrameType.gas_checks_disabled)
                gas
            else
                verified_ops.chargeGasChecked(FrameType.GasType, gas, exp_byte_gas * exp_bytes) orelse {
                    @branchHint(.unlikely);
                    return N.exit(self, .EXP, s, gas, .out_of_gas);
                };

            if (!wide_arith.fitsU64(exponent)) {
                @branchHint(.unlikely);
                return @call(
                    handler_abi.tail_mod,
                    N.outlined(&exp_wide),
                    .{ self, cursor, sp, gas_after, t0, t1, t2, t3 },
                );
            }

            s.sp += 1;
            s.tos = @truncate(expU64(base, @truncate(exponent)));
            return N.next(self, .EXP, cursor, s, gas_after);
        }

        /// EXP for multi-limb exponents (> 2^64 - 1). Entered by tail call from `exp`
        /// after dynamic gas has already been charged.
        fn exp_wide(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) Handler {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const base = s.pop_unsafe();
            const exponent = s.peek_unsafe();
            // Here `exponent >= 2^64 >= 256`, so any even base yields 0 mod 2^256.
            const power: u256 = if ((base & 1) == 0)
                0
            else if (base == 1)
                1
            else if (base == std.math.maxInt(u256))
                if ((exponent & 1) == 0) 1 else std.math.maxInt(u256)
            else
                @call(.never_inline, verified_ops.expBySquaring, .{ base, exponent });
            s.set_top_unsafe(@truncate(power));
            return N.next(self, .EXP, cursor, s, gas);
        }

        /// SIGNEXTEND opcode (0x0b) - Sign extend operation.
        /// Uses `verified_ops.signextendFast`, the branchless form the SMT and Lean
        /// proofs show equal to the Yellow Paper definition (`signextend_branchless_equiv`).
        pub fn signextend(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .SIGNEXTEND, cursor, s, gas);
            const ext = s.pop_unsafe(); // Extension byte index (top of stack)
            const value = s.peek_unsafe(); // Value to extend (second element)
            s.set_top_unsafe(verified_ops.signextendFast(ext, value));
            return N.next(self, .SIGNEXTEND, cursor, s, gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends pushes and opcodes, asks for the
/// top stack items to be returned, and runs the program as the callee of one call.
const TestProgram = struct {
    code: [4096]u8 = undefined,
    len: usize = 0,

    const max_words = 8;
    const Outcome = struct {
        success: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        data: [max_words * 32]u8,
        data_len: usize,

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.data_len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.data[index * 32 ..][0..32], .big);
        }
    };

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        if (count > max_words) return error.TooManyWords;
        for (0..count) |index| {
            try self.op(.PUSH2);
            try self.byte(@intCast((index * 32) >> 8));
            try self.byte(@intCast((index * 32) & 0xff));
            try self.op(.MSTORE);
        }
        try self.op(.PUSH2);
        try self.byte(@intCast((@as(usize, count) * 32) >> 8));
        try self.byte(@intCast((@as(usize, count) * 32) & 0xff));
        try self.op(.PUSH1);
        try self.byte(0);
        try self.op(.RETURN);
    }

    fn run(self: *const TestProgram) !Outcome {
        const allocator = testing.allocator;
        var db = TestEvm.Db.init(allocator);
        defer db.deinit();

        const caller: primitives.Address = .{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
        const contract: primitives.Address = .{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };
        const code_hash = try db.set_code(self.code[0..self.len]);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .nonce = 0,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });

        const gas: u64 = 1_000_000;
        var evm = try TestEvm.init(allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, caller);
        defer evm.deinit();

        var result = evm.call(.{ .call = .{
            .caller = caller,
            .to = contract,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        defer result.deinit(allocator);
        var outcome = Outcome{
            .success = result.success,
            .gas_used = gas - result.gas_left,
            .data = undefined,
            .data_len = @min(result.output.len, max_words * 32),
        };
        @memcpy(outcome.data[0..outcome.data_len], result.output[0..outcome.data_len]);
        return outcome;
    }

    /// Runs `opcode` on `operands` and returns the single word it leaves on the stack.
    /// `operands[0]` is the top of the stack, as in the opcode's specification.
    fn eval(opcode: Opcode, operands: []const u256) !u256 {
        var program = TestProgram{};
        var index = operands.len;
        while (index > 0) : (index -= 1) try program.push(operands[index - 1]);
        try program.op(opcode);
        try program.returnTop(1);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        try testing.expectEqual(@as(usize, 32), outcome.data_len);
        return outcome.word(0);
    }
};

test "ADD opcode - basic addition" {
    try testing.expectEqual(@as(u256, 8), try TestProgram.eval(.ADD, &.{ 5, 3 }));
}

test "SUB opcode - basic subtraction keeps the remaining stack" {
    var program = TestProgram{};
    try program.push(0xAA);
    try program.push(3);
    try program.push(10);
    try program.op(.SUB);
    try program.returnTop(2);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 7), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xAA), try outcome.word(1));
}

test "ADD opcode - overflow wrapping" {
    // Test: MAX_U256 + 1 = 0 (wraps around)
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ADD, &.{ max, 1 }));
}

test "MUL opcode - basic multiplication" {
    // Test: 7 * 6 = 42
    try testing.expectEqual(@as(u256, 42), try TestProgram.eval(.MUL, &.{ 7, 6 }));
}

test "SUB opcode - basic subtraction" {
    // Test: 10 - 3 = 7
    try testing.expectEqual(@as(u256, 7), try TestProgram.eval(.SUB, &.{ 10, 3 }));
}

test "SUB opcode - underflow wrapping" {
    // Test: 0 - 1 = MAX_U256 (wraps around)
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.SUB, &.{ 0, 1 }));
}

test "DIV opcode - basic division" {
    // Test: 20 / 4 = 5
    try testing.expectEqual(@as(u256, 5), try TestProgram.eval(.DIV, &.{ 20, 4 }));
}

test "DIV opcode - division by zero" {
    // Test: 42 / 0 = 0 (EVM specification)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.DIV, &.{ 42, 0 }));
}

test "SDIV opcode - positive division" {
    // Test: 20 / 4 = 5
    try testing.expectEqual(@as(u256, 5), try TestProgram.eval(.SDIV, &.{ 20, 4 }));
}

test "SDIV opcode - negative division" {
    // Test: -20 / 4 = -5
    // In two's complement: -20 = MAX_U256 - 19
    const neg_20 = std.math.maxInt(u256) - 19;
    // -5 in two's complement
    const neg_5 = std.math.maxInt(u256) - 4;
    try testing.expectEqual(neg_5, try TestProgram.eval(.SDIV, &.{ neg_20, 4 }));
}

test "SDIV opcode - MIN/-1 overflow case" {
    // Test: MIN_SIGNED / -1 = MIN_SIGNED (special case)
    const min_signed = std.math.shl(u256, @as(u256, 1), 255); // 0x8000...000
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(min_signed, try TestProgram.eval(.SDIV, &.{ min_signed, neg_1 }));
}

test "MOD opcode - basic modulo" {
    // Test: 17 % 5 = 2
    try testing.expectEqual(@as(u256, 2), try TestProgram.eval(.MOD, &.{ 17, 5 }));
}

test "MOD opcode - modulo by zero" {
    // Test: 42 % 0 = 0 (EVM specification)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.MOD, &.{ 42, 0 }));
}

test "SMOD opcode - positive modulo" {
    // Test: 17 % 5 = 2
    try testing.expectEqual(@as(u256, 2), try TestProgram.eval(.SMOD, &.{ 17, 5 }));
}

test "SMOD opcode - negative modulo" {
    // Test: -17 % 5 = -2
    const neg_17 = std.math.maxInt(u256) - 16;
    // -2 in two's complement
    const neg_2 = std.math.maxInt(u256) - 1;
    try testing.expectEqual(neg_2, try TestProgram.eval(.SMOD, &.{ neg_17, 5 }));
}

test "ADDMOD opcode - basic addmod" {
    // Test: (10 + 20) % 7 = 2
    try testing.expectEqual(@as(u256, 2), try TestProgram.eval(.ADDMOD, &.{ 10, 20, 7 }));
}

test "ADDMOD opcode - overflow handling" {
    // (MAX - 1 + 2) % 10 = 2^256 % 10 = 6: the carry out of bit 255 takes part in the reduction.
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 6), try TestProgram.eval(.ADDMOD, &.{ max - 1, 2, 10 }));
}

test "ADDMOD opcode - modulo zero" {
    // Test: (10 + 20) % 0 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ADDMOD, &.{ 10, 20, 0 }));
}

test "MULMOD opcode - basic mulmod" {
    // Test: (10 * 20) % 7 = 4
    try testing.expectEqual(@as(u256, 4), try TestProgram.eval(.MULMOD, &.{ 10, 20, 7 }));
}

test "MULMOD opcode - modulo zero" {
    // Test: (10 * 20) % 0 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.MULMOD, &.{ 10, 20, 0 }));
}

test "EXP opcode - basic exponentiation" {
    // Test: 2^10 = 1024
    try testing.expectEqual(@as(u256, 1024), try TestProgram.eval(.EXP, &.{ 2, 10 }));
}

test "EXP opcode - zero exponent" {
    // Test: 42^0 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EXP, &.{ 42, 0 }));
}

test "EXP opcode - overflow wrapping" {
    // Test: 2^256 wraps around
    // 2^256 mod 2^256 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.EXP, &.{ 2, 256 }));
}

test "SIGNEXTEND opcode - extend positive byte" {
    // Test: sign extend 0x7F (positive) from byte 0
    try testing.expectEqual(@as(u256, 0x7F), try TestProgram.eval(.SIGNEXTEND, &.{ 0, 0x7F }));
}

test "SIGNEXTEND opcode - extend negative byte" {
    // Test: sign extend 0x80 (negative) from byte 0
    // Should be 0xFFFFFF...FF80
    const expected = std.math.maxInt(u256) - 0x7F;
    try testing.expectEqual(expected, try TestProgram.eval(.SIGNEXTEND, &.{ 0, 0x80 }));
}

test "SIGNEXTEND opcode - no extension needed" {
    // Test: sign extend with index >= 31 returns value unchanged
    const value: u256 = 0x123456789ABCDEF0;
    try testing.expectEqual(value, try TestProgram.eval(.SIGNEXTEND, &.{ 31, value }));
}

test "SIGNEXTEND opcode - index 32 returns unchanged" {
    // Test: sign extend with index = 32 returns value unchanged
    const value: u256 = 0x123456789ABCDEF0;
    try testing.expectEqual(value, try TestProgram.eval(.SIGNEXTEND, &.{ 32, value }));
}

test "SIGNEXTEND opcode - very large index" {
    // Test: sign extend with very large index (max u256) returns value unchanged
    const value: u256 = 0x123456789ABCDEF0;
    try testing.expectEqual(value, try TestProgram.eval(.SIGNEXTEND, &.{ std.math.maxInt(u256), value }));
}

test "SIGNEXTEND opcode - byte 2 with sign bit" {
    // Byte 2 of 0xFF8000 is 0xFF (sign bit set), so bytes 3..31 become 0xFF.
    const value: u256 = 0xFF8000;
    const expected: u256 = std.math.maxInt(u256) - 0x7FFF;
    try testing.expectEqual(expected, try TestProgram.eval(.SIGNEXTEND, &.{ 2, value }));
}

test "SIGNEXTEND opcode - byte 2 without sign bit" {
    // Similar to above but with positive value in byte 2
    const value: u256 = 0x00000000000000000000000000000000000000000000000000000000007F00;
    // Byte 2 is 0x7F (sign bit not set), so no extension needed
    const expected: u256 = 0x007F00;
    try testing.expectEqual(expected, try TestProgram.eval(.SIGNEXTEND, &.{ 2, value }));
}

test "SIGNEXTEND opcode - all edge indices" {
    const test_cases = [_]struct { index: u256, value: u256, expected: u256 }{
        // Index 0: extend from byte 0
        .{ .index = 0, .value = 0xFF, .expected = std.math.maxInt(u256) },
        .{ .index = 0, .value = 0x7F, .expected = 0x7F },

        // Index 1: extend from byte 1
        .{ .index = 1, .value = 0x8000, .expected = std.math.maxInt(u256) - 0x7FFF },
        .{ .index = 1, .value = 0x7FFF, .expected = 0x7FFF },

        // Index 30: extend from byte 30
        .{
            .index = 30,
            .value = std.math.shl(u256, 0x80, 30 * 8),
            .expected = std.math.maxInt(u256) - (std.math.shl(u256, 1, 31 * 8) - 1) + std.math.shl(u256, 0x80, 30 * 8),
        },

        // Index 31: no extension needed (full 32 bytes)
        .{ .index = 31, .value = std.math.maxInt(u256), .expected = std.math.maxInt(u256) },

        // Index 32: no extension needed
        .{ .index = 32, .value = 0x12345678, .expected = 0x12345678 },

        // Index 100: no extension needed
        .{ .index = 100, .value = 0xABCDEF, .expected = 0xABCDEF },
    };

    for (test_cases) |tc| {
        try testing.expectEqual(tc.expected, try TestProgram.eval(.SIGNEXTEND, &.{ tc.index, tc.value }));
    }
}

test "ADD opcode - zero addition" {
    // Test: 42 + 0 = 42
    try testing.expectEqual(@as(u256, 42), try TestProgram.eval(.ADD, &.{ 42, 0 }));
}

test "MUL opcode - multiplication by zero" {
    // Test: 42 * 0 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.MUL, &.{ 42, 0 }));
}

test "MUL opcode - multiplication overflow" {
    // Test: (2^128) * (2^128) = 0 (overflow wraps)
    const large = std.math.shl(u256, @as(u256, 1), 128);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.MUL, &.{ large, large }));
}

test "DIV opcode - large number division" {
    // Test: MAX_U256 / MAX_U256 = 1
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.DIV, &.{ max, max }));
}

test "SDIV opcode - division by zero" {
    // Test: -42 / 0 = 0
    const neg_42 = std.math.maxInt(u256) - 41;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SDIV, &.{ neg_42, 0 }));
}

test "SDIV opcode - negative by negative" {
    // Test: -20 / -4 = 5
    const neg_20 = std.math.maxInt(u256) - 19;
    const neg_4 = std.math.maxInt(u256) - 3;
    try testing.expectEqual(@as(u256, 5), try TestProgram.eval(.SDIV, &.{ neg_20, neg_4 }));
}

test "MOD opcode - exact division" {
    // Test: 20 % 4 = 0 (exact division)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.MOD, &.{ 20, 4 }));
}

test "SMOD opcode - both operands negative" {
    // Test: -17 % -5 = -2
    const neg_17 = std.math.maxInt(u256) - 16;
    const neg_5 = std.math.maxInt(u256) - 4;
    // Result is -2
    const neg_2 = std.math.maxInt(u256) - 1;
    try testing.expectEqual(neg_2, try TestProgram.eval(.SMOD, &.{ neg_17, neg_5 }));
}

test "SMOD opcode - positive mod negative" {
    // Test: 17 % -5 = 2
    const neg_5 = std.math.maxInt(u256) - 4;
    try testing.expectEqual(@as(u256, 2), try TestProgram.eval(.SMOD, &.{ 17, neg_5 }));
}

test "ADDMOD opcode - large numbers" {
    // Test: ((2^255) + (2^255)) % 7 = expected
    const large = std.math.shl(u256, @as(u256, 1), 255);
    // (2^256 % 7) = 2
    try testing.expectEqual(@as(u256, 2), try TestProgram.eval(.ADDMOD, &.{ large, large, 7 }));
}

test "MULMOD opcode - large multiplication" {
    // ((2^200) * (2^200)) % 13 = 2^400 % 13 = 3; the 512-bit product must not be truncated first.
    const large = std.math.shl(u256, @as(u256, 1), 200);
    try testing.expectEqual(@as(u256, 3), try TestProgram.eval(.MULMOD, &.{ large, large, 13 }));
}

test "EXP opcode - base 0" {
    // Test: 0^5 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.EXP, &.{ 0, 5 }));
}

test "EXP opcode - base 1" {
    // Test: 1^(MAX) = 1
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EXP, &.{ 1, max }));
}

test "EXP opcode - power of 2" {
    // Test: 2^64 = 18446744073709551616
    try testing.expectEqual(@as(u256, 1) << 64, try TestProgram.eval(.EXP, &.{ 2, 64 }));
}

test "SIGNEXTEND opcode - extend from byte 1" {
    // Test: sign extend 0x0080 from byte 1 (should not extend)
    try testing.expectEqual(@as(u256, 0x0080), try TestProgram.eval(.SIGNEXTEND, &.{ 1, 0x0080 }));
}

test "SIGNEXTEND opcode - extend negative from byte 1" {
    // Test: sign extend 0x8000 from byte 1 (should extend with FFs)
    // Should be 0xFFFF...FF8000
    const expected = std.math.maxInt(u256) - 0x7FFF;
    try testing.expectEqual(expected, try TestProgram.eval(.SIGNEXTEND, &.{ 1, 0x8000 }));
}

test "SIGNEXTEND opcode - large index" {
    // Test: sign extend with index 100 (>= 31) returns value unchanged
    try testing.expectEqual(@as(u256, 0xDEADBEEF), try TestProgram.eval(.SIGNEXTEND, &.{ 100, 0xDEADBEEF }));
}

test "arithmetic operations - sequential operations" {
    // ((10 + 20) * 3) - 15 = 75
    var program = TestProgram{};
    try program.push(15);
    try program.push(3);
    try program.push(20);
    try program.push(10);
    try program.op(.ADD);
    try program.op(.MUL);
    try program.op(.SUB);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 75), try outcome.word(0));
}

test "MULMOD opcode - edge case with overflow prevention" {
    // (MAX * MAX) % (2^200 - 357), computed over the full 512-bit product.
    const max = std.math.maxInt(u256);
    const modulus = (@as(u256, 1) << 200) - 357;
    const expected: u256 = 0x1f1d8fffffffffffd3600000000000001;
    try testing.expectEqual(expected, try TestProgram.eval(.MULMOD, &.{ max, max, modulus }));
}

test "EXP opcode - special cases" {
    // 0^0 = 1 by EVM convention.
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EXP, &.{ 0, 0 }));

    // MAX^2 = (-1)^2 = 1 modulo 2^256.
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EXP, &.{ max, 2 }));
}

test "ADDMOD/MULMOD consistency" {
    const first: u256 = 12345;
    const second: u256 = 67890;
    const modulus: u256 = 997; // prime

    try testing.expectEqual((first + second) % modulus, try TestProgram.eval(.ADDMOD, &.{ first, second, modulus }));
    try testing.expectEqual((first * second) % modulus, try TestProgram.eval(.MULMOD, &.{ first, second, modulus }));
}

test "ADDMOD opcode - modulus equals 1" {
    // Test: (100 + 200) % 1 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ADDMOD, &.{ 100, 200, 1 }));
}

test "SIGNEXTEND opcode - boundary byte indices" {
    // Index 30 extends from bit 247: a value with that bit set gains an all-ones top byte.
    const negative_at_30 = std.math.shl(u256, 0x80, 30 * 8);
    const extended = negative_at_30 | std.math.shl(u256, 0xFF, 31 * 8);
    try testing.expectEqual(extended, try TestProgram.eval(.SIGNEXTEND, &.{ 30, negative_at_30 }));

    // Index 30 with bit 247 clear leaves the low bytes alone and clears nothing.
    try testing.expectEqual(@as(u256, 0x80), try TestProgram.eval(.SIGNEXTEND, &.{ 30, 0x80 }));

    // Index 31 covers the whole word: nothing to extend.
    try testing.expectEqual(@as(u256, 0x80), try TestProgram.eval(.SIGNEXTEND, &.{ 31, 0x80 }));
}

test "MUL opcode - maximum value overflow" {
    // Test: MAX * 2 = MAX-1 (wraps due to overflow)
    const max = std.math.maxInt(u256);
    // MAX * 2 = MAX + MAX = wraps to MAX - 1
    try testing.expectEqual(max - 1, try TestProgram.eval(.MUL, &.{ max, 2 }));
}

test "MUL opcode - edge overflow cases" {
    // Test: (2^255) * 3 should wrap
    const half_max = @as(u256, 1) << 255;
    // Result wraps around due to overflow
    const expected = half_max *% 3;
    try testing.expectEqual(expected, try TestProgram.eval(.MUL, &.{ half_max, 3 }));
}

test "EXP opcode - large exponent overflow" {
    // 3^255 modulo 2^256.
    const expected: u256 = 0x428f4f92af1aaa80aa46162b1f71e981273601f4ad1dd4709b5aca650265a6ab;
    try testing.expectEqual(expected, try TestProgram.eval(.EXP, &.{ 3, 255 }));
}

test "EXP opcode - overflow in intermediate calculations" {
    // 257^200 modulo 2^256: the squared base wraps several times on the way.
    const expected: u256 = 0x1e1c58cef8a20c5328a5d4afa0f3d27febad4579427efc64474a0fa0c5bcc801;
    try testing.expectEqual(expected, try TestProgram.eval(.EXP, &.{ 257, 200 }));
}

test "MULMOD opcode - reduces the full product, not the wrapped one" {
    // (2^200 + 1)^2 does not fit in 256 bits. Reducing the wrapped product gives a
    // different residue than reducing the true 512-bit product, which is 100.
    const factor = (@as(u256, 1) << 200) + 1;
    const modulus = (@as(u256, 1) << 100) + 3;
    const wrapped = (factor *% factor) % modulus;
    try testing.expect(wrapped != 100);
    try testing.expectEqual(@as(u256, 100), try TestProgram.eval(.MULMOD, &.{ factor, factor, modulus }));
}

test "SUB opcode - 2^64 - 1 borrows across the low limb" {
    const value_2_pow_64: u256 = @as(u256, 1) << 64;
    const expected: u256 = 0xffffffffffffffff;
    try testing.expectEqual(expected, try TestProgram.eval(.SUB, &.{ value_2_pow_64, 1 }));
}
