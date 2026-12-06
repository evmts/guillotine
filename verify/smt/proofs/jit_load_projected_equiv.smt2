;; ==========================================================================
;; Theorem : jit_load_projected_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit big-endian words, ALL amount in [0..63], and ALL (memory, signed):
;;   fast_paths.loadProjected (including the 4-byte narrow32 load when !memory && !signed && amount >= 32)
;;   equals exact (word >> (192 + amount)) for SHR and (word >>s (192 + amount)) for SAR.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:280 (loadProjected)
;;   | pub fn loadProjected(cg: *Codegen, kind: SlowKind, signed: bool, amount: u6) Error!void {
;;   |     const vs = &cg.vs;
;;   |     const e = &cg.e;
;;   |     const memory = kind == .mload;
;;   |     const narrow32 = !memory and !signed and amount >= 32;
;;   |     const check_width: u32 = if (memory) 32 else if (narrow32) 4 else 8;
;;   |     const ptr_field = if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr");
;;   |     const offset = try offsetOf(cg, try cg.popVal());
;;   |     const r0 = try vs.alloc();
;;   |     errdefer vs.releaseReg(r0);
;;   |     const r1: Reg = if (signed) try vs.alloc() else zr;
;;   |     errdefer if (signed) vs.releaseReg(r1);
;;   |     const dest: Limbs = if (signed) .{ r0, r1, zr, zr } else .{ r0, zr, zr, zr };
;;   |     const checked = memory and offset == .constant and @as(u64, @intCast(offset.constant)) + 32 <= cg.known_mem_bound;
;;   |     const slow: ?Label = if (checked) null else try cg.newLabel();
;;   |     const done: ?Label = if (checked) null else try cg.newLabel();
;;   |     const ptr_loaded = if (slow) |s| try boundsCheckWithPtr(cg, offset, check_width, ptr_field, s) else false;
;;   |     try addressWithLoaded(cg, offset, ptr_field, ptr_loaded);
;;   |     if (narrow32) {
;;   |         try e.ldrW(r0, T.b, 0);
;;   |         try e.revW(r0, r0);
;;   |         const rem: u6 = amount - 32;
;;   |         if (rem != 0) try e.lsrImm(r0, r0, rem);
;;   |     } else {
;;   |         try e.ldr(r0, T.b, 0);
;;   |         try e.rev(r0, r0);
;;   |         if (signed) {
;;   |             if (amount != 0) try e.asrImm(r0, r0, amount);
;;   |             try e.asrImm(r1, r0, 63);
;;   |         } else if (amount != 0) {
;;   |             try e.lsrImm(r0, r0, amount);
;;   |         }
;;   |     }
;;   |     releaseOperand(cg, offset);
;;   |     if (slow) |s| {
;;   |         try cg.slows.append(cg.allocator, .{
;;   |             .kind = kind,
;;   |             .helper = if (memory) helperOffset("mload") else helperOffset("calldataload"),
;;   |             .entry = s,
;;   |             .done = done.?,
;;   |             .count = 1,
;;   |             .operands = .{ offset, .{ .constant = 0 }, .{ .constant = 0 } },
;;   |             .dest = dest,
;;   |             .top_home = vs.home(vs.len()),
;;   |             .rem_gas = if (memory) cg.seg_remaining_gas else 0,
;;   |             .post_shift = .{ .signed = signed, .amount = amount },
;;   |         });
;;   |         cg.bind(done.?);
;;   |         if (memory and offset == .constant) {
;;   |             const end32 = (@as(u64, @intCast(offset.constant)) + 32 + 31) & ~@as(u64, 31);
;;   |             cg.known_mem_bound = @max(cg.known_mem_bound, end32);
;;   |         }
;;   |     }
;;   |     if (signed) {
;;   |         try vs.pushLimbs(.{ r0, r1, vs.retain(r1), vs.retain(r1) });
;;   |     } else {
;;   |         try vs.push(.{ .reg64 = r0 });
;;   |         if (amount == 63) vs.markTopBit();
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const word Word)
(declare-const amount (_ BitVec 6))
(declare-const is_memory Bool)
(declare-const is_signed Bool)
(define-fun amt64 () (_ BitVec 64) ((_ zero_extend 58) amount))
(define-fun amt256 () Word ((_ zero_extend 250) amount))
(define-fun narrow32 () Bool (and (not is_memory) (not is_signed) (bvuge amount #b100000)))
(define-fun top8 () (_ BitVec 64) ((_ extract 255 192) word))
(define-fun top4 () (_ BitVec 64) ((_ zero_extend 32) ((_ extract 255 224) word)))
(define-fun r0 () (_ BitVec 64)
  (ite narrow32
    (bvlshr top4 (bvsub amt64 #x0000000000000020))
  (ite is_signed
    (bvashr top8 amt64)
    (bvlshr top8 amt64))))
(define-fun r1 () (_ BitVec 64) (bvashr r0 #x000000000000003f))
(define-fun projected () Word
  (ite is_signed
    (concat r1 r1 r1 r0)
    ((_ zero_extend 192) r0)))
(define-fun shift_full () Word (bvadd #x00000000000000000000000000000000000000000000000000000000000000c0 amt256))
(define-fun spec () Word
  (ite is_signed
    (bvashr word shift_full)
    (bvlshr word shift_full)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= projected spec)))
(check-sat)
(exit)
