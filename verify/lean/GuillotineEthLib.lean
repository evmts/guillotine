/-
  GuillotineEthLib

  Root aggregator and compile-time `#audit_proof` axiom check for Guillotine's
  direct Zean-lifted Zig 0.17.1 AIR -> canonical `ethereum/EthLib`
  (`EthLib.Execution.Evm`, `Fork.fusaka`) formal verification suite.

  Every theorem listed below is checked by Lean's kernel to:
    1. Exist in its declared module, and
    2. Depend ONLY on Lean's standard logical axioms (`propext`,
       `Classical.choice`, `Quot.sound`) — zero `sorryAx`, zero custom axioms.
-/
import Compiler.ZigAir.ProofAudit
import GuillotineEthLib.CoreOps
import GuillotineEthLib.WordOps
import GuillotineEthLib.WordOpsExt
import GuillotineEthLib.WordOpsClz
import GuillotineEthLib.LoopOps
import GuillotineEthLib.JumpDestLoop
import GuillotineEthLib.RefinementSpec
import GuillotineEthLib.StepBase
import GuillotineEthLib.StepPureOpsA
import GuillotineEthLib.StepPureOpsB
import GuillotineEthLib.StepArithCmp
import GuillotineEthLib.StepCmpBitwise
import GuillotineEthLib.StepStackCtrl
import GuillotineEthLib.StepStack
import GuillotineEthLib.StepCtrl
import GuillotineEthLib.StepMemHelpers
import GuillotineEthLib.StepMemData
import GuillotineEthLib.StepDataOps
import GuillotineEthLib.StepRefinement
import GuillotineEthLib.MemCapAnalysis
import GuillotineEthLib.HostComposition
import GuillotineEthLib.MessageRefinement
import GuillotineEthLib.NonVacuity
import GuillotineEthLib.MainTheorem

/-! ## 1. Zean-captured Zig 0.17.1 AIR decoding correspondence certificates -/

#audit_proof "GuillotineZean.EvmStep.Generated.functions_correspondence" from ["GuillotineZean.EvmStep.Generated"]
#audit_proof "GuillotineZean.EvmLoopOps.Generated.fn_evm_mulmod_correspondence" from ["GuillotineZean.EvmLoopOps.Generated"]
#audit_proof "GuillotineZean.EvmLoopOps.Generated.fn_evm_exp_correspondence" from ["GuillotineZean.EvmLoopOps.Generated"]
#audit_proof "GuillotineZean.EvmLoopOps.Generated.fn_mark_jump_dests_correspondence" from ["GuillotineZean.EvmLoopOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_add_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_mul_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_sub_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_div_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_sdiv_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_mod_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_smod_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_addmod_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_signextend_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_lt_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_gt_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_slt_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_sgt_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_eq_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_iszero_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_and_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_or_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_xor_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_not_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_byte_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_shl_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_shr_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_sar_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_clz_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_exp_byte_len_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]
#audit_proof "GuillotineZean.EvmWordOps.Generated.fn_evm_memory_expansion_cost_correspondence" from ["GuillotineZean.EvmWordOps.Generated"]

/-! ## 2. Zean-lifted Zig AIR -> EthLib standalone kernel equivalences -/

#audit_proof "GuillotineEthLib.CoreOps.align_up_32_eq_ethlib_ceil32" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.memory_word_count_fast_eq_ethlib_wordCount" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.memory_gas_cost_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.byte_ref_eq_ethlib_getByte" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.abs_two_comp_eq_ethlib_natAbs" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.sdiv_sign_apply_eq_ethlib_sdiv" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.smod_sign_apply_eq_ethlib_smod" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.stack_push_add_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.stack_push_sub_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.stack_push_mul_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.stack_push_and_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.stack_push_xor_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.validJumpdestSpec_eq_ethlib" from ["GuillotineEthLib.CoreOps"]
#audit_proof "GuillotineEthLib.CoreOps.is_valid_jumpdest_bytes_eq_ethlib" from ["GuillotineEthLib.CoreOps"]

#audit_proof "GuillotineEthLib.WordOps.evm_add_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_mul_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_sub_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_and_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_or_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_xor_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_lt_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_gt_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_eq_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_slt_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_sgt_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_iszero_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_not_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_div_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_mod_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_byte_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_shl_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_shr_eq_ethlib" from ["GuillotineEthLib.WordOps"]
#audit_proof "GuillotineEthLib.WordOps.evm_memory_expansion_cost_eq_ethlib" from ["GuillotineEthLib.WordOps"]

#audit_proof "GuillotineEthLib.WordOpsExt.evm_sdiv_eq_ethlib" from ["GuillotineEthLib.WordOpsExt"]
#audit_proof "GuillotineEthLib.WordOpsExt.evm_smod_eq_ethlib" from ["GuillotineEthLib.WordOpsExt"]
#audit_proof "GuillotineEthLib.WordOpsExt.evm_addmod_eq_ethlib" from ["GuillotineEthLib.WordOpsExt"]
#audit_proof "GuillotineEthLib.WordOpsExt.evm_signextend_eq_ethlib" from ["GuillotineEthLib.WordOpsExt"]
#audit_proof "GuillotineEthLib.WordOpsExt.evm_sar_eq_ethlib" from ["GuillotineEthLib.WordOpsExt"]

