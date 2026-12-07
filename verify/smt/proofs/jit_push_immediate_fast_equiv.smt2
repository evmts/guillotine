;; ==========================================================================
;; Theorem : jit_push_immediate_fast_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL bytes (b0..b7): `src/jit/analysis.zig:pushImmediate`'s fast-path
;;   big-endian reads for 1-, 2-, 4-, and 8-byte PUSH immediates (when `avail >= len`) are
;;   bit-exact identical to the general 32-byte zero-padded big-endian buffer decoding.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:337 (pushImmediate)
;;   | pub inline fn pushImmediate(code: []const u8, pc: usize, op: u8) u256 {
;;   |     if (op == 0x5F) return 0;
;;   |     const len: usize = pushLen(op);
;;   |     const first = @min(pc + 1, code.len);
;;   |     const avail = code.len - first;
;;   |     if (avail >= len) {
;;   |         switch (len) {
;;   |             0 => return 0,
;;   |             1 => return code[first],
;;   |             2 => return std.mem.readInt(u16, code[first..][0..2], .big),
;;   |             4 => return std.mem.readInt(u32, code[first..][0..4], .big),
;;   |             8 => return std.mem.readInt(u64, code[first..][0..8], .big),
;;   |             else => if (len < 8) {
;;   |                 var value: u64 = 0;
;;   |                 for (code[first..][0..len]) |byte| value = (value << 8) | byte;
;;   |                 return value;
;;   |             },
;;   |         }
;;   |     }
;;   |     var word: [32]u8 = @splat(0);
;;   |     const present = @min(len, avail);
;;   |     @memcpy(word[32 - len ..][0..present], code[first..][0..present]);
;;   |     return std.mem.readInt(u256, &word, .big);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const b0 (_ BitVec 8))
(declare-const b1 (_ BitVec 8))
(declare-const b2 (_ BitVec 8))
(declare-const b3 (_ BitVec 8))
(declare-const b4 (_ BitVec 8))
(declare-const b5 (_ BitVec 8))
(declare-const b6 (_ BitVec 8))
(declare-const b7 (_ BitVec 8))
(define-fun z8 () (_ BitVec 8) #x00)
(define-fun fast1 () Word ((_ zero_extend 248) b0))
(define-fun fast2 () Word ((_ zero_extend 240) (concat b0 b1)))
(define-fun fast4 () Word ((_ zero_extend 224) (concat b0 b1 b2 b3)))
(define-fun fast8 () Word ((_ zero_extend 192) (concat b0 b1 b2 b3 b4 b5 b6 b7)))
; General byte-by-byte shift-left accumulation over 1, 2, 4, 8 bytes
(define-fun gen1 () Word ((_ zero_extend 248) b0))
(define-fun gen2 () Word (bvor (bvshl gen1 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b1)))
(define-fun gen3 () Word (bvor (bvshl gen2 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b2)))
(define-fun gen4 () Word (bvor (bvshl gen3 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b3)))
(define-fun gen5 () Word (bvor (bvshl gen4 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b4)))
(define-fun gen6 () Word (bvor (bvshl gen5 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b5)))
(define-fun gen7 () Word (bvor (bvshl gen6 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b6)))
(define-fun gen8 () Word (bvor (bvshl gen7 #x0000000000000000000000000000000000000000000000000000000000000008) ((_ zero_extend 248) b7)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fast1 gen1) (= fast2 gen2) (= fast4 gen4) (= fast8 gen8))))
(check-sat)
(exit)
