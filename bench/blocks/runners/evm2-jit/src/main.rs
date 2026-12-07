#[cfg(feature = "mimalloc")]
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;
#[cfg(all(feature = "jemalloc", not(feature = "mimalloc")))]
#[global_allocator]
static GLOBAL: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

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
#[cfg(not(feature = "emptydb"))]
use evm2::evm::InMemoryDB;
use evm2::{
    BaseEvmTypes, Evm, ExecutedTx, Precompiles, SpecId,
    bytecode::Bytecode,
    env::BlockEnvExt,
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, BEACON_ROOTS_ADDRESS, DynDatabase, HISTORY_STORAGE_ADDRESS, SystemTx},
};
use evm2_jit_runtime::{
    OptimizationLevel,
    evm2_evm::JitInterpreterRunner,
    runtime::{JitBackend, RuntimeConfig, RuntimeTuning},
};
use replay::{Account, Block, Bundle, Replay, Result, Slot, Transaction};
use std::{collections::HashMap, rc::Rc, time::Duration};

static BACKEND: std::sync::Mutex<Option<JitBackend>> = std::sync::Mutex::new(None);

fn env_usize(name: &str) -> Option<usize> {
    std::env::var(name).ok().map(|v| v.parse().expect(name))
}

fn jit_backend() -> JitBackend {
    let mut slot = BACKEND.lock().unwrap();
    slot.get_or_insert_with(|| {
        // Tuned defaults for mainnet block replay (override via JIT_* env vars):
        // - 1 ms drain + 131,072 event channel eliminates the 68% dropped-event bug of upstream defaults (100 ms / 4096)
        // - threshold=64, 4 workers, Default opt level, no compiler recycle or idle eviction during replay
        let mut tuning = RuntimeTuning::default();
        tuning.channel_capacity = env_usize("JIT_CHAN_CAP").unwrap_or(131_072);
        tuning.max_events_per_drain = env_usize("JIT_MAX_DRAIN").unwrap_or(131_072);
        tuning.event_drain_interval =
            Duration::from_micros(env_usize("JIT_DRAIN_US").unwrap_or(1_000) as u64);
        tuning.jit_hot_threshold = env_usize("JIT_THRESHOLD").unwrap_or(64);
        tuning.jit_worker_count = env_usize("JIT_WORKERS").unwrap_or(4);
        tuning.jit_worker_queue_capacity = env_usize("JIT_WORKER_QCAP").unwrap_or(64);
        tuning.compiler_recycle_threshold = env_usize("JIT_RECYCLE").unwrap_or(0);
        if env_usize("JIT_NO_IDLE_EVICT") != Some(0) {
            tuning.idle_evict_duration = None;
        }
        if let Some(v) = env_usize("JIT_MAXLEN") {
            tuning.jit_max_bytecode_len = v;
        }
        if let Some(v) = env_usize("JIT_TIMEOUT_MS") {
            tuning.jit_timeout = Duration::from_millis(v as u64);
        }
        if let Some(v) = env_usize("JIT_MAX_PENDING") {
            tuning.jit_max_pending_jobs = v;
        }
        tuning.jit_opt_level = match std::env::var("JIT_OPT").as_deref() {
            Ok("none") => OptimizationLevel::None,
            Ok("less") => OptimizationLevel::Less,
            Ok("default") | Err(_) => OptimizationLevel::Default,
            Ok("aggressive") => OptimizationLevel::Aggressive,
            Ok(other) => panic!("invalid JIT_OPT={other}"),
        };
        let blocking = env_usize("JIT_BLOCKING") == Some(1);
        let single_error = env_usize("JIT_SINGLE_ERROR") != Some(0);
        let no_dedup = env_usize("JIT_NO_DEDUP") == Some(1);
        let no_dse = env_usize("JIT_NO_DSE") == Some(1);
        eprintln!("jit: blocking={blocking} single_error={single_error} no_dedup={no_dedup} no_dse={no_dse} {tuning:?}");
        let config = RuntimeConfig {
            enabled: true,
            blocking,
            single_error,
            no_dedup,
            no_dse,
            tuning,
            ..Default::default()
        }
        .with_env_overrides()
        .expect("jit env");
        eprintln!("jit: mode={:?}", config.jit_mode);
        JitBackend::new(config).expect("jit backend")
    })
    .clone()
}

/// Blocks until the JIT backend has no queued lookup events, control commands or in-flight
/// compiles, observed idle for 2 ms in a row (longer than the 1 ms default event-drain tick, so an
/// event popped but not yet dispatched cannot read as idle). evm2-jit has no wait-for-idle API;
/// this polls its stats.
fn wait_jit_idle() {
    let Some(backend) = BACKEND.lock().unwrap().clone() else { return };
    let mut idle_since: Option<std::time::Instant> = None;
    loop {
        let s = backend.stats();
        if s.pending_jobs == 0 && s.events_queued == 0 && s.command_queue_len == 0 {
            let since = *idle_since.get_or_insert_with(std::time::Instant::now);
            if since.elapsed() >= Duration::from_millis(2) {
                return;
            }
        } else {
            idle_since = None;
        }
        std::thread::sleep(Duration::from_micros(100));
    }
}

