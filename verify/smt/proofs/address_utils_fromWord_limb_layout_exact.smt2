;; ==========================================================================
;; Theorem : address_utils_fromWord_limb_layout_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words `v` in `src/instructions/address_utils.zig:fromWord`:
;;   writing `[0..8] = (v >> 96)[63:0]`, `[8..16] = (v >> 32)[63:0]`, `[16..20] = v[31:0]`
;;   in big-endian order produces the exact 160-bit big-endian address `v[159:0]`
;;   (matching `bytesEqual`/`codeSetIndex` load boundaries and ignoring bits `[255:160]`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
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

(declare-const v Word)
(define-fun hi64 () (_ BitVec 64) ((_ extract 63 0) (bvlshr v #x0000000000000000000000000000000000000000000000000000000000000060)))
(define-fun mid64 () (_ BitVec 64) ((_ extract 63 0) (bvlshr v #x0000000000000000000000000000000000000000000000000000000000000020)))
(define-fun lo32 () (_ BitVec 32) ((_ extract 31 0) v))
(define-fun packed () (_ BitVec 160) (concat hi64 mid64 lo32))
(define-fun spec () (_ BitVec 160) ((_ extract 159 0) v))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= packed spec)))
(check-sat)
(exit)
