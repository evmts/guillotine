;; ==========================================================================
;; Theorem : tier3_proven_mph_tag_soundness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL valid EVM bytecode PCs `pc < table_len <= 0xFFFE`, dense indices
;;   `idx < 64`, and member PCs `member_pc < table_len` in `src/jit/tier3/emit_ops.zig:findProvenHash`:
;;   1) an empty table slot (`mph_empty_sentinel = 0x0000_FFFF`) NEVER passes `(entry & 0xFFFF) == pc`;
;;   2) a populated slot `entry = (idx << 16) | member_pc` passes `(entry & 0xFFFF) == pc`
;;      iff `member_pc == pc`, in which case `(entry >> 16) == idx < 64` (exact bijection,
;;      guaranteeing the dense switch default `cases[K-1]` is never reached by an invalid PC).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/tier3/emit_ops.zig:366 (findProvenHash)
;;   | fn findProvenHash(blocks: []const analysis.Block, cases: []const u32, table_len: usize) ?ProvenHash {
;;   |     if (cases.len < 5 or cases.len > 64 or table_len > 0xFFFE) return null;
;;   |     var size: u16 = 8;
;;   |     while (size < cases.len) size <<= 1;
;;   |     while (size <= 1024) : (size <<= 1) {
;;   |         const shift: u5 = @intCast(32 - @as(u6, @ctz(size)));
;;   |         for (0..64) |attempt| {
;;   |             const mult: u32 = (0x9E37_79B1 +% @as(u32, @intCast(attempt)) *% 0x85EB_CA77) | 1;
;;   |             var used: [1024]bool = @splat(false);
;;   |             var collision = false;
;;   |             for (cases) |to| {
;;   |                 const pc: u32 = blocks[to].start_pc;
;;   |                 const slot: usize = (pc *% mult) >> shift;
;;   |                 if (used[slot]) {
;;   |                     collision = true;
;;   |                     break;
;;   |                 }
;;   |                 used[slot] = true;
;;   |             }
;;   |             if (collision) continue;
;;   |             var out = ProvenHash{ .mult = mult, .shift = shift, .size = size, .table = @splat(mph_empty_sentinel) };
;;   |             for (cases, 0..) |to, idx| {
;;   |                 const pc: u32 = blocks[to].start_pc;
;;   |                 const slot: usize = (pc *% mult) >> shift;
;;   |                 out.table[slot] = (@as(u32, @intCast(idx)) << 16) | pc;
;;   |             }
;;   |             return out;
;;   |         }
;;   |     }
;;   |     return null;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const pc (_ BitVec 32))
(declare-const member_pc (_ BitVec 32))
(declare-const idx (_ BitVec 32))
(define-fun sentinel () (_ BitVec 32) #x0000ffff)
(define-fun packed () (_ BitVec 32) (bvor (bvshl idx #x00000010) member_pc))
(define-fun sentinel_tag () (_ BitVec 32) (bvand sentinel #x0000ffff))
(define-fun packed_tag () (_ BitVec 32) (bvand packed #x0000ffff))
(define-fun unpacked_idx () (_ BitVec 32) (bvlshr packed #x00000010))

;; ---- Hypotheses
; pc <= 0xFFFE
(assert (bvule pc #x0000fffe))
; member_pc <= 0xFFFE
(assert (bvule member_pc #x0000fffe))
; idx < 64
(assert (bvult idx #x00000040))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (not (= sentinel_tag pc))
     (= (= packed_tag pc) (= member_pc pc))
     (= unpacked_idx idx))))
(check-sat)
(exit)
