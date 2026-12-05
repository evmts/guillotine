;; ==========================================================================
;; Theorem : state_root_rlp_header_and_hex_prefix
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) state_root.rlpAppendHeader produces canonical minimal big-endian length
;;      encoding with header byte in [short_base, short_base+55] for len < 56 and strictly
;;      disjoint [short_base+56, short_base+63] for len >= 56 without u8 overflow (for both
;;      string 0x80 and list 0xc0 bases).
;;   2) state_root.hexPrefix for any nibble slice 0 <= from <= to <= 64 and leaf flag
;;      produces output length in [1..33] and encodes (leaf, odd) bijectively in the flag nibble.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/state_root.zig:45 (rlpAppendHeader)
;;   | fn rlpAppendHeader(a: Allocator, out: *std.ArrayList(u8), short_base: u8, len: usize) Allocator.Error!void {
;;   |     if (len < 56) {
;;   |         try out.append(a, short_base + @as(u8, @intCast(len)));
;;   |         return;
;;   |     }
;;   |     var be: [8]u8 = undefined;
;;   |     std.mem.writeInt(u64, &be, len, .big);
;;   |     const digits = std.mem.trimStart(u8, &be, &[_]u8{0});
;;   |     try out.append(a, short_base + 55 + @as(u8, @intCast(digits.len)));
;;   |     try out.appendSlice(a, digits);
;;   | }
;; --- src/storage/state_root.zig:85 (hexPrefix)
;;   | fn hexPrefix(a: Allocator, key: *const [32]u8, from: usize, to: usize, leaf: bool) Allocator.Error![]u8 {
;;   |     const count = to - from;
;;   |     const out = try a.alloc(u8, count / 2 + 1);
;;   |     const flag: u8 = if (leaf) 2 else 0;
;;   |     var index = from;
;;   |     if (count % 2 == 1) {
;;   |         out[0] = ((flag | 1) << 4) | nibbleAt(key, index);
;;   |         index += 1;
;;   |     } else {
;;   |         out[0] = flag << 4;
;;   |     }
;;   |     var position: usize = 1;
;;   |     while (index < to) : (index += 2) {
;;   |         out[position] = (nibbleAt(key, index) << 4) | nibbleAt(key, index + 1);
;;   |         position += 1;
;;   |     }
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const short_base (_ BitVec 8))
(declare-const len (_ BitVec 64))
(define-fun digits_len () (_ BitVec 8)
  (ite (bvugt len #x00ffffffffffffff) #x08
  (ite (bvugt len #x0000ffffffffffff) #x07
  (ite (bvugt len #x000000ffffffffff) #x06
  (ite (bvugt len #x00000000ffffffff) #x05
  (ite (bvugt len #x0000000000ffffff) #x04
  (ite (bvugt len #x000000000000ffff) #x03
  (ite (bvugt len #x00000000000000ff) #x02 #x01))))))))
(define-fun header_byte () (_ BitVec 8)
  (ite (bvult len #x0000000000000038)
    (bvadd short_base ((_ extract 7 0) len))
    (bvadd (bvadd short_base #x37) digits_len)))
(define-fun header_u16 () (_ BitVec 16)
  (ite (bvult len #x0000000000000038)
    (bvadd ((_ zero_extend 8) short_base) ((_ zero_extend 8) ((_ extract 7 0) len)))
    (bvadd (bvadd ((_ zero_extend 8) short_base) #x0037) ((_ zero_extend 8) digits_len))))

; hexPrefix
(declare-const from_nib (_ BitVec 7))
(declare-const to_nib (_ BitVec 7))
(declare-const is_leaf Bool)
(define-fun count () (_ BitVec 7) (bvsub to_nib from_nib))
(define-fun out_len () (_ BitVec 7) (bvadd (bvlshr count #b0000001) #b0000001))
(define-fun is_odd () Bool (= ((_ extract 0 0) count) #b1))
(define-fun flag () (_ BitVec 4) (ite is_leaf #x2 #x0))
(define-fun first_nibble () (_ BitVec 4) (ite is_odd (bvor flag #x1) flag))

;; ---- Hypotheses
; short_base is RLP string (0x80) or list (0xc0)
(assert (or (= short_base #x80) (= short_base #xc0)))
; valid 64-nibble key slice 0 <= from <= to <= 64
(assert (and (bvule from_nib to_nib) (bvule to_nib #b1000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 8) header_byte) header_u16)
     (=> (bvult len #x0000000000000038)
         (and (bvuge header_byte short_base)
              (bvule header_byte (bvadd short_base #x37))))
     (=> (bvuge len #x0000000000000038)
         (and (bvuge digits_len #x01) (bvule digits_len #x08)
              (bvuge header_byte (bvadd short_base #x38))
              (bvule header_byte (bvadd short_base #x3f))))
     (bvuge out_len #b0000001)
     (bvule out_len #b0100001)
     (bvule first_nibble #x3)
     (= (not (= (bvand first_nibble #x2) #x0)) is_leaf)
     (= (not (= (bvand first_nibble #x1) #x0)) is_odd))))
(check-sat)
(exit)