pub fn on_pass_end(pass_idx: usize) {
    if let Some(backend) = BACKEND.lock().unwrap().as_ref() {
        eprintln!("jit pass[{pass_idx}] stats: {:?}", backend.stats());
        if env_usize("JIT_WAIT_DRAIN") == Some(1) {
            let start = std::time::Instant::now();
            loop {
                let s = backend.stats();
                if s.pending_jobs == 0 && s.events_queued == 0 {
                    break;
                }
                if start.elapsed() > Duration::from_secs(120) {
                    eprintln!("jit wait drain timed out: {s:?}");
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            eprintln!(
                "jit pass[{pass_idx}] drained in {:.1}ms: {:?}",
                start.elapsed().as_secs_f64() * 1000.0,
                backend.stats()
            );
        }
    }
}

const SPEC: SpecId = SpecId::OSAKA;

struct PreparedBlock {
    env: BlockEnvExt,
    transactions: Vec<RecoveredTxEnvelope>,
}

fn prepare_block(block: &Block) -> Result<PreparedBlock> {
    let env = BlockEnvExt {
        number: U256::from(block.number),
        beneficiary: block.coinbase,
        timestamp: U256::from(block.timestamp),
        gas_limit: U256::from(block.gas_limit),
        basefee: block.base_fee,
        prevrandao: U256::from_be_bytes(block.prev_randao.0),
        blob_basefee: U256::from(BlobParams::bpo2().calc_blob_fee(block.excess_blob_gas)),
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

fn bytecodes(raw_codes: &[Bytes]) -> Rc<[(B256, Bytecode)]> {
    raw_codes
        .iter()
        .map(|raw| {
            let code = Bytecode::from_stored(raw.clone());
            (code.hash_slow(), code)
        })
        .collect()
}

struct Engine {
    evm: Evm<'static, BaseEvmTypes>,
    blocks: Rc<[PreparedBlock]>,
    codes: Rc<[(B256, Bytecode)]>,
    jit: bool,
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
        if self.jit {
            wait_jit_idle();
        }
    }
}

fn prepare(
    bundle: &Bundle,
    code_cache: Option<&mut HashMap<B256, Bytecode>>,
) -> Result<impl FnMut(bool) -> Engine + use<>> {
    let blocks: Rc<[PreparedBlock]> = bundle
        .blocks
        .iter()
        .map(prepare_block)
        .collect::<Result<_>>()?;
    let discovery_codes = bytecodes(&bundle.codes);
    let timed_codes = match code_cache {
        Some(cache) => cached_bytecodes(&bundle.codes, cache),
        None => bytecodes(&bundle.codes),
    };
    let ancestors: Vec<(U256, B256)> = bundle
        .ancestor_hashes
        .iter()
        .map(|(&number, hash)| (U256::from(number), *hash))
        .collect();
    let disable_jit = env_usize("JIT_DISABLE") == Some(1);
    Ok(move |discovery| {
        #[cfg(not(feature = "emptydb"))]
        let mut evm = {
            let mut db = InMemoryDB::default();
            for (number, hash) in &ancestors {
                db.insert_block_hash(number, hash);
            }
            Evm::new(SPEC, blocks[0].env, ethereum_tx_registry(SPEC), db, Precompiles::base(SPEC))
        };
        #[cfg(feature = "emptydb")]
        let mut evm = {
            let mut evm = Evm::new(
                SPEC,
                blocks[0].env,
                ethereum_tx_registry(SPEC),
                evm2::evm::EmptyDB::default(),
                Precompiles::base(SPEC),
            );
            for (number, hash) in &ancestors {
                evm.overlay_db_mut().insert_block_hash(number, hash);
            }
            evm
        };
        // Discovery runs on the interpreter so the first timed pass pays every JIT compile.
        let jit = !discovery && !disable_jit;
        if jit {
            evm.set_interpreter_runner(JitInterpreterRunner::new(jit_backend()));
        }
        Engine {
            evm,
            blocks: Rc::clone(&blocks),
            codes: Rc::clone(if discovery { &discovery_codes } else { &timed_codes }),
            jit,
        }
    })
}

fn main() -> Result<()> {
    if let std::ops::ControlFlow::Break(()) =
        evm2_jit_runtime::runtime::maybe_run_jit_helper().map_err(|e| e.to_string())?
    {
        return Ok(());
    }
    #[cfg(feature = "kc")]
    {
        let default = if cfg!(feature = "kc21") { 21u32 } else { 17u32 };
        let log2 = match std::env::var("FABLE_KC_LOG2") {
            Ok(value) if value == "0" || value.eq_ignore_ascii_case("off") => None,
            Ok(value) => Some(value.parse::<u32>()?),
            Err(_) => Some(default),
        };
        if let Some(log2) = log2 {
            assert!(alloy_primitives::utils::init_keccak_cache(1usize << log2));
        }
    }
    // Stream mode's persistent bytecode cache; single-bundle mode never touches it.
    let mut code_cache = HashMap::new();
    let result = replay::run("evm2", |bundle, stream| prepare(bundle, stream.then_some(&mut code_cache)));
    if let Some(backend) = BACKEND.lock().unwrap().take() {
        eprintln!("jit stats: {:?}", backend.stats());
        drop(backend);
    }
    use std::io::Write;
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().flush();
    #[cfg(feature = "profgen")]
    unsafe {
        __llvm_profile_write_file();
    }
    if env_usize("JIT_NORMAL_EXIT") == Some(1) {
        return result;
    }
    let code = match &result {
        Ok(()) => 0,
        Err(err) => {
            eprintln!("Error: {err}");
            1
        }
    };
    unsafe { _exit(code) }
}

unsafe extern "C" {
    fn _exit(code: i32) -> !;
    #[cfg(feature = "profgen")]
    fn __llvm_profile_write_file() -> i32;
}
