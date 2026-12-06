;; ==========================================================================
;; Theorem : jit_arm64_mul_ccmp_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit operands `a = (a0..a3)` and `b = (b0..b3)` in
;;   `src/jit/ops.zig:emitBinary`, the single-branch `cmp`/`ccmp` chain accepts the signed-i64
;;   fast path iff both `a` and `b` are exact sign-extensions of their low 64-bit limbs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/ops.zig:104 (emitBinary)
;;   | pub fn emitBinary(cg: *Codegen, instr: Instr) Error!void {
;;   |     const vs = &cg.vs;
;;   |     const ae = vs.popEntry() orelse return error.UnsupportedOpcode;
;;   |     const be = vs.popEntry() orelse return error.UnsupportedOpcode;
;;   |     const a = ae.val;
;;   |     const b_val = be.val;
;;   |     if (a == .const_u256 and b_val == .const_u256) {
;;   |         const folded = lower.fold(instr.op, a.const_u256, b_val.const_u256) orelse return error.UnsupportedOpcode;
;;   |         return vs.pushConst(folded);
;;   |     }
;;   |     // One constant operand: algebraic identities, AND masks, MUL by 2^n, small ADD/SUB.
;;   |     if (a == .const_u256 or b_val == .const_u256) {
;;   |         const constant = if (a == .const_u256) a.const_u256 else b_val.const_u256;
;;   |         const other = if (a == .const_u256) b_val else a;
;;   |         const other_bit = if (a == .const_u256) be.is_bit else ae.is_bit;
;;   |         const subtrahend = instr.kind == .sub and b_val == .const_u256;
;;   |         if (constant == 0) switch (instr.kind) {
;;   |             .add, .or_, .xor => {
;;   |                 try vs.push(other);
;;   |                 if (other_bit) vs.markTopBit();
;;   |                 return;
;;   |             },
;;   |             .sub => if (subtrahend) {
;;   |                 try vs.push(other);
;;   |                 if (other_bit) vs.markTopBit();
;;   |                 return;
;;   |             },
;;   |             .mul, .and_ => {
;;   |                 vs.releaseVal(other);
;;   |                 return vs.pushConst(0);
;;   |             },
;;   |             else => {},
;;   |         };
;;   |         if (constant == std.math.maxInt(u256)) switch (instr.kind) {
;;   |             .and_ => {
;;   |                 try vs.push(other);
;;   |                 if (other_bit) vs.markTopBit();
;;   |                 return;
;;   |             },
;;   |             .or_ => {
;;   |                 vs.releaseVal(other);
;;   |                 return vs.pushConst(std.math.maxInt(u256));
;;   |             },
;;   |             else => {},
;;   |         };
;;   |         if (instr.kind == .and_) {
;;   |             const limbs = try vs.toRegs(other);
;;   |             const out = try lower.andConst(vs, limbs, constant);
;;   |             vs.release(limbs);
;;   |             try vs.pushLimbs(out);
;;   |             if (constant == 1) vs.markTopBit();
;;   |             return;
;;   |         }
;;   |         if (instr.kind == .or_ or instr.kind == .xor) {
;;   |             const limbs = try vs.toRegs(other);
;;   |             const out = try arm64_fast.orXorConst(vs, instr.kind, limbs, constant);
;;   |             vs.release(limbs);
;;   |             return vs.pushLimbs(out);
;;   |         }
;;   |         if (instr.kind == .mul) {
;;   |             if (constant == 1) {
;;   |                 try vs.push(other);
;;   |                 if (other_bit) vs.markTopBit();
;;   |                 return;
;;   |             }
;;   |             if (powerOfTwo(constant)) |shift| {
;;   |                 const limbs = try vs.toRegs(other);
;;   |                 const out = try lower.shlConst(vs, limbs, shift);
;;   |                 vs.release(limbs);
;;   |                 return vs.pushLimbs(out);
;;   |             }
;;   |         }
;;   |         // x + c, c + x and x - c for any AArch64 add/sub immediate (12-bit or shifted 12-bit).
;;   |         const is_add_sub_imm = constant != 0 and
;;   |             (constant <= lower.max_small or (constant <= 0xFFF000 and (constant & 0xFFF) == 0));
;;   |         if ((instr.kind == .add or subtrahend) and is_add_sub_imm) {
;;   |             const limbs = try vs.toRegs(other);
;;   |             if (limbs[0] != vstack.zr) {
;;   |                 const small: u32 = @intCast(constant);
;;   |                 const out = try if (subtrahend) lower.subSmall(vs, limbs, small) else lower.addSmall(vs, limbs, small);
;;   |                 vs.release(limbs);
;;   |                 return vs.pushLimbs(out);
;;   |             }
;;   |             // A zero low limb leaves nothing for the immediate to add to.
;;   |             const la = try vs.toRegs(.{ .const_u256 = constant });
;;   |             const out = if (subtrahend) try lower.sub(vs, limbs, la) else try lower.add(vs, limbs, la);
;;   |             vs.release(limbs);
;;   |             vs.release(la);
;;   |             return vs.pushLimbs(out);
;;   |         }
;;   |     }
;;   |     if (sameVal(a, b_val)) switch (instr.kind) {
;;   |         .sub, .xor => {
;;   |             vs.releaseVal(a);
;;   |             vs.releaseVal(b_val);
;;   |             return vs.pushConst(0);
;;   |         },
;;   |         .and_, .or_ => {
;;   |             vs.releaseVal(b_val);
;;   |             try vs.push(a);
;;   |             if (ae.is_bit) vs.markTopBit();
;;   |             return;
;;   |         },
;;   |         else => {},
;;   |     };
;;   |     if (instr.kind == .mul and (ae.is_bit or be.is_bit)) {
;;   |         try emitMulByBit(cg, if (ae.is_bit) a else b_val, if (ae.is_bit) b_val else a);
;;   |         if (ae.is_bit and be.is_bit) vs.markTopBit();
;;   |         return;
;;   |     }
;;   |     const la = try vs.toRegs(a);
;;   |     const lb = try vs.toRegs(b_val);
;;   |     if (instr.kind == .mul and la[1] != vstack.zr and la[2] != vstack.zr and la[3] != vstack.zr and
;;   |         lb[1] != vstack.zr and lb[2] != vstack.zr and lb[3] != vstack.zr)
;;   |     {
;;   |         const out = try vs.alloc4();
;;   |         const slow = try cg.newLabel();
;;   |         const done = try cg.newLabel();
;;   |         // Signed 64x64 -> 128 sign-extended fast path: exact for every
;;   |         // (a, b) in [INT64_MIN, INT64_MAX]^2 (covers both signed fixed-point
;;   |         // weights and unsigned values < 2^63 in one 4-instruction path).
;;   |         // Chaining both operands through `ccmp` collapses two conditional
;;   |         // branches into one BTB/predictor entry (`asrImm` preserves NZCV).
;;   |         try cg.e.asrImm(vstack.T.a, la[0], 63);
;;   |         try cg.e.cmp(la[1], vstack.T.a);
;;   |         if (la[2] != la[1]) try cg.e.ccmp(la[2], vstack.T.a, 0, .eq);
;;   |         if (la[3] != la[1]) try cg.e.ccmp(la[3], vstack.T.a, 0, .eq);
;;   |         try cg.e.asrImm(vstack.T.b, lb[0], 63);
;;   |         try cg.e.ccmp(lb[1], vstack.T.b, 0, .eq);
;;   |         if (lb[2] != lb[1]) try cg.e.ccmp(lb[2], vstack.T.b, 0, .eq);
;;   |         if (lb[3] != lb[1]) try cg.e.ccmp(lb[3], vstack.T.b, 0, .eq);
;;   |         try cg.bcond(.ne, slow);
;;   |         try cg.e.mul(out[0], la[0], lb[0]);
;;   |         try cg.e.smulh(out[1], la[0], lb[0]);
;;   |         try cg.e.asrImm(out[2], out[1], 63);
;;   |         try cg.e.mov(out[3], out[2]);
;;   |         cg.bind(done);
;;   |         try cg.mul_slows.append(cg.allocator, .{ .entry = slow, .done = done, .a = la, .b = lb, .out = out });
;;   |         vs.release(la);
;;   |         vs.release(lb);
;;   |         return vs.pushLimbs(out);
;;   |     }
;;   |     const out = switch (instr.kind) {
;;   |         .add => try lower.add(vs, la, lb),
;;   |         .sub => try lower.sub(vs, la, lb),
;;   |         .mul => try lower.mul(vs, la, lb),
;;   |         else => try lower.logic(vs, instr.kind, la, lb),
;;   |     };
;;   |     vs.release(la);
;;   |     vs.release(lb);
;;   |     try vs.pushLimbs(out);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(declare-const b1 (_ BitVec 64))
(declare-const b2 (_ BitVec 64))
(declare-const b3 (_ BitVec 64))
(define-fun sa () (_ BitVec 64) (bvashr a0 #x000000000000003f))
(define-fun sb () (_ BitVec 64) (bvashr b0 #x000000000000003f))
(define-fun z1 () Bool (= a1 sa))
(define-fun z2 () Bool (ite z1 (= a2 sa) false))
(define-fun z3 () Bool (ite z2 (= a3 sa) false))
(define-fun z4 () Bool (ite z3 (= b1 sb) false))
(define-fun z5 () Bool (ite z4 (= b2 sb) false))
(define-fun z6 () Bool (ite z5 (= b3 sb) false))
(define-fun a256 () (_ BitVec 256) (concat a3 a2 a1 a0))
(define-fun b256 () (_ BitVec 256) (concat b3 b2 b1 b0))
(define-fun ref_ok () Bool
  (and (= a256 ((_ sign_extend 192) a0))
       (= b256 ((_ sign_extend 192) b0))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= z6 ref_ok)))
(check-sat)
(exit)
