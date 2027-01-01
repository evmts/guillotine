#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

mod replay;

use alloy_consensus::{
    TxEip1559, TxEip2930, TxEip4844, TxEip7702, TxLegacy, transaction::Recovered,
};
use alloy_eips::{
    eip2930::{AccessList, AccessListItem},
    eip7702::{Authorization, SignedAuthorization},
    eip7840::BlobParams,
};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, ExecutedTx, Precompiles, SpecId,
    bytecode::Bytecode,
    env::BlockEnvExt,
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{
        AccountInfo, BEACON_ROOTS_ADDRESS, DynDatabase, EmptyDB, HISTORY_STORAGE_ADDRESS, SystemTx,
    },
};
use replay::{Account, Block, Bundle, EngineOpts, Replay, Result, Slot, Transaction};
use std::{collections::HashMap, rc::Rc};

#[cfg(feature = "jit")]
use alloy_primitives::map::B256Map;
#[cfg(feature = "jit")]
use evm2::{
    InterpreterRunner,
    interpreter::{InstrStop, Interpreter},
};
#[cfg(feature = "jit")]
use evm2_jit_context::{EvmCompilerFn, can_run_compiled};
#[cfg(feature = "jit")]
use evm2_jit_runtime::{
    EvmCompiler, OptimizationLevel,
    evm2_evm::JitInterpreterRunner,
    runtime::{JitBackend, RuntimeConfig, RuntimeTuning},
};
#[cfg(feature = "jit")]
use serde::Deserialize;
#[cfg(feature = "jit")]
use std::{collections::HashSet, fs, sync::Arc};

const SPEC: SpecId = SpecId::OSAKA;

struct PreparedBlock {
    env: BlockEnvExt,
    transactions: Vec<RecoveredTxEnvelope>,
}

/// Mainnet activation times of the blob-parameter-only forks (EIP-7892) that follow Osaka.
const BPO1_TIMESTAMP: u64 = 1_765_290_071;
const BPO2_TIMESTAMP: u64 = 1_767_747_671;

/// Blob schedule in force at `timestamp`. `Bundle::load` only accepts Osaka mainnet bundles.
fn blob_params(timestamp: u64) -> BlobParams {
    if timestamp >= BPO2_TIMESTAMP {
        BlobParams::bpo2()
    } else if timestamp >= BPO1_TIMESTAMP {
        BlobParams::bpo1()
    } else {
        BlobParams::osaka()
    }
}

fn prepare_block(block: &Block) -> Result<PreparedBlock> {
    let env = BlockEnvExt {
        number: U256::from(block.number),
        beneficiary: block.coinbase,
        timestamp: U256::from(block.timestamp),
        gas_limit: U256::from(block.gas_limit),
        basefee: block.base_fee,
        prevrandao: U256::from_be_bytes(block.prev_randao.0),
        blob_basefee: U256::from(blob_params(block.timestamp).calc_blob_fee(block.excess_blob_gas)),
        ..Default::default()
    };
    let transactions = block
        .transactions
        .iter()
        .map(prepare_tx)
        .collect::<Result<_>>()?;
    Ok(PreparedBlock { env, transactions })
}

