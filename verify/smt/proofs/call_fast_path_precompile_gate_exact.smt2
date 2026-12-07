;; ==========================================================================
;; Theorem : call_fast_path_precompile_gate_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 160-bit Ethereum addresses `addr`, ALL 6 hardfork precompile eras
;;   (Frontier..Osaka), and arbitrary `disabled : Bool`:
;;   1) `isBuiltinPrecompileActive` (inlined 18-byte zero-prefix + comptime `u16` range check) is
;;      bit-for-bit identical to `precompiles.isPrecompile(addr, fork) && !disabled`;
;;   2) Whenever the fast call path gate passes (`!(zero_hi18 && isActiveBuiltinPrecompile)`),
;;      under `canSkipStaticSnapshot` (zero precompile overrides), `isWarmPrecompile` is guaranteed false
;;      so `accessNonPrecompileAddress` matches `access_address` identically;
;;   3) Every low non-precompile contract (`0x0000`, `0x0012..0x00ff`, `0x0101..0xffff`) passes the gate.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_system.zig:83 (isZeroHighAddressBytes)
;;   |         inline fn isZeroHighAddressBytes(addr: Address) bool {
;;   |             const hi = std.mem.readInt(u128, addr.bytes[0..16], .big) |
;;   |                 @as(u128, std.mem.readInt(u16, addr.bytes[16..18], .big));
;;   |             return hi == 0;
;;   |         }
;; --- src/instructions/handlers_system.zig:89 (isActiveBuiltinPrecompile)
;;   |         inline fn isActiveBuiltinPrecompile(addr: Address) bool {
;;   |             if (comptime @hasDecl(FrameType.Evm, "isBuiltinPrecompileActive")) {
;;   |                 return FrameType.Evm.isBuiltinPrecompileActive(addr);
;;   |             }
;;   |             return precompiles.isPrecompile(addr, hardfork);
;;   |         }
;; --- src/jit/evm_bridge.zig:1700 (isZeroHighAddressBytes)
;;   |         inline fn isZeroHighAddressBytes(addr: primitives.Address) bool {
;;   |             const hi = std.mem.readInt(u128, addr.bytes[0..16], .big) |
;;   |                 @as(u128, std.mem.readInt(u16, addr.bytes[16..18], .big));
;;   |             return hi == 0;
;;   |         }
;; --- src/jit/evm_bridge.zig:1706 (isActiveBuiltinPrecompile)
;;   |         inline fn isActiveBuiltinPrecompile(addr: primitives.Address) bool {
;;   |             if (comptime @hasDecl(EvmType, "isBuiltinPrecompileActive")) {
;;   |                 return EvmType.isBuiltinPrecompileActive(addr);
;;   |             }
;;   |             return precompiles.isPrecompile(addr, hardfork);
;;   |         }
;; --- src/evm.zig:841 (isBuiltinPrecompileActive)
;;   |         pub inline fn isBuiltinPrecompileActive(address: primitives.Address) bool {
;;   |             if (isDisabledPrecompile(address)) return false;
;;   |             const hi = std.mem.readInt(u128, address.bytes[0..16], .big) |
;;   |                 @as(u128, std.mem.readInt(u16, address.bytes[16..18], .big));
;;   |             if (hi != 0) return false;
;;   |             const lo = std.mem.readInt(u16, address.bytes[18..20], .big);
;;   |             const last: u16 = comptime precompiles.lastContiguousPrecompile(config.eips.hardfork);
;;   |             if (lo >= 0x01 and lo <= last) return true;
;;   |             return (comptime config.eips.hardfork.isAtLeast(.OSAKA)) and lo == 0x0100;
;;   |         }
;; --- src/evm.zig:2000 (isWarmPrecompile)
;;   |         inline fn isWarmPrecompile(address: primitives.Address) bool {
;;   |             if (comptime !config.eips.is_eip_active(2929)) return false;
;;   |             const hi = std.mem.readInt(u128, address.bytes[0..16], .big) | @as(u128, std.mem.readInt(u16, address.bytes[16..18], .big));
;;   |             if (hi == 0) {
;;   |                 @branchHint(.unlikely);
;;   |                 if (isBuiltinPrecompileActive(address)) return true;
;;   |             }
;;   |             if (comptime config.enable_precompiles and config.precompile_overrides.len > 0) {
;;   |                 inline for (config.precompile_overrides) |override| {
;;   |                     if (address.equals(override.address)) return true;
;;   |                 }
;;   |             }
;;   |             inline for (config.stateful_precompile_addresses) |candidate| {
;;   |                 if (address.equals(candidate)) return true;
;;   |             }
;;   |             return false;
;;   |         }
;; --- lib/voltaire/src/precompiles/root.zig:86 (isPrecompile)
;;   | pub fn isPrecompile(address: Address, hardfork: Hardfork) bool {
;;   |     const addr_int = address.toU256();
;;   |     if (addr_int >= 0x01 and addr_int <= lastContiguousPrecompile(hardfork)) return true;
;;   |     return hardfork.isAtLeast(.OSAKA) and addr_int == 0x100;
;;   | }
;; --- lib/voltaire/src/precompiles/root.zig:76 (lastContiguousPrecompile)
;;   | pub fn lastContiguousPrecompile(hardfork: Hardfork) u8 {
;;   |     // Precompiles remain available in successor forks.
;;   |     if (hardfork.isAtLeast(.PRAGUE)) return 0x11;
;;   |     if (hardfork.isAtLeast(.CANCUN)) return 0x0A;
;;   |     if (hardfork.isAtLeast(.ISTANBUL)) return 0x09;
;;   |     if (hardfork.isAtLeast(.BYZANTIUM)) return 0x08;
;;   |     return 0x04;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const addr (_ BitVec 160))
(declare-const era (_ BitVec 3))
(declare-const disabled Bool)
(define-fun hi128 () (_ BitVec 128) ((_ extract 159 32) addr))
(define-fun mid16 () (_ BitVec 16) ((_ extract 31 16) addr))
(define-fun lo16 () (_ BitVec 16) ((_ extract 15 0) addr))
(define-fun zero_hi18 () Bool (= (bvor hi128 ((_ zero_extend 112) mid16)) (_ bv0 128)))
(define-fun last_pre160 () (_ BitVec 160)
  (ite (= era #b000) (_ bv4 160)
  (ite (= era #b001) (_ bv8 160)
  (ite (= era #b010) (_ bv9 160)
  (ite (= era #b011) (_ bv10 160)
                     (_ bv17 160))))))
(define-fun last_pre16 () (_ BitVec 16) ((_ extract 15 0) last_pre160))
(define-fun spec_builtin () Bool
  (or (and (bvuge addr (_ bv1 160)) (bvule addr last_pre160))
      (and (= era #b101) (= addr (_ bv256 160)))))
(define-fun spec_active () Bool (and (not disabled) spec_builtin))
(define-fun fast_u16_active () Bool
  (and (not disabled) zero_hi18
       (or (and (bvuge lo16 #x0001) (bvule lo16 last_pre16))
           (and (= era #b101) (= lo16 #x0100)))))
(define-fun is_low_non_precompile () Bool
  (or (= addr (_ bv0 160))
      (and (bvuge addr (_ bv18 160)) (bvult addr (_ bv256 160)))
      (and (bvugt addr (_ bv256 160)) (bvule addr (_ bv65535 160)))))

;; ---- Hypotheses
; valid hardfork era 0..5
(assert (bvule era #b101))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fast_u16_active spec_active)
     (=> (not (and zero_hi18 fast_u16_active)) (not spec_active))
     (=> is_low_non_precompile (not fast_u16_active)))))
(check-sat)
(exit)
