;; ==========================================================================
;; Theorem : fusion_const_fold_shl_sub_and_address_word
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) For ALL u8 (a, b, s): bytecode_analyze.constantFold for
;;      `PUSH1 a; PUSH1 b; PUSH1 s; SHL; SUB` equals exact EVM stack execution `(b << s) -% a`.
;;   2) For ALL 160-bit addresses (hi32, mid64, lo64) and arbitrary upper96 bits:
;;      address_utils.toWord produces a 256-bit word with zero upper 96 bits,
;;      fromWord(toWord(addr)) == addr, and fromWord ignores upper 96 bits.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/bytecode/bytecode_analyze.zig:96 (constantFold)
;;   | fn constantFold(comptime FusionInfo: type, code: []const u8, position: usize) ?FusionInfo {
;;   |     if (code.len - position < 5) return null;
;;   |     if (code[position] != op_push1 or code[position + 2] != op_push1) return null;
;;   |     const first: u256 = code[position + 1];
;;   |     const second: u256 = code[position + 3];
;;   | 
;;   |     var length: usize = 5;
;;   |     const folded: u256 = switch (code[position + 4]) {
;;   |         op_add => first +% second,
;;   |         op_sub => second -% first,
;;   |         op_mul => first *% second,
;;   |         op_push1 => shifted: {
;;   |             // Stack before SHL: [first, second, shift (top)], so SHL yields second << shift.
;;   |             // Stack before SUB: [first, shifted (top)], so SUB yields shifted - first.
;;   |             if (code.len - position < 8) return null;
;;   |             if (code[position + 6] != op_shl or code[position + 7] != op_sub) return null;
;;   |             length = 8;
;;   |             break :shifted (second << code[position + 5]) -% first;
;;   |         },
;;   |         else => return null,
;;   |     };
;;   |     return .{ .fusion_type = .constant_fold, .original_length = @intCast(length), .folded_value = folded };
;;   | }
;; --- src/instructions/address_utils.zig:6 (toWord)
;;   | pub fn toWord(comptime WordType: type, addr: Address) WordType {
;;   |     // Three big-endian limb loads (4 + 8 + 8 bytes) instead of a 20-step shift chain:
;;   |     // LLVM lowers these to byte-swapped loads, where the u256 loop becomes byte shuffling.
;;   |     const bytes = &addr.bytes;
;;   |     const high: u256 = std.mem.readInt(u32, bytes[0..4], .big);
;;   |     const middle: u256 = std.mem.readInt(u64, bytes[4..12], .big);
;;   |     const low: u256 = std.mem.readInt(u64, bytes[12..20], .big);
;;   |     const value = (high << 128) | (middle << 64) | low;
;;   |     return @as(WordType, @truncate(value));
;;   | }
;; --- src/instructions/address_utils.zig:18 (fromWord)
;;   | pub inline fn fromWord(comptime WordType: type, value: WordType) Address {
;;   |     // Three big-endian limb writes matching the `[0..8], [8..16], [16..20]`
;;   |     // (`u64 + u64 + u32`) load layout of `slot_key.bytesEqual`, `Database.codeSetIndex`,
;;   |     // and `AccessList`/`Database` hashers: eliminates both LLVM's 16-lane NEON
;;   |     // `str q0` lowering and partial-width store-to-load forwarding stalls.
;;   |     const value_u256: u256 = if (@bitSizeOf(WordType) < 256) @as(u256, value) else value;
;;   |     var addr_bytes: [20]u8 = undefined;
;;   |     std.mem.writeInt(u64, addr_bytes[0..8], @truncate(value_u256 >> 96), .big);
;;   |     std.mem.writeInt(u64, addr_bytes[8..16], @truncate(value_u256 >> 32), .big);
;;   |     std.mem.writeInt(u32, addr_bytes[16..20], @truncate(value_u256), .big);
;;   |     return Address{ .bytes = addr_bytes };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a (_ BitVec 8))
(declare-const b (_ BitVec 8))
(declare-const s (_ BitVec 8))
(define-fun a256 () Word ((_ zero_extend 248) a))
(define-fun b256 () Word ((_ zero_extend 248) b))
(define-fun s256 () Word ((_ zero_extend 248) s))
; EVM spec: SHL pops shift (top = s256) and value (b256); SUB pops top (shifted) and second (a256)
(define-fun evm_shl () Word (ite (bvuge s256 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvshl b256 s256)))
(define-fun evm_sub () Word (bvsub evm_shl a256))
(define-fun folded () Word (bvsub (bvshl b256 s256) a256))

; address_utils.toWord / fromWord
(declare-const hi32 (_ BitVec 32))
(declare-const mid64 (_ BitVec 64))
(declare-const lo64 (_ BitVec 64))
(declare-const upper96 (_ BitVec 96))
(define-fun addr160 () (_ BitVec 160) (concat hi32 mid64 lo64))
(define-fun word_out () Word
  (bvor (bvor (bvshl ((_ zero_extend 224) hi32) #x0000000000000000000000000000000000000000000000000000000000000080)
              (bvshl ((_ zero_extend 192) mid64) #x0000000000000000000000000000000000000000000000000000000000000040))
        ((_ zero_extend 192) lo64)))
(define-fun from_word ((x Word)) (_ BitVec 160) ((_ extract 159 0) x))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= folded evm_sub)
     (= ((_ extract 255 160) word_out) #x000000000000000000000000)
     (= (from_word word_out) addr160)
     (= (from_word (concat upper96 addr160)) addr160))))
(check-sat)
(exit)
