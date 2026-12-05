;; ==========================================================================
;; Theorem : undo_log_tag_packing_bijective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL UndoLog.Tag fields (kind: u2, layer: u1, previous: u2, live: u1) and target_layer: u1:
;;   1) 8-bit packed Tag fields have zero overlap and unpack identically (bijection);
;;   2) UndoLog.discardLayer clears `live` iff `tag.layer == target_layer` while preserving
;;      `kind`, `layer`, `previous`, and zero padding bits.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/undo_log.zig:230 (discardLayer)
;;   |     pub fn discardLayer(self: *UndoLog, layer: Layer) void {
;;   |         for (self.tags.items) |*tag| {
;;   |             if (tag.layer == layer) tag.live = false;
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const kind (_ BitVec 2))
(declare-const layer (_ BitVec 1))
(declare-const previous (_ BitVec 2))
(declare-const live (_ BitVec 1))
(declare-const target_layer (_ BitVec 1))
(define-fun packTag ((k (_ BitVec 2)) (l (_ BitVec 1)) (p (_ BitVec 2)) (lv (_ BitVec 1))) (_ BitVec 8)
  (concat #b00 lv p l k))
(define-fun tag () (_ BitVec 8) (packTag kind layer previous live))
(define-fun discarded () (_ BitVec 8)
  (ite (= ((_ extract 2 2) tag) target_layer)
    (packTag ((_ extract 1 0) tag) ((_ extract 2 2) tag) ((_ extract 4 3) tag) #b0)
    tag))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ extract 1 0) tag) kind)
     (= ((_ extract 2 2) tag) layer)
     (= ((_ extract 4 3) tag) previous)
     (= ((_ extract 5 5) tag) live)
     (= ((_ extract 7 6) tag) #b00)
     (= ((_ extract 1 0) discarded) kind)
     (= ((_ extract 2 2) discarded) layer)
     (= ((_ extract 4 3) discarded) previous)
     (= ((_ extract 7 6) discarded) #b00)
     (= ((_ extract 5 5) discarded) (ite (= layer target_layer) #b0 live)))))
(check-sat)
(exit)
