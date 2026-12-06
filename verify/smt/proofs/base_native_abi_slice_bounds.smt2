;; ==========================================================================
;; Theorem : base_native_abi_slice_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `head_word`, `len_word`, 64-bit `data_len`, and `element_size in {1, 32}`:
;;   In `abi.asOffset` and `abi.decodeDynamic`, when `asOffset` accepts both words (upper 192 bits zero),
;;   `offset <= data_len`, `data_len - offset >= 32`, and `length <= (data_len - (offset + 32)) / element_size`:
;;   neither `offset + 32`, `length * element_size`, nor `offset + 32 + length * element_size` overflows `u64`,
;;   and `offset <= offset + 32 <= offset + 32 + length * element_size <= data_len`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/abi.zig:224 (asOffset)
;;   | fn asOffset(word: *const [32]u8) ?u64 {
;;   |     for (word[0..24]) |byte| {
;;   |         if (byte != 0) return null;
;;   |     }
;;   |     return std.mem.readInt(u64, word[24..32], .big);
;;   | }
;; --- src/layer2/base/native/abi.zig:270 (decodeDynamic)
;;   | fn decodeDynamic(
;;   |     data: []const u8,
;;   |     head: *const [32]u8,
;;   |     comptime element_size: u8,
;;   |     failure: *DecodeFailure,
;;   | ) ?[]const u8 {
;;   |     const offset = asOffset(head) orelse {
;;   |         failure.* = .{ .offset = head.* };
;;   |         return null;
;;   |     };
;;   |     if (offset > data.len or data.len - offset < 32) {
;;   |         failure.* = .overrun;
;;   |         return null;
;;   |     }
;;   |     const length_word = data[@intCast(offset)..][0..32];
;;   |     const length = asOffset(length_word) orelse {
;;   |         failure.* = .{ .offset = length_word.* };
;;   |         return null;
;;   |     };
;;   |     const elements = data[@intCast(offset + 32)..];
;;   |     if (length > elements.len / element_size) {
;;   |         failure.* = .overrun;
;;   |         return null;
;;   |     }
;;   |     return elements[0..@intCast(length * element_size)];
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const head_word Word)
(declare-const len_word Word)
(declare-const data_len (_ BitVec 64))
(declare-const is_word_array Bool)
(define-fun offset () (_ BitVec 64) ((_ extract 63 0) head_word))
(define-fun length () (_ BitVec 64) ((_ extract 63 0) len_word))
(define-fun header_end () (_ BitVec 64) (bvadd offset #x0000000000000020))
(define-fun elements_len () (_ BitVec 64) (bvsub data_len header_end))
(define-fun max_elems () (_ BitVec 64)
  (ite is_word_array (bvlshr elements_len #x0000000000000005) elements_len))
(define-fun byte_len () (_ BitVec 64)
  (ite is_word_array (bvshl length #x0000000000000005) length))
(define-fun slice_end () (_ BitVec 64) (bvadd header_end byte_len))

;; ---- Hypotheses
; asOffset(head_word) succeeds
(assert (= ((_ extract 255 64) head_word) (_ bv0 192)))
; asOffset(len_word) succeeds
(assert (= ((_ extract 255 64) len_word) (_ bv0 192)))
; offset <= data_len and data_len - offset >= 32
(assert (and (bvule offset data_len) (bvuge (bvsub data_len offset) #x0000000000000020)))
; length <= elements_len / element_size
(assert (bvule length max_elems))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= ((_ zero_extend 192) offset) head_word)
  (= ((_ zero_extend 192) length) len_word)
  (bvuge header_end offset)
  (bvule header_end data_len)
  (=> is_word_array (= (bvlshr byte_len #x0000000000000005) length))
  (=> (not is_word_array) (= byte_len length))
  (bvule byte_len elements_len)
  (bvuge slice_end header_end)
  (bvule slice_end data_len)
  (bvule offset slice_end))))
(check-sat)
(exit)
