//! In-process Rust apples-to-apples benchmark suite — KECCAK CACHE OFF (100% symmetric).
//! Compares Guillotine (T0 cold, T1 unfused, T1 fused ReleaseFast, T1 fused ReleaseSafe),
//! evm2 nightly (--cfg tco), revm v43, and ethrex-levm through a unified `EvmBackend` trait.
use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address as AlloyAddr, B256, Bytes as AlloyBytes, TxKind as AlloyTxKind, U256 as AlloyU256};
use bytes::Bytes as EthrexBytes;
use ethrex_common::{
    Address as EthrexAddr, H256, U256 as EthrexU256,
    types::{Account as EthrexAccount, AccountState, ChainConfig, Code, CodeMetadata, Fork, LegacyTransaction, Transaction as EthrexTx, TxKind as EthrexTxKind},
};
use ethrex_crypto::NativeCrypto;
use ethrex_levm::{
    Environment,
    db::{Database as EthrexDb, gen_db::GeneralizedDatabase},
    environment::EVMConfig,
    errors::{DatabaseError, TxResult},
    tracing::LevmCallTracer,
    vm::{VM, VMType},
};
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
use rustc_hash::FxHashMap;
use std::{fs, hint::black_box, path::Path, sync::Arc, time::Instant};
use suite_core::{
    EvmBackend, ExecOutput, GuillotineBackend, GuillotineLibrary, GuillotineMode, PreparedWorkload,
    RunOpts, Workload, load_workloads, parse_bytes, parse_cli_args, parse_fixed, parse_u128,
    parse_u64, run_suite, trim_hex,
};

// ---------------- evm2 backend ----------------
struct Evm2Backend;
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
impl EvmBackend for Evm2Backend {
    fn id(&self) -> &str { "evm2-nightly-tco-nocache" }
    fn config_group(&self) -> &str { "interpreter-nocache" }
    fn keccak_cache(&self) -> bool { false }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let spec = match w.hardfork.as_str() {
            "OSAKA" => Evm2SpecId::OSAKA,
            "CANCUN" => Evm2SpecId::CANCUN,
            o => return Err(format!("unsupported spec {o}")),
        };
        let mut warm_db = InMemoryDB::default();
        for acc in &w.accounts {
            let addr = AlloyAddr::from(parse_fixed::<20>(&acc.address));
            let bc = Evm2Bytecode::from_stored(AlloyBytes::from(parse_bytes(&acc.code)));
            let _ = bc.legacy_jump_table();
            let mut info = Evm2AccountInfo::default().with_code(bc);
            info.balance = AlloyU256::from_be_bytes(parse_fixed::<32>(&acc.balance));
            info.nonce = acc.nonce;
            warm_db.insert_account_info(&addr, info);
            for [k, v] in &acc.storage {
                warm_db.insert_account_storage(
                    &addr,
                    &AlloyU256::from_be_bytes(parse_fixed::<32>(k)),
                    &AlloyU256::from_be_bytes(parse_fixed::<32>(v)),
                );
            }
        }
        let prev: AlloyU256 = B256::from(parse_fixed::<32>(&w.block.prevrandao)).into();
        let block = BlockEnvExt {
            number: AlloyU256::from(parse_u64(&w.block.number)),
            beneficiary: AlloyAddr::from(parse_fixed::<20>(&w.block.coinbase)),
            timestamp: AlloyU256::from(parse_u64(&w.block.timestamp)),
            gas_limit: AlloyU256::from(parse_u64(&w.block.gas_limit)),
            basefee: AlloyU256::from(parse_u64(&w.block.basefee)),
            difficulty: AlloyU256::ZERO,
            prevrandao: prev,
            ..BlockEnvExt::default()
        };
        let tx = Recovered::new_unchecked(
            TxEnvelope::Legacy(TxLegacy {
                chain_id: None,
                nonce: w.tx.nonce,
                gas_price: parse_u128(&w.tx.gas_price),
                gas_limit: parse_u64(&w.tx.gas_limit),
                to: AlloyTxKind::Call(AlloyAddr::from(parse_fixed::<20>(&w.tx.to))),
                value: AlloyU256::from_be_bytes(parse_fixed::<32>(&w.tx.value)),
                input: AlloyBytes::from(parse_bytes(&w.tx.input)),
            }),
            AlloyAddr::from(parse_fixed::<20>(&w.tx.caller)),
        );
        Ok(Box::new(PreparedEvm2 { spec, block, tx, warm_db }))
    }
}

