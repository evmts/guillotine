;; ==========================================================================
;; Theorem : x86_64_jit_byte_op_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (idx, val):
;;   x86_64_lower.byteOp's little-endian limb extraction `le_byte = 31 - idx`, `w = le_byte / 8`,
;;   `sh = (le_byte % 8) * 8`, `(limb[w] >> sh) & 0xff` (with 0 for idx >= 32) is bit-exact
;;   equivalent to the Yellow Paper big-endian BYTE(idx, val) specification.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_lower.zig:2961 (byteOp)
;;   | pub fn byteOp(cg: *Codegen, instr: Instr) Error!void {
;;   |     _ = instr;
;;   |     const st = &cg.st;
;;   |     const e = &cg.e;
;;   |     if (try foldTop(st, 0x1A)) return;
;;   |     if (try st.known(0)) |idx| {
;;   |         if (idx >= 32) {
;;   |             try st.drop(2);
;;   |             return st.pushConst(0);
;;   |         }
;;   |         const top = try st.popRaw();
;;   |         const val = try st.popRaw();
;;   |         const le_byte: usize = @intCast(31 - idx);
;;   |         const r = try st.allocRegAvoiding(if (val == .mem) val.mem else null, null);
;;   |         switch (val) {
;;   |             .mem => |src| try e.loadByteZero(r, R.sp, src + @as(i32, @intCast(le_byte))),
;;   |             .reg64, .reg256 => {
;;   |                 const w = le_byte / 8;
;;   |                 const sh: u6 = @intCast((le_byte % 8) * 8);
;;   |                 try loadLimb(e, r, val, w);
;;   |                 if (sh != 0) try e.shrImm(r, sh);
;;   |                 try e.aluRI(.@"and", r, 0xff);
;;   |             },
;;   |             .constant => |v| {
;;   |                 const shift: u8 = @intCast(le_byte * 8);
;;   |                 try e.movImm(r, @as(u8, @truncate(v >> shift)));
;;   |             },
;;   |         }
;;   |         st.releaseSlot(top);
;;   |         st.releaseSlot(val);
;;   |         return st.pushSlotOwned(.{ .reg64 = r });
;;   |     }
;;   |     if (st.slots.items.len >= 2 and st.slots.items[st.slots.items.len - 2] == .reg64) {
;;   |         return byteReg64Dyn(st, e);
;;   |     }
;;   |     // Inline dynamic BYTE: zero C helper call, stays in .reg64.
;;   |     const src = try st.materializeToMem(1);
;;   |     const top = try st.popRaw();
;;   |     const val = try st.popRaw();
;;   |     const r = try st.allocRegAvoiding(src, null);
;;   |     const done = try cg.newLabel();
;;   |     try e.movImm(r, 0);
;;   |     if (!top.isNarrow()) {
;;   |         try loadLimb(e, .rax, top, 1);
;;   |         try aluLimb(e, .@"or", .rax, top, 2);
;;   |         try aluLimb(e, .@"or", .rax, top, 3);
;;   |         try cg.jcc(.ne, done);
;;   |     }
;;   |     try loadLimb(e, .rcx, top, 0);
;;   |     try e.aluRI(.cmp, .rcx, 32);
;;   |     try cg.jcc(.ae, done);
;;   |     try e.movImm(.rax, 31);
;;   |     try e.aluRR(.sub, .rax, .rcx);
;;   |     try e.lea(.rdx, R.sp, src);
;;   |     try e.aluRR(.add, .rax, .rdx);
;;   |     try e.loadByteZero(r, .rax, 0);
;;   |     cg.bind(done);
;;   |     st.releaseSlot(top);
;;   |     st.releaseSlot(val);
;;   |     return st.pushSlotOwned(.{ .reg64 = r });
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const idx Word)
(declare-const val Word)
(define-fun thirty_two () Word #x0000000000000000000000000000000000000000000000000000000000000020)
(define-fun thirty_one () Word #x000000000000000000000000000000000000000000000000000000000000001f)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun ff256 () Word #x00000000000000000000000000000000000000000000000000000000000000ff)
; Yellow Paper reference: (val >> (8 * (31 - idx))) & 0xff if idx < 32 else 0
(define-fun byte_ref () Word
  (ite (bvult idx thirty_two)
    (bvand (bvlshr val (bvmul (bvsub thirty_one idx) #x0000000000000000000000000000000000000000000000000000000000000008)) ff256)
    zero256))
; x86_64_lower.zig byteOp limb model
(define-fun l0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun l1 () (_ BitVec 64) ((_ extract 127 64) val))
(define-fun l2 () (_ BitVec 64) ((_ extract 191 128) val))
(define-fun l3 () (_ BitVec 64) ((_ extract 255 192) val))
(define-fun idx_hi_zero () Bool (= (bvor ((_ extract 127 64) idx) (bvor ((_ extract 191 128) idx) ((_ extract 255 192) idx))) #x0000000000000000))
(define-fun idx_lo () (_ BitVec 64) ((_ extract 63 0) idx))
(define-fun in_range () Bool (and idx_hi_zero (bvult idx_lo #x0000000000000020)))
(define-fun le_byte () (_ BitVec 64) (bvsub #x000000000000001f idx_lo))
(define-fun w () (_ BitVec 64) (bvlshr le_byte #x0000000000000003))
(define-fun sh () (_ BitVec 64) (bvshl (bvand le_byte #x0000000000000007) #x0000000000000003))
(define-fun limb () (_ BitVec 64)
  (ite (= w #x0000000000000000) l0
  (ite (= w #x0000000000000001) l1
  (ite (= w #x0000000000000002) l2 l3))))
(define-fun byte_jit () Word
  (ite in_range
    ((_ zero_extend 192) (bvand (bvlshr limb sh) #x00000000000000ff))
    zero256))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= byte_jit byte_ref)))
(check-sat)
(exit)
