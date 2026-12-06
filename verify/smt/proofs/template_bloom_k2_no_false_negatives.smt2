;; ==========================================================================
;; Theorem : template_bloom_k2_no_false_negatives
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit tags `tag` and prior Bloom word states `prev_word` in
;;   `src/jit/template.zig:bloomBit` / `mayHaveAlias`:
;;   1) `word < 256` (strictly in bounds for `alias_bloom`);
;;   2) `b1 != b2` (every tag sets 2 distinct bits in its word, zero self-collisions);
;;   3) after `word' = prev_word | mask`, `(word' & mask) == mask` always holds (zero false negatives).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/template.zig:456 (bloomBit)
;;   |     inline fn bloomBit(tag: u64) struct { word: usize, mask: u64 }
;; --- src/jit/template.zig:466 (mayHaveAlias)
;;   |     pub inline fn mayHaveAlias(self: *const TemplateStore, tag: u64) bool {
;;   |         if (self.alias_count == 0) return false;
;;   |         const b = bloomBit(tag);
;;   |         return (self.alias_bloom[b.word] & b.mask) == b.mask;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const tag (_ BitVec 64))
(declare-const prev_word (_ BitVec 64))
(define-fun mixed () (_ BitVec 64) (bvxor tag (bvlshr tag #x0000000000000010)))
(define-fun word_idx () (_ BitVec 64) (bvand (bvlshr mixed #x0000000000000006) #x00000000000000ff))
(define-fun b1 () (_ BitVec 64) (bvand mixed #x000000000000003f))
(define-fun delta_raw () (_ BitVec 64)
  (bvand (bvxor (bvlshr tag #x0000000000000016) (bvlshr tag #x0000000000000026)) #x000000000000003f))
(define-fun delta () (_ BitVec 64) (bvor delta_raw #x0000000000000001))
(define-fun b2 () (_ BitVec 64) (bvxor b1 delta))
(define-fun mask () (_ BitVec 64) (bvor (bvshl #x0000000000000001 b1) (bvshl #x0000000000000001 b2)))
(define-fun next_word () (_ BitVec 64) (bvor prev_word mask))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult word_idx #x0000000000000100)
     (not (= b1 b2))
     (= (bvand next_word mask) mask))))
(check-sat)
(exit)