fn prepare_tx(tx: &Transaction) -> Result<RecoveredTxEnvelope> {
    let to = tx.to.map_or(TxKind::Create, TxKind::Call);
    let access_list = || {
        AccessList(
            tx.access_list
                .iter()
                .map(|entry| AccessListItem {
                    address: entry.address,
                    storage_keys: entry.storage_keys.clone(),
                })
                .collect(),
        )
    };
    let target = || tx.to.ok_or("blob or set-code transaction has no recipient");
    let envelope = match tx.r#type {
        0 => TxEnvelope::Legacy(TxLegacy {
            chain_id: Some(1),
            nonce: tx.nonce,
            gas_price: tx.gas_price.try_into()?,
            gas_limit: tx.gas,
            to,
            value: tx.value,
            input: tx.input.clone(),
        }),
        1 => TxEnvelope::Eip2930(TxEip2930 {
            chain_id: 1,
            nonce: tx.nonce,
            gas_price: tx.gas_price.try_into()?,
            gas_limit: tx.gas,
            to,
            value: tx.value,
            input: tx.input.clone(),
            access_list: access_list(),
        }),
        2 => TxEnvelope::Eip1559(TxEip1559 {
            chain_id: 1,
            nonce: tx.nonce,
            gas_limit: tx.gas,
            max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
            to,
            value: tx.value,
            input: tx.input.clone(),
            access_list: access_list(),
        }),
        3 => TxEnvelope::Eip4844(
            TxEip4844 {
                chain_id: 1,
                nonce: tx.nonce,
                gas_limit: tx.gas,
                max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
                max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
                to: target()?,
                value: tx.value,
                input: tx.input.clone(),
                access_list: access_list(),
                blob_versioned_hashes: tx.blob_versioned_hashes.clone(),
                max_fee_per_blob_gas: tx.max_fee_per_blob_gas.try_into()?,
            }
            .into(),
        ),
        4 => TxEip7702 {
            chain_id: 1,
            nonce: tx.nonce,
            gas_limit: tx.gas,
            max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
            to: target()?,
            value: tx.value,
            input: tx.input.clone(),
            access_list: access_list(),
            authorization_list: tx
                .authorization_list
                .iter()
                .map(|auth| {
                    SignedAuthorization::new_unchecked(
                        Authorization {
                            chain_id: auth.chain_id,
                            address: auth.address,
                            nonce: auth.nonce,
                        },
                        auth.y_parity,
                        auth.r,
                        auth.s,
                    )
                })
                .collect(),
        }
        .into(),
        kind => return Err(format!("unsupported transaction type {kind}").into()),
    };
    Ok(Recovered::new_unchecked(envelope, tx.from))
}

/// Stream mode: bytecode objects (and the analysis cached inside them) persist across bundles,
/// keyed by code hash, like a node's code cache.
fn cached_bytecodes(raw_codes: &[Bytes], cache: &mut HashMap<B256, Bytecode>) -> Rc<[(B256, Bytecode)]> {
    raw_codes
        .iter()
        .map(|raw| {
            let code = Bytecode::from_stored(raw.clone());
            let hash = code.hash_slow();
            (hash, cache.entry(hash).or_insert(code).clone())
        })
        .collect()
}

/// Engine state that outlives one bundle in stream mode.
#[derive(Default)]
struct Persistent {
    codes: HashMap<B256, Bytecode>,
    #[cfg(feature = "jit")]
    jit_backend: Option<JitBackend>,
}

/// Blocks until the JIT backend has no queued lookup events, control commands or in-flight
/// compiles, observed idle for 2 ms in a row (longer than evm2-jit's event-drain tick at 1 ms, so
/// an event popped but not yet dispatched cannot read as idle). evm2-jit has no wait-for-idle
/// API; this polls its stats.
#[cfg(feature = "jit")]
fn wait_jit_idle(backend: &JitBackend) {
    use std::time::{Duration, Instant};
    let mut idle_since: Option<Instant> = None;
    loop {
        let s = backend.stats();
        if s.pending_jobs == 0 && s.events_queued == 0 && s.command_queue_len == 0 {
            let since = *idle_since.get_or_insert_with(Instant::now);
            if since.elapsed() >= Duration::from_millis(2) {
                return;
            }
        } else {
            idle_since = None;
        }
        std::thread::sleep(Duration::from_micros(100));
    }
}

fn bytecodes(raw_codes: &[Bytes]) -> Rc<[(B256, Bytecode)]> {
    raw_codes
        .iter()
        .map(|raw| {
            let code = Bytecode::from_stored(raw.clone());
            (code.hash_slow(), code)
        })
        .collect()
}

#[cfg(feature = "jit")]
#[derive(Deserialize)]
struct UltraRealisticContract {
    address: Address,
}

#[cfg(feature = "jit")]
#[derive(Deserialize)]
struct UltraRealisticList {
    contracts: Vec<UltraRealisticContract>,
}

#[cfg(feature = "jit")]
#[derive(Clone, Debug)]
struct AotJitRunner {
    functions: Arc<B256Map<EvmCompilerFn>>,
    fallback: Option<JitInterpreterRunner>,
}

