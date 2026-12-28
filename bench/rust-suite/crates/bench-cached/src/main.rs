//! In-process Rust apples-to-apples benchmark suite — 131k KECCAK CACHE ON (100% symmetric).
//! Compares Guillotine (ReleaseFast & ReleaseSafe + 131k KeccakCache),
//! evm2 nightly (--cfg tco + keccak-cache-global), and revm v43 (+ keccak-cache-global).
//!
//! For evm2 and revm, database and transaction clones happen before the timer starts.
//! Known difference: evm2's timed region includes `ExecutedTx::commit`, while revm's
//! `transact` returns the state changes without writing them to its `CacheDB`.
use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm as Evm2, Precompiles, SpecId as Evm2SpecId,
    bytecode::Bytecode as Evm2Bytecode,
    env::{BlockEnv as Evm2BlockEnv, BlockEnvExt},
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo as Evm2AccountInfo, InMemoryDB},
};
use revm::{
    ExecuteEvm, MainBuilder, MainContext,
    bytecode::Bytecode as RevmBytecode,
    context::{BlockEnv as RevmBlockEnv, CfgEnv, Context, TxEnv},
    context_interface::result::ExecutionResult,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::hardfork::SpecId as RevmSpecId,
    state::AccountInfo as RevmAccountInfo,
};
use std::{fs, hint::black_box, path::Path, sync::Arc, time::Instant};
use suite_core::{
    EvmBackend, ExecOutput, GuillotineBackend, GuillotineLibrary, GuillotineMode, PreparedWorkload,
    RunOpts, Workload, load_workloads, parse_bytes, parse_cli_args, parse_fixed, parse_u128,
    parse_u64, run_suite,
};

struct Evm2CachedBackend;
struct PreparedEvm2 {
    spec: Evm2SpecId,
    block: Evm2BlockEnv,
    tx: RecoveredTxEnvelope,
    warm_db: InMemoryDB,
}
impl PreparedWorkload for PreparedEvm2 {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let mut evm = Evm2::<BaseEvmTypes>::new(
            self.spec,
            self.block,
            ethereum_tx_registry(self.spec),
            self.warm_db.clone(),
            Precompiles::base(self.spec),
        );
        let t0 = Instant::now();
        let res = black_box(evm.transact(&self.tx).map(evm2::ExecutedTx::commit))
            .map_err(|e| format!("{e:?}"))?;
        let dt = t0.elapsed().as_nanos() as u64;
        Ok((dt, ExecOutput::new(res.is_success(), res.tx_gas_used(), res.output.to_vec(), 0, 1)))
    }
}
impl EvmBackend for Evm2CachedBackend {
    fn id(&self) -> &str { "evm2-nightly-tco-cached" }
    fn config_group(&self) -> &str { "interpreter-cached" }
    fn keccak_cache(&self) -> bool { true }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let spec = match w.hardfork.as_str() {
            "OSAKA" => Evm2SpecId::OSAKA,
            "CANCUN" => Evm2SpecId::CANCUN,
            o => return Err(format!("unsupported spec {o}")),
        };
        let mut warm_db = InMemoryDB::default();
        for acc in &w.accounts {
            let addr = Address::from(parse_fixed::<20>(&acc.address));
            let bc = Evm2Bytecode::from_stored(Bytes::from(parse_bytes(&acc.code)));
            let _ = bc.legacy_jump_table();
            let mut info = Evm2AccountInfo::default().with_code(bc);
            info.balance = U256::from_be_bytes(parse_fixed::<32>(&acc.balance));
            info.nonce = acc.nonce;
            warm_db.insert_account_info(&addr, info);
            for [k, v] in &acc.storage {
                warm_db.insert_account_storage(
                    &addr,
                    &U256::from_be_bytes(parse_fixed::<32>(k)),
                    &U256::from_be_bytes(parse_fixed::<32>(v)),
                );
            }
        }
        let prev: U256 = B256::from(parse_fixed::<32>(&w.block.prevrandao)).into();
        let block = BlockEnvExt {
            number: U256::from(parse_u64(&w.block.number)),
            beneficiary: Address::from(parse_fixed::<20>(&w.block.coinbase)),
            timestamp: U256::from(parse_u64(&w.block.timestamp)),
            gas_limit: U256::from(parse_u64(&w.block.gas_limit)),
            basefee: U256::from(parse_u64(&w.block.basefee)),
            difficulty: U256::ZERO,
            prevrandao: prev,
            ..BlockEnvExt::default()
        };
        let tx = Recovered::new_unchecked(
            TxEnvelope::Legacy(TxLegacy {
                chain_id: None,
                nonce: w.tx.nonce,
                gas_price: parse_u128(&w.tx.gas_price),
                gas_limit: parse_u64(&w.tx.gas_limit),
                to: TxKind::Call(Address::from(parse_fixed::<20>(&w.tx.to))),
                value: U256::from_be_bytes(parse_fixed::<32>(&w.tx.value)),
                input: Bytes::from(parse_bytes(&w.tx.input)),
            }),
            Address::from(parse_fixed::<20>(&w.tx.caller)),
        );
        Ok(Box::new(PreparedEvm2 { spec, block, tx, warm_db }))
    }
}