// ---------------- revm v43 backend ----------------
struct RevmBackend;
struct PreparedRevm {
    cfg: CfgEnv,
    block: RevmBlockEnv,
    tx: TxEnv,
    base_db: Arc<CacheDB<EmptyDB>>,
}
impl PreparedWorkload for PreparedRevm {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let mut evm = Context::mainnet()
            .with_db(CacheDB::new(Arc::clone(&self.base_db)))
            .with_cfg(self.cfg.clone())
            .with_block(self.block.clone())
            .build_mainnet();
        let t0 = Instant::now();
        let out = black_box(evm.transact(self.tx.clone())).map_err(|e| format!("{e:?}"))?;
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
impl EvmBackend for RevmBackend {
    fn id(&self) -> &str { "revm-v43-nocache" }
    fn config_group(&self) -> &str { "interpreter-nocache" }
    fn keccak_cache(&self) -> bool { false }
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
            number: AlloyU256::from(parse_u64(&w.block.number)),
            beneficiary: AlloyAddr::from(parse_fixed::<20>(&w.block.coinbase)),
            timestamp: AlloyU256::from(parse_u64(&w.block.timestamp)),
            gas_limit: parse_u64(&w.block.gas_limit),
            basefee: parse_u64(&w.block.basefee),
            difficulty: AlloyU256::ZERO,
            prevrandao: Some(B256::from(parse_fixed::<32>(&w.block.prevrandao))),
            ..RevmBlockEnv::default()
        };
        let tx = TxEnv::builder()
            .caller(AlloyAddr::from(parse_fixed::<20>(&w.tx.caller)))
            .gas_limit(parse_u64(&w.tx.gas_limit))
            .gas_price(parse_u128(&w.tx.gas_price))
            .kind(AlloyTxKind::Call(AlloyAddr::from(parse_fixed::<20>(&w.tx.to))))
            .value(AlloyU256::from_be_bytes(parse_fixed::<32>(&w.tx.value)))
            .data(AlloyBytes::from(parse_bytes(&w.tx.input)))
            .nonce(w.tx.nonce)
            .build()
            .map_err(|e| format!("{e:?}"))?;
        let mut db = CacheDB::<EmptyDB>::default();
        for acc in &w.accounts {
            let addr = AlloyAddr::from(parse_fixed::<20>(&acc.address));
            let code_bytes = AlloyBytes::from(parse_bytes(&acc.code));
            let mut info = RevmAccountInfo::default();
            info.balance = AlloyU256::from_be_bytes(parse_fixed::<32>(&acc.balance));
            info.nonce = acc.nonce;
            if !code_bytes.is_empty() {
                let bc = RevmBytecode::new_legacy(code_bytes);
                info.code_hash = bc.hash_slow();
                info.code = Some(bc);
            }
            db.insert_account_info(addr, info);
            for [k, v] in &acc.storage {
                let _ = db.insert_account_storage(
                    addr,
                    AlloyU256::from_be_bytes(parse_fixed::<32>(k)),
                    AlloyU256::from_be_bytes(parse_fixed::<32>(v)),
                );
            }
        }
        Ok(Box::new(PreparedRevm { cfg, block, tx, base_db: Arc::new(db) }))
    }
}

// ---------------- ethrex-levm backend ----------------
struct EmptyStore { chain_id: u64 }
impl EthrexDb for EmptyStore {
    fn get_account_state(&self, _: EthrexAddr) -> Result<AccountState, DatabaseError> { Ok(AccountState::default()) }
    fn get_storage_value(&self, _: EthrexAddr, _: H256) -> Result<EthrexU256, DatabaseError> { Ok(EthrexU256::zero()) }
    fn get_block_hash(&self, _: u64) -> Result<H256, DatabaseError> { Ok(H256::zero()) }
    fn get_chain_config(&self) -> Result<ChainConfig, DatabaseError> {
        Ok(ChainConfig { chain_id: self.chain_id, ..Default::default() })
    }
    fn get_account_code(&self, _: H256) -> Result<Code, DatabaseError> { Ok(Code::default()) }
    fn get_code_metadata(&self, _: H256) -> Result<CodeMetadata, DatabaseError> { Ok(CodeMetadata { length: 0 }) }
}

