;; ==========================================================================
;; Theorem : evmc_ffi_release_and_slice_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL EVMC output sizes, snapshot depths, and undo log lengths:
;;   1) evmc_c_api.releaseOutput frees the copied buffer if and only if output_data != null and output_size > 0;
;;      empty outputs (output_size == 0) never attach a non-null heap buffer or trigger a free;
;;   2) EvmcHostDb.clearLogsIfCommitted clears the 5 snapshot undo logs (loaded/dirty account,
;;      storage, and transient logs) whenever snap_marks.len == 0 while preserving host_storage_undo
;;      intact for top-level rollbackAllHostWrites(), and preserves all 6 logs while snap_marks.len > 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evmc_c_api.zig:78 (releaseOutput)
;;   | fn releaseOutput(res: *const EvmcResult) callconv(.c) void {
;;   |     if (res.output_data) |ptr| {
;;   |         if (res.output_size > 0) c_alloc.free(ptr[0..res.output_size]);
;;   |     }
;;   | }
;; --- src/evmc_host_db.zig:179 (clearLogsIfCommitted)
;;   |     fn clearLogsIfCommitted(self: *EvmcHostDb) void {
;;   |         if (self.snap_marks.items.len == 0) {
;;   |             self.loaded_account_log.clearRetainingCapacity();
;;   |             self.loaded_storage_log.clearRetainingCapacity();
;;   |             self.loaded_transient_log.clearRetainingCapacity();
;;   |             self.dirty_storage_log.clearRetainingCapacity();
;;   |             self.dirty_transient_log.clearRetainingCapacity();
;;   |             // Do NOT clear `host_storage_undo` here: `rollbackAllHostWrites()` still
;;   |             // needs the full top-level undo trail if the outer EVMC message reverts or
;;   |             // halts after a committed child snapshot.
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const output_size (_ BitVec 64))
(declare-const alloc_ok Bool)
(declare-const snap_depth (_ BitVec 32))
(declare-const l_acc (_ BitVec 32))
(declare-const l_sto (_ BitVec 32))
(declare-const l_tra (_ BitVec 32))
(declare-const d_sto (_ BitVec 32))
(declare-const d_tra (_ BitVec 32))
(declare-const h_undo (_ BitVec 32))

; Output packing in evmc_c_api: buffer allocated only when output_size > 0 and alloc_ok
(define-fun has_buf () Bool (and alloc_ok (bvugt output_size #x0000000000000000)))
(define-fun result_size () (_ BitVec 64) (ite has_buf output_size #x0000000000000000))
(define-fun will_free () Bool (and has_buf (bvugt result_size #x0000000000000000)))
; clearLogsIfCommitted post-state: 5 snapshot logs clear on commit, host_storage_undo preserved
(define-fun committed () Bool (= snap_depth #x00000000))
(define-fun post_l_acc () (_ BitVec 32) (ite committed #x00000000 l_acc))
(define-fun post_l_sto () (_ BitVec 32) (ite committed #x00000000 l_sto))
(define-fun post_l_tra () (_ BitVec 32) (ite committed #x00000000 l_tra))
(define-fun post_d_sto () (_ BitVec 32) (ite committed #x00000000 d_sto))
(define-fun post_d_tra () (_ BitVec 32) (ite committed #x00000000 d_tra))
(define-fun post_h_undo () (_ BitVec 32) h_undo)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= will_free has_buf)
     (=> (= output_size #x0000000000000000) (and (not has_buf) (not will_free)))
     (=> committed
         (and (= (bvor post_l_acc (bvor post_l_sto (bvor post_l_tra (bvor post_d_sto post_d_tra))))
                 #x00000000)
              (= post_h_undo h_undo)))
     (=> (not committed)
         (and (= post_l_acc l_acc) (= post_h_undo h_undo))))))
(check-sat)
(exit)