/// Decode stored account code, recognising EIP-7702 delegation designators.
fn revm_bytecode(code: Bytes) -> Result<RevmBytecode, String> {
    RevmBytecode::new_raw_checked(code).map_err(|e| format!("{e:?}"))
}

struct RevmCachedBackend;
struct PreparedRevm {
    cfg: CfgEnv,
    block: RevmBlockEnv,
    tx: TxEnv,
    base_db: CacheDB<EmptyDB>,
}
impl PreparedWorkload for PreparedRevm {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let mut evm = Context::mainnet()
            .with_db(self.base_db.clone())
            .with_cfg(self.cfg.clone())
            .with_block(self.block.clone())
            .build_mainnet();
        let tx = self.tx.clone();
        let t0 = Instant::now();
        let out = black_box(evm.transact(tx)).map_err(|e| format!("{e:?}"))?;
        let dt = t0.elapsed().as_nanos() as u64;
        let exec = match out.result {
            ExecutionResult::Success { gas, output, .. } => {
                ExecOutput::new(true, gas.tx_gas_used(), output.into_data().to_vec(), 0, 1)
            }
            ExecutionResult::Revert { gas, output, .. } => {
                ExecOutput::new(false, gas.tx_gas_used(), output.to_vec(), 0, 1)
            }
            ExecutionResult::Halt { gas, .. } => {
                ExecOutput::new(false, gas.tx_gas_used(), Vec::new(), 0, 1)
            }
        };
        Ok((dt, exec))
    }
}
impl EvmBackend for RevmCachedBackend {
    fn id(&self) -> &str { "revm-v43-cached" }
    fn config_group(&self) -> &str { "interpreter-cached" }
    fn keccak_cache(&self) -> bool { true }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let spec = match w.hardfork.as_str() {
            "OSAKA" => RevmSpecId::OSAKA,
            "CANCUN" => RevmSpecId::CANCUN,
            o => return Err(format!("unsupported spec {o}")),
        };
        let mut cfg = CfgEnv::new();
        cfg.set_spec_and_mainnet_gas_params(spec);
        cfg = cfg.disable_tx_chain_id_check();
        cfg.chain_id = parse_u64(&w.block.chain_id);
        let block = RevmBlockEnv {
            number: U256::from(parse_u64(&w.block.number)),
            beneficiary: Address::from(parse_fixed::<20>(&w.block.coinbase)),
            timestamp: U256::from(parse_u64(&w.block.timestamp)),
            gas_limit: parse_u64(&w.block.gas_limit),
            basefee: parse_u64(&w.block.basefee),
            difficulty: U256::ZERO,
            prevrandao: Some(B256::from(parse_fixed::<32>(&w.block.prevrandao))),
            ..RevmBlockEnv::default()
        };
        let tx = TxEnv::builder()
            .caller(Address::from(parse_fixed::<20>(&w.tx.caller)))
            .gas_limit(parse_u64(&w.tx.gas_limit))
            .gas_price(parse_u128(&w.tx.gas_price))
            .kind(TxKind::Call(Address::from(parse_fixed::<20>(&w.tx.to))))
            .value(U256::from_be_bytes(parse_fixed::<32>(&w.tx.value)))
            .data(Bytes::from(parse_bytes(&w.tx.input)))
            .nonce(w.tx.nonce)
            .build()
            .map_err(|e| format!("{e:?}"))?;
        let mut db = CacheDB::<EmptyDB>::default();
        for acc in &w.accounts {
            let addr = Address::from(parse_fixed::<20>(&acc.address));
            let code_bytes = Bytes::from(parse_bytes(&acc.code));
            let mut info = RevmAccountInfo::default();
            info.balance = U256::from_be_bytes(parse_fixed::<32>(&acc.balance));
            info.nonce = acc.nonce;
            if !code_bytes.is_empty() {
                let bc = revm_bytecode(code_bytes)?;
                info.code_hash = bc.hash_slow();
                info.code = Some(bc);
            }
            db.insert_account_info(addr, info);
            for [k, v] in &acc.storage {
                let _ = db.insert_account_storage(
                    addr,
                    U256::from_be_bytes(parse_fixed::<32>(k)),
                    U256::from_be_bytes(parse_fixed::<32>(v)),
                );
            }
        }
        Ok(Box::new(PreparedRevm { cfg, block, tx, base_db: db }))
    }
}