struct EthrexBackend;
struct PreparedEthrex {
    store: Arc<dyn EthrexDb>,
    cache: FxHashMap<EthrexAddr, EthrexAccount>,
    env: Environment,
    tx: EthrexTx,
}
impl PreparedWorkload for PreparedEthrex {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let mut db = GeneralizedDatabase::new_with_account_state(Arc::clone(&self.store), self.cache.clone());
        let t0 = Instant::now();
        let mut vm = VM::new(self.env.clone(), &mut db, &self.tx, LevmCallTracer::disabled(), VMType::L1, &NativeCrypto, None)
            .map_err(|e| format!("{e:?}"))?;
        let report = black_box(vm.stateless_execute()).map_err(|e| format!("{e:?}"))?;
        let dt = t0.elapsed().as_nanos() as u64;
        let ok = matches!(report.result, TxResult::Success);
        Ok((dt, ExecOutput::new(ok, report.gas_used, report.output.to_vec(), 0, 1)))
    }
}
impl EvmBackend for EthrexBackend {
    fn id(&self) -> &str { "ethrex-levm" }
    fn config_group(&self) -> &str { "interpreter-nocache" }
    fn keccak_cache(&self) -> bool { false }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let fork = match w.hardfork.as_str() {
            "OSAKA" => Fork::Osaka,
            "CANCUN" => Fork::Cancun,
            o => return Err(format!("unsupported fork {o}")),
        };
        let mut cache = FxHashMap::default();
        for acc in &w.accounts {
            let addr = EthrexAddr::from(parse_fixed::<20>(&acc.address));
            let code = Code::from_bytecode(EthrexBytes::from(parse_bytes(&acc.code)), &NativeCrypto);
            let mut storage = FxHashMap::default();
            for [k, v] in &acc.storage {
                let val_hex = trim_hex(v);
                let val = if val_hex.is_empty() { EthrexU256::zero() } else { EthrexU256::from_str_radix(val_hex, 16).unwrap() };
                storage.insert(H256::from(parse_fixed::<32>(k)), val);
            }
            let bal_hex = trim_hex(&acc.balance);
            let bal = if bal_hex.is_empty() { EthrexU256::zero() } else { EthrexU256::from_str_radix(bal_hex, 16).unwrap() };
            cache.insert(addr, EthrexAccount::new(bal, code, acc.nonce, storage));
        }
        let chain_id = parse_u64(&w.block.chain_id);
        let env = Environment {
            origin: EthrexAddr::from(parse_fixed::<20>(&w.tx.caller)),
            gas_limit: parse_u64(&w.tx.gas_limit),
            config: EVMConfig::new(fork, Default::default()),
            block_number: parse_u64(&w.block.number),
            coinbase: EthrexAddr::from(parse_fixed::<20>(&w.block.coinbase)),
            timestamp: parse_u64(&w.block.timestamp),
            prev_randao: Some(H256::from(parse_fixed::<32>(&w.block.prevrandao))),
            chain_id: EthrexU256::from(chain_id),
            base_fee_per_gas: EthrexU256::from(parse_u64(&w.block.basefee)),
            gas_price: EthrexU256::from(parse_u128(&w.tx.gas_price)),
            block_gas_limit: parse_u64(&w.block.gas_limit),
            tx_nonce: w.tx.nonce,
            ..Environment::default()
        };
        let tx = EthrexTx::LegacyTransaction(LegacyTransaction {
            nonce: w.tx.nonce,
            gas_price: EthrexU256::from(parse_u128(&w.tx.gas_price)),
            gas: parse_u64(&w.tx.gas_limit),
            to: EthrexTxKind::Call(EthrexAddr::from(parse_fixed::<20>(&w.tx.to))),
            value: EthrexU256::from_big_endian(&parse_fixed::<32>(&w.tx.value)),
            data: EthrexBytes::from(parse_bytes(&w.tx.input)),
            ..Default::default()
        });
        Ok(Box::new(PreparedEthrex {
            store: Arc::new(EmptyStore { chain_id }),
            cache,
            env,
            tx,
        }))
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
        Box::new(GuillotineBackend::new("guillotine-t0-fast-nocache", "ablation-t0", GuillotineMode::T0Cold, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-t1-nofusion-nocache", "ablation-nofusion", GuillotineMode::T1NoFusionNoCache, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-t1-fast-nocache", "interpreter-nocache", GuillotineMode::T1FusedNoCache, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-t1-safe-nocache", "release-safe", GuillotineMode::T1FusedNoCache, Arc::clone(&lib_safe))),
        Box::new(Evm2Backend),
        Box::new(RevmBackend),
        Box::new(EthrexBackend),
    ];

    let report = run_suite("rust-in-process-uncached", false, &backends, &workloads, &RunOpts::default())
        .expect("uncached suite failed");
    fs::write(out_path, serde_json::to_string_pretty(&report).unwrap() + "\n").expect("write out");
    eprintln!("[rust-in-process-uncached] ALL {} fixtures x {} engines 100% PARITY PASSED -> {out_path}", report.fixture_count, report.engine_count);
}
