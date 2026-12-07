;; ==========================================================================
;; Theorem : arbitrum_2d_gas_conservation_and_alias
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) For ALL valid Arbitrum 2D gas settlements with EIP-7623 floor applied AFTER EIP-3529 refunds
;;      (total_used <= gas_limit, prepaid < 2^256):
;;      l2_used >= floor_gas and caller_refund + l1_poster_fee + l2_base_fee_paid + l2_surplus_fee_paid == gas_limit * eff_price
;;      with zero overflow and exact wei conservation.
;;   2) For ALL 160-bit addresses: undoL1ToL2Alias(applyL1ToL2Alias(addr)) == addr and
;;      applyL1ToL2Alias(undoL1ToL2Alias(addr)) == addr.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/arbitrum/gas_model.zig:152 (settle)
;;   | pub fn settle(
;;   |     gas_limit: u64,
;;   |     l1_poster_gas: u64,
;;   |     l2_gas_used_before_refund: u64,
;;   |     refund_counter: u64,
;;   |     effective_price: u256,
;;   |     l2_base_fee: u256,
;;   | ) GasError!GasSettlement {
;;   |     return settleWithFloor(gas_limit, l1_poster_gas, l2_gas_used_before_refund, refund_counter, 0, effective_price, l2_base_fee);
;;   | }
;; --- src/layer2/arbitrum/gas_model.zig:164 (settleWithFloor)
;;   | pub fn settleWithFloor(
;;   |     gas_limit: u64,
;;   |     l1_poster_gas: u64,
;;   |     l2_gas_used_before_refund: u64,
;;   |     refund_counter: u64,
;;   |     floor_gas: u64,
;;   |     effective_price: u256,
;;   |     l2_base_fee: u256,
;;   | ) GasError!GasSettlement {
;;   |     const l2_refund_cap = l2_gas_used_before_refund / EIP3529_REFUND_QUOTIENT;
;;   |     const l2_refund = @min(refund_counter, l2_refund_cap);
;;   |     const l2_used = @max(l2_gas_used_before_refund - l2_refund, floor_gas);
;;   |     const total_used = std.math.add(u64, l1_poster_gas, l2_used) catch return error.GasUsedExceedsGasLimit;
;;   |     if (total_used > gas_limit) return error.GasUsedExceedsGasLimit;
;;   | 
;;   |     const prepaid = @as(u512, gas_limit) * effective_price;
;;   |     const l1_fee_512 = @as(u512, l1_poster_gas) * effective_price;
;;   |     const effective_base = @min(effective_price, l2_base_fee);
;;   |     const l2_base_512 = @as(u512, l2_used) * effective_base;
;;   |     const tip = effective_price - effective_base;
;;   |     const l2_surplus_512 = @as(u512, l2_used) * tip;
;;   |     const total_paid = l1_fee_512 + l2_base_512 + l2_surplus_512;
;;   |     const refund_512 = prepaid - total_paid;
;;   | 
;;   |     return .{
;;   |         .l1_poster_gas = l1_poster_gas,
;;   |         .l2_execution_gas = l2_used,
;;   |         .total_gas_used = total_used,
;;   |         .l1_poster_fee = std.math.cast(u256, l1_fee_512) orelse return error.FeeOverflow,
;;   |         .l2_base_fee_paid = std.math.cast(u256, l2_base_512) orelse return error.FeeOverflow,
;;   |         .l2_surplus_fee_paid = std.math.cast(u256, l2_surplus_512) orelse return error.FeeOverflow,
;;   |         .caller_refund = std.math.cast(u256, refund_512) orelse return error.FeeOverflow,
;;   |     };
;;   | }
;; --- src/layer2/arbitrum/chain_config.zig:253 (applyL1ToL2Alias)
;;   | pub fn applyL1ToL2Alias(l1_address: Address) Address {
;;   |     const raw: u160 = @intCast(l1_address.toU256());
;;   |     const aliased: u160 = raw +% ADDRESS_ALIAS_OFFSET;
;;   |     return Address.fromU256(@as(u256, aliased));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const gas_limit Int)
(declare-const l1_gas Int)
(declare-const l2_before Int)
(declare-const refund_cnt Int)
(declare-const floor_gas Int)
(declare-const eff_price Int)
(declare-const l2_base_fee Int)
(define-fun l2_cap () Int (div l2_before 5))
(define-fun l2_ref () Int (ite (<= refund_cnt l2_cap) refund_cnt l2_cap))
(define-fun l2_after_ref () Int (- l2_before l2_ref))
(define-fun l2_used () Int (ite (>= l2_after_ref floor_gas) l2_after_ref floor_gas))
(define-fun total_used () Int (+ l1_gas l2_used))
(define-fun eff_base () Int (ite (<= eff_price l2_base_fee) eff_price l2_base_fee))
(define-fun tip () Int (- eff_price eff_base))
(define-fun prepaid () Int (* gas_limit eff_price))
(define-fun l1_fee () Int (* l1_gas eff_price))
(define-fun l2_base () Int (* l2_used eff_base))
(define-fun l2_surplus () Int (* l2_used tip))
(define-fun total_paid () Int (+ l1_fee (+ l2_base l2_surplus)))
(define-fun refund () Int (- prepaid total_paid))

; Arbitrum L1->L2 address alias bijection mod 2^160
(declare-const addr Int)
(define-fun alias_off () Int 97431955772380292505369553133200691419628441873)
(define-fun applyAlias ((a Int)) Int (mod (+ a alias_off) 1461501637330902918203684832716283019655932542976))
(define-fun undoAlias ((a Int)) Int (mod (- a alias_off) 1461501637330902918203684832716283019655932542976))

;; ---- Hypotheses
; u64 gas parameters and u256 prices
(assert (and (<= 0 gas_limit) (<= gas_limit 18446744073709551615) (<= 0 l1_gas) (<= l1_gas 18446744073709551615) (<= 0 l2_before) (<= l2_before 18446744073709551615) (<= 0 refund_cnt) (<= refund_cnt 18446744073709551615) (<= 0 floor_gas) (<= floor_gas 18446744073709551615) (<= 0 eff_price) (<= eff_price 115792089237316195423570985008687907853269984665640564039457584007913129639935) (<= 0 l2_base_fee) (<= l2_base_fee 115792089237316195423570985008687907853269984665640564039457584007913129639935)))
; l1_gas + l2_used <= gas_limit and prepaid fits in u256
(assert (and (<= total_used gas_limit) (<= prepaid 115792089237316195423570985008687907853269984665640564039457584007913129639935)))
; addr is a 160-bit address
(assert (and (<= 0 addr) (< addr 1461501637330902918203684832716283019655932542976)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= l2_used floor_gas)
     (<= 0 total_paid)
     (<= total_paid prepaid)
     (<= l1_fee 115792089237316195423570985008687907853269984665640564039457584007913129639935)
     (<= l2_base 115792089237316195423570985008687907853269984665640564039457584007913129639935)
     (<= l2_surplus 115792089237316195423570985008687907853269984665640564039457584007913129639935)
     (<= refund 115792089237316195423570985008687907853269984665640564039457584007913129639935)
     (= (+ refund (+ l1_fee (+ l2_base l2_surplus))) prepaid)
     (= (undoAlias (applyAlias addr)) addr)
     (= (applyAlias (undoAlias addr)) addr))))
(check-sat)
(exit)