fn main() {
    let args = parse_cli_args();
    let fixtures_dir = Path::new(args.get("fixtures").expect("--fixtures required"));
    let lib_fast = GuillotineLibrary::load(Path::new(args.get("lib-fast").expect("--lib-fast required"))).expect("load fast");
    let lib_safe = GuillotineLibrary::load(Path::new(args.get("lib-safe").expect("--lib-safe required"))).expect("load safe");
    let out_path = args.get("out").expect("--out required");
    let filter = args.get("filter").map(|s| s.as_str());

    let workloads = load_workloads(fixtures_dir, filter);
    let backends: Vec<Box<dyn EvmBackend>> = vec![
        Box::new(GuillotineBackend::new("guillotine-t1-fast-cached", "interpreter-cached", GuillotineMode::T1FusedCached, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-t1-safe-cached", "release-safe-cached", GuillotineMode::T1FusedCached, Arc::clone(&lib_safe))),
        Box::new(Evm2CachedBackend),
        Box::new(RevmCachedBackend),
    ];

    let report = run_suite("rust-in-process-cached", true, &backends, &workloads, &RunOpts::default())
        .expect("cached suite failed");
    fs::write(out_path, serde_json::to_string_pretty(&report).unwrap() + "\n").expect("write out");
    eprintln!("[rust-in-process-cached] ALL {} fixtures x {} engines 100% PARITY PASSED -> {out_path}", report.fixture_count, report.engine_count);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn revm_decodes_delegated_code() {
        let mut code = vec![0xef, 0x01, 0x00];
        code.extend_from_slice(&[0x11; 20]);
        assert!(revm_bytecode(Bytes::from(code)).unwrap().is_eip7702());
    }

    #[test]
    fn revm_keeps_ordinary_code_legacy() {
        let code = Bytes::from_static(&[0x60, 0x2a, 0x00]);
        assert!(!revm_bytecode(code).unwrap().is_eip7702());
    }

    #[test]
    fn revm_rejects_malformed_delegation() {
        let code = Bytes::from_static(&[0xef, 0x01, 0x00, 0x11]);
        assert!(revm_bytecode(code).is_err());
    }
}