#[cfg(feature = "jit")]
impl InterpreterRunner<BaseEvmTypes> for AotJitRunner {
    fn run<'frame, 'host>(
        &self,
        interpreter: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        if can_run_compiled(interpreter) {
            if let Some(&func) = self.functions.get(&interpreter.original_bytecode_hash()) {
                interpreter.prepare_run(host);
                return Some(unsafe { func.call_with_interpreter(interpreter) });
            }
        }
        self.fallback
            .as_ref()
            .and_then(|runner| runner.run(interpreter, host))
    }
}

#[cfg(feature = "jit")]
fn parse_jit_opt(s: &str) -> Result<OptimizationLevel> {
    Ok(match s {
        "none" | "0" => OptimizationLevel::None,
        "less" | "1" => OptimizationLevel::Less,
        "default" | "2" => OptimizationLevel::Default,
        "aggressive" | "3" => OptimizationLevel::Aggressive,
        other => return Err(format!("unknown --jit-opt: {other}").into()),
    })
}

struct Engine {
    evm: Evm<'static, BaseEvmTypes>,
    blocks: Rc<[PreparedBlock]>,
    codes: Rc<[(B256, Bytecode)]>,
    #[cfg(feature = "jit")]
    jit: Option<JitBackend>,
}

impl Engine {
    fn system_call(&mut self, target: Address, data: Bytes, checked: bool) -> Result<()> {
        let outcome = self
            .evm
            .system_call(SystemTx::new(target, data))
            .map(ExecutedTx::commit)
            .map_err(|err| format!("system call {target}: {err:?}"))?;
        if checked && !outcome.is_success() {
            return Err(format!("system call {target} failed").into());
        }
        Ok(())
    }
}

impl Replay for Engine {
    fn seed_account(&mut self, account: &Account) -> Result<()> {
        let (hash, code) = &self.codes[account.code_id];
        let mut info = AccountInfo::default();
        info.balance = account.balance;
        info.nonce = account.nonce;
        info.code_hash = *hash;
        info.code = Some(code.clone());
        self.evm
            .overlay_db_mut()
            .insert_account_info(&account.address, info);
        Ok(())
    }

    fn seed_slot(&mut self, slot: Slot) -> Result<()> {
        self.evm
            .overlay_db_mut()
            .insert_account_storage(&slot.address, &slot.key, &slot.value);
        Ok(())
    }

    fn has_seen_account(&self, address: Address) -> bool {
        self.evm.overlay_db().cache.accounts.contains_key(&address)
    }

    fn slot_value(&mut self, slot: Slot) -> Result<U256> {
        Ok(self
            .evm
            .state_mut()
            .read_committed_storage(&slot.address, &slot.key)?)
    }

    fn start_block(&mut self, index: usize, block: &Block) -> Result<()> {
        self.evm
            .overlay_db_mut()
            .insert_block_hash(&U256::from(block.number - 1), &block.parent_hash);
        self.evm.set_block(self.blocks[index].env);
        self.system_call(
            BEACON_ROOTS_ADDRESS,
            Bytes::copy_from_slice(block.parent_beacon_block_root.as_slice()),
            false,
        )?;
        self.system_call(
            HISTORY_STORAGE_ADDRESS,
            Bytes::copy_from_slice(block.parent_hash.as_slice()),
            false,
        )
    }

    fn transact(&mut self, block: usize, tx: usize) -> Result<(bool, u64)> {
        let outcome = self
            .evm
            .transact(&self.blocks[block].transactions[tx])
            .map(ExecutedTx::commit)
            .map_err(|err| format!("{err:?}"))?;
        Ok((outcome.is_success(), outcome.tx_gas_used()))
    }

    fn finish_block(&mut self, block: &Block) -> Result<()> {
        let db = self.evm.overlay_db_mut();
        for withdrawal in &block.withdrawals {
            if withdrawal.amount_gwei != 0 {
                let mut info = db.get_account(&withdrawal.address)?.unwrap_or_default();
                info.balance += U256::from(withdrawal.amount_gwei) * U256::from(1_000_000_000u64);
                db.insert_account_info(&withdrawal.address, info);
            }
        }
        db.insert_block_hash(&U256::from(block.number), &block.hash);
        self.system_call(replay::WITHDRAWAL_QUEUE, Bytes::new(), true)?;
        self.system_call(replay::CONSOLIDATION_QUEUE, Bytes::new(), true)?;
        Ok(())
    }

