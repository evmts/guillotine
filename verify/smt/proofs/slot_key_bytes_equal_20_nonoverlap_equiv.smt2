;; ==========================================================================
;; Theorem : slot_key_bytes_equal_20_nonoverlap_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 20-byte addresses `a, b` in `src/storage/slot_key.zig:bytesEqual`:
;;   the non-overlapping word-comparison `(a[0..8]^b[0..8]) | (a[8..16]^b[8..16]) | (a[16..20]^b[16..20]) == 0`
;;   is identically equivalent to exact 160-bit bytewise equality `a == b`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/slot_key.zig:29 (bytesEqual)
;;   | pub inline fn bytesEqual(comptime size: usize, left: *const [size]u8, right: *const [size]u8) bool {
;;   |     var difference: u64 = 0;
;;   |     comptime var offset = 0;
;;   |     inline while (offset + 8 <= size) : (offset += 8) {
;;   |         difference |= readWord(size, left, offset) ^ readWord(size, right, offset);
;;   |     }
;;   |     if (comptime offset + 4 <= size) {
;;   |         difference |= @as(u64, std.mem.readInt(u32, left[offset..][0..4], .little) ^ std.mem.readInt(u32, right[offset..][0..4], .little));
;;   |         offset += 4;
;;   |     }
;;   |     if (comptime offset + 2 <= size) {
;;   |         difference |= @as(u64, std.mem.readInt(u16, left[offset..][0..2], .little) ^ std.mem.readInt(u16, right[offset..][0..2], .little));
;;   |         offset += 2;
;;   |     }
;;   |     if (comptime offset < size) {
;;   |         difference |= @as(u64, left[offset] ^ right[offset]);
;;   |     }
;;   |     return difference == 0;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a (_ BitVec 160))
(declare-const b (_ BitVec 160))
(define-fun w0 () (_ BitVec 64) (bvxor ((_ extract 63 0) a) ((_ extract 63 0) b)))
(define-fun w1 () (_ BitVec 64) (bvxor ((_ extract 127 64) a) ((_ extract 127 64) b)))
(define-fun w2 () (_ BitVec 64) ((_ zero_extend 32) (bvxor ((_ extract 159 128) a) ((_ extract 159 128) b))))
(define-fun fast_eq () Bool (= (bvor (bvor w0 w1) w2) #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= fast_eq (= a b))))
(check-sat)
(exit)
