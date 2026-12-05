;; ==========================================================================
;; Theorem : memory_load_store_be_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words `val`:
;;   memory.storeWordBigEndian followed by memory.loadWordBigEndian (4x 64-bit bswap
;;   limb packing) is the exact identity on BitVec 256, and bswap64 is an involution.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/memory/memory.zig:39 (loadWordBigEndian)
;;   | pub inline fn loadWordBigEndian(bytes: *const [WORD_SIZE]u8) u256 {
;;   |     const limb3 = std.mem.bigToNative(u64, @bitCast(bytes[0..8].*));
;;   |     const limb2 = std.mem.bigToNative(u64, @bitCast(bytes[8..16].*));
;;   |     const limb1 = std.mem.bigToNative(u64, @bitCast(bytes[16..24].*));
;;   |     const limb0 = std.mem.bigToNative(u64, @bitCast(bytes[24..32].*));
;;   |     return (@as(u256, limb3) << 192) | (@as(u256, limb2) << 128) | (@as(u256, limb1) << 64) | @as(u256, limb0);
;;   | }
;; --- src/memory/memory.zig:49 (storeWordBigEndian)
;;   | pub inline fn storeWordBigEndian(bytes: *[WORD_SIZE]u8, value: u256) void {
;;   |     bytes[0..8].* = @bitCast(std.mem.nativeToBig(u64, @truncate(value >> 192)));
;;   |     bytes[8..16].* = @bitCast(std.mem.nativeToBig(u64, @truncate(value >> 128)));
;;   |     bytes[16..24].* = @bitCast(std.mem.nativeToBig(u64, @truncate(value >> 64)));
;;   |     bytes[24..32].* = @bitCast(std.mem.nativeToBig(u64, @truncate(value)));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const val Word)
(define-fun bswap64 ((x (_ BitVec 64))) (_ BitVec 64)
  (concat ((_ extract 7 0) x)
          ((_ extract 15 8) x)
          ((_ extract 23 16) x)
          ((_ extract 31 24) x)
          ((_ extract 39 32) x)
          ((_ extract 47 40) x)
          ((_ extract 55 48) x)
          ((_ extract 63 56) x)))
(define-fun b0 () (_ BitVec 64) (bswap64 ((_ extract 255 192) val)))
(define-fun b1 () (_ BitVec 64) (bswap64 ((_ extract 191 128) val)))
(define-fun b2 () (_ BitVec 64) (bswap64 ((_ extract 127 64) val)))
(define-fun b3 () (_ BitVec 64) (bswap64 ((_ extract 63 0) val)))
(define-fun loaded () Word
  (concat (bswap64 b0) (bswap64 b1) (bswap64 b2) (bswap64 b3)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= loaded val)))
(check-sat)
(exit)