#audit_proof "GuillotineEthLib.WordOpsClz.evm_clz_eq_ethlib" from ["GuillotineEthLib.WordOpsClz"]
#audit_proof "GuillotineEthLib.WordOpsClz.evm_exp_byte_len_eq_ethlib" from ["GuillotineEthLib.WordOpsClz"]

#audit_proof "GuillotineEthLib.LoopOps.evm_exp_eq_ethlib" from ["GuillotineEthLib.LoopOps"]
#audit_proof "GuillotineEthLib.LoopOps.evm_mulmod_eq_ethlib" from ["GuillotineEthLib.LoopOps"]

#audit_proof "GuillotineEthLib.JumpDestLoop.mark_jump_dests_eq_ethlib" from ["GuillotineEthLib.JumpDestLoop"]

/-! ## 3. Full 28-function Zean-lifted Zig `verified_evm` -> `EthLib.Execution.Evm.step .fusaka` refinement -/

#audit_proof "GuillotineEthLib.StepBase.fusaka_opcode_partition" from ["GuillotineEthLib.StepBase"]
#audit_proof "GuillotineEthLib.StepBase.call_haltError" from ["GuillotineEthLib.StepBase"]
#audit_proof "GuillotineEthLib.StepBase.call_chargeGas" from ["GuillotineEthLib.StepBase"]
#audit_proof "GuillotineEthLib.StepPureOpsA.call_opSdiv" from ["GuillotineEthLib.StepPureOpsA"]
#audit_proof "GuillotineEthLib.StepPureOpsA.call_opSmod" from ["GuillotineEthLib.StepPureOpsA"]
#audit_proof "GuillotineEthLib.StepPureOpsA.call_opAddmod" from ["GuillotineEthLib.StepPureOpsA"]
#audit_proof "GuillotineEthLib.StepPureOpsA.call_opSignextend" from ["GuillotineEthLib.StepPureOpsA"]
#audit_proof "GuillotineEthLib.StepPureOpsA.call_opSar" from ["GuillotineEthLib.StepPureOpsA"]
#audit_proof "GuillotineEthLib.StepPureOpsB.call_opMulmod" from ["GuillotineEthLib.StepPureOpsB"]
#audit_proof "GuillotineEthLib.StepPureOpsB.call_opExpByteLen" from ["GuillotineEthLib.StepPureOpsB"]
#audit_proof "GuillotineEthLib.StepPureOpsB.call_opExp" from ["GuillotineEthLib.StepPureOpsB"]
#audit_proof "GuillotineEthLib.StepPureOpsB.call_opClz" from ["GuillotineEthLib.StepPureOpsB"]
#audit_proof "GuillotineEthLib.StepArithCmp.call_stepArithBasic" from ["GuillotineEthLib.StepArithCmp"]
#audit_proof "GuillotineEthLib.StepArithCmp.call_stepArithExt" from ["GuillotineEthLib.StepArithCmp"]
#audit_proof "GuillotineEthLib.StepCmpBitwise.call_stepCmpBitwise" from ["GuillotineEthLib.StepCmpBitwise"]
#audit_proof "GuillotineEthLib.StepStackCtrl.call_loadBeWord" from ["GuillotineEthLib.StepStackCtrl"]
#audit_proof "GuillotineEthLib.StepStack.call_stepStack" from ["GuillotineEthLib.StepStack"]
#audit_proof "GuillotineEthLib.StepCtrl.call_stepControlFlow" from ["GuillotineEthLib.StepCtrl"]
#audit_proof "GuillotineEthLib.StepMemHelpers.call_chargeGasAndGrowMem" from ["GuillotineEthLib.StepMemHelpers"]
#audit_proof "GuillotineEthLib.StepMemHelpers.call_storeBeWord" from ["GuillotineEthLib.StepMemHelpers"]
#audit_proof "GuillotineEthLib.StepMemHelpers.call_memmoveBytes" from ["GuillotineEthLib.StepMemHelpers"]
#audit_proof "GuillotineEthLib.StepMemHelpers.call_copyFromBufZeroPadded" from ["GuillotineEthLib.StepMemHelpers"]
#audit_proof "GuillotineEthLib.StepMemData.call_stepMcopy" from ["GuillotineEthLib.StepMemData"]
#audit_proof "GuillotineEthLib.StepMemData.call_stepMemory" from ["GuillotineEthLib.StepMemData"]
#audit_proof "GuillotineEthLib.StepDataOps.call_stepDataOps" from ["GuillotineEthLib.StepDataOps"]
#audit_proof "GuillotineEthLib.StepRefinement.call_evmStep" from ["GuillotineEthLib.StepRefinement"]
#audit_proof "GuillotineEthLib.StepRefinement.zig_evm_step_refines_ethlib" from ["GuillotineEthLib.StepRefinement"]
#audit_proof "GuillotineEthLib.StepRefinement.zig_evm_step_run_refines_ethlib" from ["GuillotineEthLib.StepRefinement"]
#audit_proof "GuillotineEthLib.StepRefinement.call_evmRun" from ["GuillotineEthLib.StepRefinement"]
#audit_proof "GuillotineEthLib.StepRefinement.zig_evm_run_refines_ethlib" from ["GuillotineEthLib.StepRefinement"]
#audit_proof "GuillotineEthLib.StepRefinement.zig_evm_run_fuel_refines_ethlib" from ["GuillotineEthLib.StepRefinement"]

