;; ==========================================================================
;; Theorem : chain_host_opcode_44_context
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Pre-Merge hosts read header difficulty. After the Merge, an opted-in
;;   chain still reads header difficulty and a standard host reads the supplied randomness.
;; Notes   :
;;   Assumes registry selection is correct, and big-endian writeInt followed
;;   by big-endian decoding is an identity for a 256-bit word. The registry and
;;   execution-tier tests exercise these assumptions. This checks host context selection
;;   for both inputs, not fork activation schedules or the external header parser.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/chains/host_common.zig:66 (makeBlockInfo)
;;   | fn makeBlockInfo(comptime spec: ChainSpec, block: Block) evm.BlockInfo {
;;   |     var randao = block.prev_randao;
;;   |     // Post-Merge forks read `prev_randao` for opcode 0x44 in every execution tier.
;;   |     if (comptime spec.prevrandao_is_difficulty) std.mem.writeInt(u256, &randao, block.difficulty, .big);
;;   |     return .{
;;   |         .chain_id = block.chain_id,
;;   |         .number = block.number,
;;   |         .timestamp = block.timestamp,
;;   |         .difficulty = block.difficulty,
;;   |         .gas_limit = block.gas_limit,
;;   |         .coinbase = block.coinbase,
;;   |         .base_fee = block.base_fee,
;;   |         .prev_randao = randao,
;;   |         .blob_base_fee = block.blob_base_fee,
;;   |         .excess_blob_gas = block.excess_blob_gas,
;;   |         .block_hashes = block.block_hashes,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const headerDifficulty Word)
(declare-const randomness Word)
(declare-const useDifficulty Bool)
(declare-const postMerge Bool)
(define-fun contextRandao () Word (ite useDifficulty headerDifficulty randomness))
(define-fun observed () Word (ite postMerge contextRandao headerDifficulty))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= observed (ite (and postMerge (not useDifficulty)) randomness headerDifficulty))))
(check-sat)
(exit)