    fn drain_background(&mut self) {
        #[cfg(feature = "jit")]
        if let Some(backend) = &self.jit {
            wait_jit_idle(backend);
        }
    }
}

fn prepare(
    bundle: &Bundle,
    opts: &EngineOpts,
    persistent: &mut Persistent,
    stream: bool,
) -> Result<impl FnMut(bool) -> Engine + use<>> {
    let blocks: Rc<[PreparedBlock]> = bundle
        .blocks
        .iter()
        .map(prepare_block)
        .collect::<Result<_>>()?;
    let discovery_codes = bytecodes(&bundle.codes);
    let timed_codes = if stream {
        cached_bytecodes(&bundle.codes, &mut persistent.codes)
    } else {
        bytecodes(&bundle.codes)
    };
    let ancestor_hashes: Rc<[(U256, B256)]> = bundle
        .ancestor_hashes
        .iter()
        .map(|(&number, &hash)| (U256::from(number), hash))
        .collect();
    let tx_registry = ethereum_tx_registry(SPEC);
    let _ = Precompiles::<BaseEvmTypes>::base(SPEC);

    #[cfg(not(feature = "jit"))]
    if opts.jit || opts.ultrarealistic.is_some() {
        return Err("JIT / Ultra-Realistic mode requires building blocks-evm2 with --features jit".into());
    }

    #[cfg(feature = "jit")]
    let jit_backend: Option<JitBackend> = if !opts.jit {
        None
    } else if let Some(backend) = &persistent.jit_backend {
        Some(backend.clone())
    } else {
        let mut tuning = RuntimeTuning::default();
        tuning.jit_hot_threshold = opts.jit_threshold;
        tuning.jit_worker_count = opts.jit_workers;
        tuning.jit_opt_level = parse_jit_opt(&opts.jit_opt)?;
        if let Some(max_bytes) = opts.jit_max_bytes {
            tuning.jit_max_bytecode_len = max_bytes;
        }
        let config = RuntimeConfig {
            enabled: true,
            blocking: opts.jit_blocking,
            single_error: true,
            tuning,
            ..Default::default()
        }
        .with_env_overrides()?;
        let backend = JitBackend::new(config)?;
        persistent.jit_backend = Some(backend.clone());
        Some(backend)
    };

    #[cfg(feature = "jit")]
    let mut _aot_compiler_guard = None;
    #[cfg(feature = "jit")]
    let aot_functions: Option<Arc<B256Map<EvmCompilerFn>>> = if let Some(ref list_path) = opts.ultrarealistic {
        let list: UltraRealisticList = serde_json::from_str(&fs::read_to_string(list_path)?)?;
        let canonical: HashSet<Address> = list.contracts.into_iter().map(|c| c.address).collect();
        let mut target_code_ids: HashSet<usize> = HashSet::new();
        for acc in &bundle.accounts {
            if acc.code_id != 0 && canonical.contains(&acc.address) {
                target_code_ids.insert(acc.code_id);
            }
        }
        let mut compiler = EvmCompiler::new_llvm(false)?;
        compiler.set_opt_level(parse_jit_opt(&opts.jit_opt)?);
        let mut funcs = B256Map::default();
        let t0 = std::time::Instant::now();
        for code_id in target_code_ids {
            let raw = &bundle.codes[code_id];
            if raw.is_empty() {
                continue;
            }
            let (hash, _) = &timed_codes[code_id];
            if funcs.contains_key(hash) {
                continue;
            }
            let name = format!("aot_{hash:x}_{SPEC:?}");
            match unsafe { compiler.jit(&name, raw.as_ref(), SPEC) } {
                Ok(func) => {
                    compiler.clear_ir()?;
                    funcs.insert(*hash, func);
                }
                Err(err) => {
                    eprintln!("ultra-realistic AOT skip {hash:x}: {err:?}");
                    let _ = compiler.clear_ir();
                }
            }
        }
        eprintln!(
            "evm2 ultra-realistic AOT: pre-compiled {} canonical contracts in {:.1} ms",
            funcs.len(),
            t0.elapsed().as_secs_f64() * 1000.0
        );
        _aot_compiler_guard = Some(compiler);
        Some(Arc::new(funcs))
    } else {
        None
    };

    Ok(move |discovery| {
        #[cfg(feature = "jit")]
        let _keep_alive = &_aot_compiler_guard;
        // Overlay directly over EmptyDB (zero double-layer InMemoryDB indirection, -80 MiB RSS).
        let mut evm = Evm::new(
            SPEC,
            blocks[0].env,
            tx_registry.clone(),
            EmptyDB::default(),
            Precompiles::base(SPEC),
        );
        {
            let overlay = evm.overlay_db_mut();
            for &(number, hash) in ancestor_hashes.iter() {
                overlay.insert_block_hash(&number, &hash);
            }
        }
        #[cfg(feature = "jit")]
        let timed_jit = if discovery { None } else { jit_backend.clone() };
        #[cfg(feature = "jit")]
        if !discovery {
            match (&aot_functions, &jit_backend) {
                (Some(funcs), Some(backend)) => {
                    evm.set_interpreter_runner(AotJitRunner {
                        functions: Arc::clone(funcs),
                        fallback: Some(JitInterpreterRunner::new(backend.clone())),
                    });
                }
                (Some(funcs), None) => {
                    evm.set_interpreter_runner(AotJitRunner {
                        functions: Arc::clone(funcs),
                        fallback: None,
                    });
                }
                (None, Some(backend)) => {
                    evm.set_interpreter_runner(JitInterpreterRunner::new(backend.clone()));
                }
                (None, None) => {}
            }
        }
        Engine {
            evm,
            blocks: Rc::clone(&blocks),
            // Each measured pass gets fresh state while reusing the cold pass's code analysis.
            codes: Rc::clone(if discovery {
                &discovery_codes
            } else {
                &timed_codes
            }),
            #[cfg(feature = "jit")]
            jit: timed_jit,
        }
    })
}