/-! ## 4. Quadratic memory-gas bounds, host-field locality, and universal budget conservation -/

#audit_proof "GuillotineEthLib.MemCapAnalysis.memoryGasCost_past_maxAlignedMemCap" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.extendMemory_cost_and_aligned" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.extendMemory_covers" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.memNeedsGrowth_gas_lower_bound" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.memNeedsGrowth_implies_ethlib_outOfGas" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.mainnet_memNeedsGrowth_is_outOfGas" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.inKernel_step_preserves_hostFields" from ["GuillotineEthLib.MemCapAnalysis"]
#audit_proof "GuillotineEthLib.MemCapAnalysis.ethlib_step_preserves_gas_plus_memCost" from ["GuillotineEthLib.MemCapAnalysis"]

/-! ## 5. Host-composed single-frame refinement against canonical `EthLib.Execution.Evm.runFrame` -/

#audit_proof "GuillotineEthLib.HostComposition.memSliceEq_unique" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.steps_finished_unique" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.guillotineFrameExec_deterministic" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.evm_run_fault_free" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.guillotine_runFrame_refines_ethlib" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.guillotine_runFrame_sound" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.guillotine_runFrame_mainnet_refines_ethlib" from ["GuillotineEthLib.HostComposition"]
#audit_proof "GuillotineEthLib.HostComposition.guillotine_runFrame_mainnet_sound" from ["GuillotineEthLib.HostComposition"]

/-! ## 6. 6-category host decomposition & recursive multi-frame `processMessage` / `processCreateMessage` refinement -/

#audit_proof "GuillotineEthLib.MessageRefinement.host_opcode_partition" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.fusaka_opcode_counts" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.hostRefinesEthLib_iff_categories" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.hostRefinesEthLibFixedCap_iff_categories" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.concreteExec_deterministic" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotineMessageExec_deterministic" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotineCreateExec_deterministic" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processMessage_refines_ethlib" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processMessage_sound" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processCreateMessage_refines_ethlib" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processCreateMessage_sound" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processMessage_mainnet_refines_ethlib" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processMessage_mainnet_sound" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processCreateMessage_mainnet_refines_ethlib" from ["GuillotineEthLib.MessageRefinement"]
#audit_proof "GuillotineEthLib.MessageRefinement.guillotine_processCreateMessage_mainnet_sound" from ["GuillotineEthLib.MessageRefinement"]

/-! ## 7. Constructive non-vacuity, Zean `markJumpDests` bootstrap, and concrete E2E witness -/

#audit_proof "GuillotineEthLib.NonVacuity.frameRel_mkFrameState" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.frameRel_init_via_markJumpDests" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.refWorldRel_local" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.reconstructEvm_eq" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.hostRefinesEthLibFixedCap_inhabited" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.memGrowRefinesEthLib_mainnet_inhabited" from ["GuillotineEthLib.NonVacuity"]
#audit_proof "GuillotineEthLib.NonVacuity.e2e_mixed_host_and_zig_program" from ["GuillotineEthLib.NonVacuity"]

/-! ## 8. Reviewer entrypoint (`MainTheorem.lean` flagship re-exports) -/

#audit_proof "GuillotineEthLib.MainTheorem.evm_step_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.evm_run_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.evm_run_safe" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.mainnet_mem_cap_exceeded_is_outOfGas" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.frame_exec_deterministic" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.frame_refines_ethlib_runFrame" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.frame_mainnet_refines_ethlib_runFrame" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.frame_mainnet_sound" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.fusaka_256_opcode_accounting" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.host_category_partition" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.host_contract_iff_six_categories" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.host_fixed_cap_contract_iff_six_categories" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.message_exec_deterministic" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.create_exec_deterministic" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.processMessage_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.processCreateMessage_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.processMessage_mainnet_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.processCreateMessage_mainnet_refines_ethlib" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.init_frame_via_zig_markJumpDests" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.host_contract_inhabited_37_opcodes" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.memGrow_contract_inhabited_mainnet" from ["GuillotineEthLib.MainTheorem"]
#audit_proof "GuillotineEthLib.MainTheorem.concrete_mixed_host_and_zig_witness" from ["GuillotineEthLib.MainTheorem"]
