;; ==========================================================================
;; Theorem : jumpdests_cover_backstep_umaxv_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 32-byte bytecode windows `win[0..31]` preceding `pc >= 32` in
;;   `src/frame/baseline_interpreter.zig:JumpDests.coverBackstep`:
;;   the AArch64 NEON lane-ID max reduction (`max_id = max_{j} (covered(j) ? j+1 : 0)`,
;;   `dist = max_id == 0 ? 0 : 33 - max_id`) equals the scalar reference loop searching
;;   distances `d = 1..32` for the rightmost PUSH byte covering `pc`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/baseline_interpreter.zig:95 (coverBackstep)
;;   |     inline fn coverBackstep(code: []const u8, pc: usize) usize {
;;   |         if (pc >= 32) {
;;   |             if (comptime builtin.cpu.arch == .aarch64) {
;;   |                 // On AArch64 NEON, bitcasting @Vector(32, bool) -> u32 lowers to two
;;   |                 // addv/zip/ext/fmov sequences (~16 insns). Masking 1-based lane IDs
;;   |                 // and reducing with umax + umaxv finds the rightmost covering byte
;;   |                 // directly in ~7 NEON instructions and a single FP->GPR transfer.
;;   |                 const w_lo: HalfWindow = code[pc - 32 ..][0..16].*;
;;   |                 const w_hi: HalfWindow = code[pc - 16 ..][0..16].*;
;;   |                 const zero: HalfWindow = @splat(0);
;;   |                 const m_lo = @select(u8, (w_lo -% cover_first_lo) <= cover_span_lo, lane_id_lo, zero);
;;   |                 const m_hi = @select(u8, (w_hi -% cover_first_hi) <= cover_span_hi, lane_id_hi, zero);
;;   |                 const max_id: u8 = @reduce(.Max, @max(m_lo, m_hi));
;;   |                 return if (max_id == 0) 0 else 33 - @as(usize, max_id);
;;   |             }
;;   |             const window: Window = code[pc - 32 ..][0..32].*;
;;   |             const cover_mask: u32 = @bitCast((window -% cover_first) <= cover_span);
;;   |             if (cover_mask == 0) return 0;
;;   |             const rightmost: usize = 31 - @clz(cover_mask);
;;   |             return 32 - rightmost;
;;   |         }
;;   |         var distance: usize = 1;
;;   |         while (distance <= pc) : (distance += 1) {
;;   |             const byte = code[pc - distance];
;;   |             if (byte >= 0x5F + distance and byte <= 0x7F) return distance;
;;   |         }
;;   |         return 0;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const win (_ BitVec 256))
(define-fun b0 () (_ BitVec 8) ((_ extract 7 0) win))
(define-fun cov_simd0 () Bool (bvule (bvsub b0 (_ bv127 8)) (_ bv0 8)))
(define-fun cov_ref0 () Bool (and (bvuge b0 (_ bv127 8)) (bvule b0 (_ bv127 8))))
(define-fun id0 () (_ BitVec 8) (ite cov_simd0 (_ bv1 8) (_ bv0 8)))
(define-fun b1 () (_ BitVec 8) ((_ extract 15 8) win))
(define-fun cov_simd1 () Bool (bvule (bvsub b1 (_ bv126 8)) (_ bv1 8)))
(define-fun cov_ref1 () Bool (and (bvuge b1 (_ bv126 8)) (bvule b1 (_ bv127 8))))
(define-fun id1 () (_ BitVec 8) (ite cov_simd1 (_ bv2 8) (_ bv0 8)))
(define-fun b2 () (_ BitVec 8) ((_ extract 23 16) win))
(define-fun cov_simd2 () Bool (bvule (bvsub b2 (_ bv125 8)) (_ bv2 8)))
(define-fun cov_ref2 () Bool (and (bvuge b2 (_ bv125 8)) (bvule b2 (_ bv127 8))))
(define-fun id2 () (_ BitVec 8) (ite cov_simd2 (_ bv3 8) (_ bv0 8)))
(define-fun b3 () (_ BitVec 8) ((_ extract 31 24) win))
(define-fun cov_simd3 () Bool (bvule (bvsub b3 (_ bv124 8)) (_ bv3 8)))
(define-fun cov_ref3 () Bool (and (bvuge b3 (_ bv124 8)) (bvule b3 (_ bv127 8))))
(define-fun id3 () (_ BitVec 8) (ite cov_simd3 (_ bv4 8) (_ bv0 8)))
(define-fun b4 () (_ BitVec 8) ((_ extract 39 32) win))
(define-fun cov_simd4 () Bool (bvule (bvsub b4 (_ bv123 8)) (_ bv4 8)))
(define-fun cov_ref4 () Bool (and (bvuge b4 (_ bv123 8)) (bvule b4 (_ bv127 8))))
(define-fun id4 () (_ BitVec 8) (ite cov_simd4 (_ bv5 8) (_ bv0 8)))
(define-fun b5 () (_ BitVec 8) ((_ extract 47 40) win))
(define-fun cov_simd5 () Bool (bvule (bvsub b5 (_ bv122 8)) (_ bv5 8)))
(define-fun cov_ref5 () Bool (and (bvuge b5 (_ bv122 8)) (bvule b5 (_ bv127 8))))
(define-fun id5 () (_ BitVec 8) (ite cov_simd5 (_ bv6 8) (_ bv0 8)))
(define-fun b6 () (_ BitVec 8) ((_ extract 55 48) win))
(define-fun cov_simd6 () Bool (bvule (bvsub b6 (_ bv121 8)) (_ bv6 8)))
(define-fun cov_ref6 () Bool (and (bvuge b6 (_ bv121 8)) (bvule b6 (_ bv127 8))))
(define-fun id6 () (_ BitVec 8) (ite cov_simd6 (_ bv7 8) (_ bv0 8)))
(define-fun b7 () (_ BitVec 8) ((_ extract 63 56) win))
(define-fun cov_simd7 () Bool (bvule (bvsub b7 (_ bv120 8)) (_ bv7 8)))
(define-fun cov_ref7 () Bool (and (bvuge b7 (_ bv120 8)) (bvule b7 (_ bv127 8))))
(define-fun id7 () (_ BitVec 8) (ite cov_simd7 (_ bv8 8) (_ bv0 8)))
(define-fun b8 () (_ BitVec 8) ((_ extract 71 64) win))
(define-fun cov_simd8 () Bool (bvule (bvsub b8 (_ bv119 8)) (_ bv8 8)))
(define-fun cov_ref8 () Bool (and (bvuge b8 (_ bv119 8)) (bvule b8 (_ bv127 8))))
(define-fun id8 () (_ BitVec 8) (ite cov_simd8 (_ bv9 8) (_ bv0 8)))
(define-fun b9 () (_ BitVec 8) ((_ extract 79 72) win))
(define-fun cov_simd9 () Bool (bvule (bvsub b9 (_ bv118 8)) (_ bv9 8)))
(define-fun cov_ref9 () Bool (and (bvuge b9 (_ bv118 8)) (bvule b9 (_ bv127 8))))
(define-fun id9 () (_ BitVec 8) (ite cov_simd9 (_ bv10 8) (_ bv0 8)))
(define-fun b10 () (_ BitVec 8) ((_ extract 87 80) win))
(define-fun cov_simd10 () Bool (bvule (bvsub b10 (_ bv117 8)) (_ bv10 8)))
(define-fun cov_ref10 () Bool (and (bvuge b10 (_ bv117 8)) (bvule b10 (_ bv127 8))))
(define-fun id10 () (_ BitVec 8) (ite cov_simd10 (_ bv11 8) (_ bv0 8)))
(define-fun b11 () (_ BitVec 8) ((_ extract 95 88) win))
(define-fun cov_simd11 () Bool (bvule (bvsub b11 (_ bv116 8)) (_ bv11 8)))
(define-fun cov_ref11 () Bool (and (bvuge b11 (_ bv116 8)) (bvule b11 (_ bv127 8))))
(define-fun id11 () (_ BitVec 8) (ite cov_simd11 (_ bv12 8) (_ bv0 8)))
(define-fun b12 () (_ BitVec 8) ((_ extract 103 96) win))
(define-fun cov_simd12 () Bool (bvule (bvsub b12 (_ bv115 8)) (_ bv12 8)))
(define-fun cov_ref12 () Bool (and (bvuge b12 (_ bv115 8)) (bvule b12 (_ bv127 8))))
(define-fun id12 () (_ BitVec 8) (ite cov_simd12 (_ bv13 8) (_ bv0 8)))
(define-fun b13 () (_ BitVec 8) ((_ extract 111 104) win))
(define-fun cov_simd13 () Bool (bvule (bvsub b13 (_ bv114 8)) (_ bv13 8)))
(define-fun cov_ref13 () Bool (and (bvuge b13 (_ bv114 8)) (bvule b13 (_ bv127 8))))
(define-fun id13 () (_ BitVec 8) (ite cov_simd13 (_ bv14 8) (_ bv0 8)))
(define-fun b14 () (_ BitVec 8) ((_ extract 119 112) win))
(define-fun cov_simd14 () Bool (bvule (bvsub b14 (_ bv113 8)) (_ bv14 8)))
(define-fun cov_ref14 () Bool (and (bvuge b14 (_ bv113 8)) (bvule b14 (_ bv127 8))))
(define-fun id14 () (_ BitVec 8) (ite cov_simd14 (_ bv15 8) (_ bv0 8)))
(define-fun b15 () (_ BitVec 8) ((_ extract 127 120) win))
(define-fun cov_simd15 () Bool (bvule (bvsub b15 (_ bv112 8)) (_ bv15 8)))
(define-fun cov_ref15 () Bool (and (bvuge b15 (_ bv112 8)) (bvule b15 (_ bv127 8))))
(define-fun id15 () (_ BitVec 8) (ite cov_simd15 (_ bv16 8) (_ bv0 8)))
(define-fun b16 () (_ BitVec 8) ((_ extract 135 128) win))
(define-fun cov_simd16 () Bool (bvule (bvsub b16 (_ bv111 8)) (_ bv16 8)))
(define-fun cov_ref16 () Bool (and (bvuge b16 (_ bv111 8)) (bvule b16 (_ bv127 8))))
(define-fun id16 () (_ BitVec 8) (ite cov_simd16 (_ bv17 8) (_ bv0 8)))
(define-fun b17 () (_ BitVec 8) ((_ extract 143 136) win))
(define-fun cov_simd17 () Bool (bvule (bvsub b17 (_ bv110 8)) (_ bv17 8)))
(define-fun cov_ref17 () Bool (and (bvuge b17 (_ bv110 8)) (bvule b17 (_ bv127 8))))
(define-fun id17 () (_ BitVec 8) (ite cov_simd17 (_ bv18 8) (_ bv0 8)))
(define-fun b18 () (_ BitVec 8) ((_ extract 151 144) win))
(define-fun cov_simd18 () Bool (bvule (bvsub b18 (_ bv109 8)) (_ bv18 8)))
(define-fun cov_ref18 () Bool (and (bvuge b18 (_ bv109 8)) (bvule b18 (_ bv127 8))))
(define-fun id18 () (_ BitVec 8) (ite cov_simd18 (_ bv19 8) (_ bv0 8)))
(define-fun b19 () (_ BitVec 8) ((_ extract 159 152) win))
(define-fun cov_simd19 () Bool (bvule (bvsub b19 (_ bv108 8)) (_ bv19 8)))
(define-fun cov_ref19 () Bool (and (bvuge b19 (_ bv108 8)) (bvule b19 (_ bv127 8))))
(define-fun id19 () (_ BitVec 8) (ite cov_simd19 (_ bv20 8) (_ bv0 8)))
(define-fun b20 () (_ BitVec 8) ((_ extract 167 160) win))
(define-fun cov_simd20 () Bool (bvule (bvsub b20 (_ bv107 8)) (_ bv20 8)))
(define-fun cov_ref20 () Bool (and (bvuge b20 (_ bv107 8)) (bvule b20 (_ bv127 8))))
(define-fun id20 () (_ BitVec 8) (ite cov_simd20 (_ bv21 8) (_ bv0 8)))
(define-fun b21 () (_ BitVec 8) ((_ extract 175 168) win))
(define-fun cov_simd21 () Bool (bvule (bvsub b21 (_ bv106 8)) (_ bv21 8)))
(define-fun cov_ref21 () Bool (and (bvuge b21 (_ bv106 8)) (bvule b21 (_ bv127 8))))
(define-fun id21 () (_ BitVec 8) (ite cov_simd21 (_ bv22 8) (_ bv0 8)))
(define-fun b22 () (_ BitVec 8) ((_ extract 183 176) win))
(define-fun cov_simd22 () Bool (bvule (bvsub b22 (_ bv105 8)) (_ bv22 8)))
(define-fun cov_ref22 () Bool (and (bvuge b22 (_ bv105 8)) (bvule b22 (_ bv127 8))))
(define-fun id22 () (_ BitVec 8) (ite cov_simd22 (_ bv23 8) (_ bv0 8)))
(define-fun b23 () (_ BitVec 8) ((_ extract 191 184) win))
(define-fun cov_simd23 () Bool (bvule (bvsub b23 (_ bv104 8)) (_ bv23 8)))
(define-fun cov_ref23 () Bool (and (bvuge b23 (_ bv104 8)) (bvule b23 (_ bv127 8))))
(define-fun id23 () (_ BitVec 8) (ite cov_simd23 (_ bv24 8) (_ bv0 8)))
(define-fun b24 () (_ BitVec 8) ((_ extract 199 192) win))
(define-fun cov_simd24 () Bool (bvule (bvsub b24 (_ bv103 8)) (_ bv24 8)))
(define-fun cov_ref24 () Bool (and (bvuge b24 (_ bv103 8)) (bvule b24 (_ bv127 8))))
(define-fun id24 () (_ BitVec 8) (ite cov_simd24 (_ bv25 8) (_ bv0 8)))
(define-fun b25 () (_ BitVec 8) ((_ extract 207 200) win))
(define-fun cov_simd25 () Bool (bvule (bvsub b25 (_ bv102 8)) (_ bv25 8)))
(define-fun cov_ref25 () Bool (and (bvuge b25 (_ bv102 8)) (bvule b25 (_ bv127 8))))
(define-fun id25 () (_ BitVec 8) (ite cov_simd25 (_ bv26 8) (_ bv0 8)))
(define-fun b26 () (_ BitVec 8) ((_ extract 215 208) win))
(define-fun cov_simd26 () Bool (bvule (bvsub b26 (_ bv101 8)) (_ bv26 8)))
(define-fun cov_ref26 () Bool (and (bvuge b26 (_ bv101 8)) (bvule b26 (_ bv127 8))))
(define-fun id26 () (_ BitVec 8) (ite cov_simd26 (_ bv27 8) (_ bv0 8)))
(define-fun b27 () (_ BitVec 8) ((_ extract 223 216) win))
(define-fun cov_simd27 () Bool (bvule (bvsub b27 (_ bv100 8)) (_ bv27 8)))
(define-fun cov_ref27 () Bool (and (bvuge b27 (_ bv100 8)) (bvule b27 (_ bv127 8))))
(define-fun id27 () (_ BitVec 8) (ite cov_simd27 (_ bv28 8) (_ bv0 8)))
(define-fun b28 () (_ BitVec 8) ((_ extract 231 224) win))
(define-fun cov_simd28 () Bool (bvule (bvsub b28 (_ bv99 8)) (_ bv28 8)))
(define-fun cov_ref28 () Bool (and (bvuge b28 (_ bv99 8)) (bvule b28 (_ bv127 8))))
(define-fun id28 () (_ BitVec 8) (ite cov_simd28 (_ bv29 8) (_ bv0 8)))
(define-fun b29 () (_ BitVec 8) ((_ extract 239 232) win))
(define-fun cov_simd29 () Bool (bvule (bvsub b29 (_ bv98 8)) (_ bv29 8)))
(define-fun cov_ref29 () Bool (and (bvuge b29 (_ bv98 8)) (bvule b29 (_ bv127 8))))
(define-fun id29 () (_ BitVec 8) (ite cov_simd29 (_ bv30 8) (_ bv0 8)))
(define-fun b30 () (_ BitVec 8) ((_ extract 247 240) win))
(define-fun cov_simd30 () Bool (bvule (bvsub b30 (_ bv97 8)) (_ bv30 8)))
(define-fun cov_ref30 () Bool (and (bvuge b30 (_ bv97 8)) (bvule b30 (_ bv127 8))))
(define-fun id30 () (_ BitVec 8) (ite cov_simd30 (_ bv31 8) (_ bv0 8)))
(define-fun b31 () (_ BitVec 8) ((_ extract 255 248) win))
(define-fun cov_simd31 () Bool (bvule (bvsub b31 (_ bv96 8)) (_ bv31 8)))
(define-fun cov_ref31 () Bool (and (bvuge b31 (_ bv96 8)) (bvule b31 (_ bv127 8))))
(define-fun id31 () (_ BitVec 8) (ite cov_simd31 (_ bv32 8) (_ bv0 8)))
(define-fun mx1 () (_ BitVec 8) (ite (bvugt id1 id0) id1 id0))
(define-fun mx2 () (_ BitVec 8) (ite (bvugt id2 mx1) id2 mx1))
(define-fun mx3 () (_ BitVec 8) (ite (bvugt id3 mx2) id3 mx2))
(define-fun mx4 () (_ BitVec 8) (ite (bvugt id4 mx3) id4 mx3))
(define-fun mx5 () (_ BitVec 8) (ite (bvugt id5 mx4) id5 mx4))
(define-fun mx6 () (_ BitVec 8) (ite (bvugt id6 mx5) id6 mx5))
(define-fun mx7 () (_ BitVec 8) (ite (bvugt id7 mx6) id7 mx6))
(define-fun mx8 () (_ BitVec 8) (ite (bvugt id8 mx7) id8 mx7))
(define-fun mx9 () (_ BitVec 8) (ite (bvugt id9 mx8) id9 mx8))
(define-fun mx10 () (_ BitVec 8) (ite (bvugt id10 mx9) id10 mx9))
(define-fun mx11 () (_ BitVec 8) (ite (bvugt id11 mx10) id11 mx10))
(define-fun mx12 () (_ BitVec 8) (ite (bvugt id12 mx11) id12 mx11))
(define-fun mx13 () (_ BitVec 8) (ite (bvugt id13 mx12) id13 mx12))
(define-fun mx14 () (_ BitVec 8) (ite (bvugt id14 mx13) id14 mx13))
(define-fun mx15 () (_ BitVec 8) (ite (bvugt id15 mx14) id15 mx14))
(define-fun mx16 () (_ BitVec 8) (ite (bvugt id16 mx15) id16 mx15))
(define-fun mx17 () (_ BitVec 8) (ite (bvugt id17 mx16) id17 mx16))
(define-fun mx18 () (_ BitVec 8) (ite (bvugt id18 mx17) id18 mx17))
(define-fun mx19 () (_ BitVec 8) (ite (bvugt id19 mx18) id19 mx18))
(define-fun mx20 () (_ BitVec 8) (ite (bvugt id20 mx19) id20 mx19))
(define-fun mx21 () (_ BitVec 8) (ite (bvugt id21 mx20) id21 mx20))
(define-fun mx22 () (_ BitVec 8) (ite (bvugt id22 mx21) id22 mx21))
(define-fun mx23 () (_ BitVec 8) (ite (bvugt id23 mx22) id23 mx22))
(define-fun mx24 () (_ BitVec 8) (ite (bvugt id24 mx23) id24 mx23))
(define-fun mx25 () (_ BitVec 8) (ite (bvugt id25 mx24) id25 mx24))
(define-fun mx26 () (_ BitVec 8) (ite (bvugt id26 mx25) id26 mx25))
(define-fun mx27 () (_ BitVec 8) (ite (bvugt id27 mx26) id27 mx26))
(define-fun mx28 () (_ BitVec 8) (ite (bvugt id28 mx27) id28 mx27))
(define-fun mx29 () (_ BitVec 8) (ite (bvugt id29 mx28) id29 mx28))
(define-fun mx30 () (_ BitVec 8) (ite (bvugt id30 mx29) id30 mx29))
(define-fun mx31 () (_ BitVec 8) (ite (bvugt id31 mx30) id31 mx30))
(define-fun neon_dist () (_ BitVec 8) (ite (= mx31 (_ bv0 8)) (_ bv0 8) (bvsub (_ bv33 8) mx31)))
(define-fun ref_dist () (_ BitVec 8) (ite cov_ref31 (_ bv1 8) (ite cov_ref30 (_ bv2 8) (ite cov_ref29 (_ bv3 8) (ite cov_ref28 (_ bv4 8) (ite cov_ref27 (_ bv5 8) (ite cov_ref26 (_ bv6 8) (ite cov_ref25 (_ bv7 8) (ite cov_ref24 (_ bv8 8) (ite cov_ref23 (_ bv9 8) (ite cov_ref22 (_ bv10 8) (ite cov_ref21 (_ bv11 8) (ite cov_ref20 (_ bv12 8) (ite cov_ref19 (_ bv13 8) (ite cov_ref18 (_ bv14 8) (ite cov_ref17 (_ bv15 8) (ite cov_ref16 (_ bv16 8) (ite cov_ref15 (_ bv17 8) (ite cov_ref14 (_ bv18 8) (ite cov_ref13 (_ bv19 8) (ite cov_ref12 (_ bv20 8) (ite cov_ref11 (_ bv21 8) (ite cov_ref10 (_ bv22 8) (ite cov_ref9 (_ bv23 8) (ite cov_ref8 (_ bv24 8) (ite cov_ref7 (_ bv25 8) (ite cov_ref6 (_ bv26 8) (ite cov_ref5 (_ bv27 8) (ite cov_ref4 (_ bv28 8) (ite cov_ref3 (_ bv29 8) (ite cov_ref2 (_ bv30 8) (ite cov_ref1 (_ bv31 8) (ite cov_ref0 (_ bv32 8) (_ bv0 8))))))))))))))))))))))))))))))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= neon_dist ref_dist)))
(check-sat)
(exit)