fn main() -> Result<()> {
    #[cfg(feature = "jit")]
    if let std::ops::ControlFlow::Break(()) =
        evm2_jit_runtime::runtime::maybe_run_jit_helper().map_err(|e| e.to_string())?
    {
        return Ok(());
    }
    let mut persistent = Persistent::default();
    replay::run("evm2", |bundle, opts, stream| prepare(bundle, opts, &mut persistent, stream))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blob_base_fee(timestamp: u64) -> U256 {
        let block = Block {
            number: 1,
            hash: B256::ZERO,
            parent_hash: B256::ZERO,
            timestamp,
            coinbase: Address::ZERO,
            gas_limit: 0,
            gas_used: 0,
            base_fee: U256::ZERO,
            prev_randao: B256::ZERO,
            excess_blob_gas: 23_369_342,
            blob_gas_used: 0,
            parent_beacon_block_root: B256::ZERO,
            withdrawals: Vec::new(),
            transactions: Vec::new(),
        };
        prepare_block(&block).unwrap().env.blob_basefee
    }

    #[test]
    fn blob_base_fee_follows_the_mainnet_bpo_schedule() {
        // floor(e^(excess / update_fraction)) for fractions 5007716, 8346193 and 11684671.
        for (timestamp, fee) in [
            (1_764_798_551, 106u64),
            (1_765_290_070, 106),
            (1_765_290_071, 16),
            (1_767_747_670, 16),
            (1_767_747_671, 7),
        ] {
            assert_eq!(blob_base_fee(timestamp), U256::from(fee), "timestamp {timestamp}");
        }
    }

    #[cfg(feature = "jit")]
    #[test]
    fn unknown_jit_opt_is_an_error() {
        assert!(matches!(parse_jit_opt("2"), Ok(OptimizationLevel::Default)));
        assert!(parse_jit_opt("fast").is_err());
    }
}
