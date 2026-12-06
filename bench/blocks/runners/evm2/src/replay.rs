use alloy_primitives::{Address, B256, Bytes, U256, address};
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use std::{
    collections::HashMap,
    env, fs,
    io::BufReader,
    path::PathBuf,
    process::Command,
    time::Instant,
};

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub const WITHDRAWAL_QUEUE: Address = address!("00000961ef480eb55e80d19ad83579a64c007002");
pub const CONSOLIDATION_QUEUE: Address = address!("0000bbddc7ce488642fb579f8b00f3a590007251");

fn hex_or_default<'de, D: Deserializer<'de>, T: DeserializeOwned + Default>(
    deserializer: D,
) -> std::result::Result<T, D::Error> {
    let text = String::deserialize(deserializer)?;
    if text.is_empty() {
        return Ok(T::default());
    }
    T::deserialize(serde::de::value::StringDeserializer::new(text))
}

fn destination<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<Address>, D::Error> {
    let text = String::deserialize(deserializer)?;
    if text.is_empty() {
        Ok(None)
    } else {
        text.parse().map(Some).map_err(serde::de::Error::custom)
    }
}

#[derive(Deserialize)]
pub struct Access {
    pub address: Address,
    pub storage_keys: Vec<B256>,
}

#[derive(Deserialize)]
pub struct Authorization {
    pub chain_id: U256,
    pub address: Address,
    pub nonce: u64,
    pub y_parity: u8,
    pub r: U256,
    pub s: U256,
}

#[derive(Deserialize)]
pub struct Transaction {
    pub r#type: u8,
    pub from: Address,
    #[serde(deserialize_with = "destination")]
    pub to: Option<Address>,
    pub nonce: u64,
    pub gas: u64,
    #[serde(deserialize_with = "hex_or_default")]
    pub gas_price: U256,
    #[serde(deserialize_with = "hex_or_default")]
    pub max_fee_per_gas: U256,
    #[serde(deserialize_with = "hex_or_default")]
    pub max_priority_fee_per_gas: U256,
    #[serde(deserialize_with = "hex_or_default")]
    pub max_fee_per_blob_gas: U256,
    pub value: U256,
    pub input: Bytes,
    pub access_list: Vec<Access>,
    pub blob_versioned_hashes: Vec<B256>,
    pub authorization_list: Vec<Authorization>,
    pub expected_gas_used: u64,
    pub expected_status: bool,
}

#[derive(Deserialize)]
pub struct Withdrawal {
    pub address: Address,
    pub amount_gwei: u64,
}

#[derive(Deserialize)]
pub struct Block {
    pub number: u64,
    pub hash: B256,
    pub parent_hash: B256,
    pub timestamp: u64,
    pub coinbase: Address,
    pub gas_limit: u64,
    pub gas_used: u64,
    pub base_fee: U256,
    pub prev_randao: B256,
    pub excess_blob_gas: u64,
    #[allow(dead_code)] // LEVM uses both blob header fields.
    pub blob_gas_used: u64,
    pub parent_beacon_block_root: B256,
    pub withdrawals: Vec<Withdrawal>,
    pub transactions: Vec<Transaction>,
}

#[derive(Deserialize)]
pub struct Account {
    pub address: Address,
    pub balance: U256,
    pub nonce: u64,
    pub code_id: usize,
    first_block: usize,
    first_tx: usize,
    exact_pre_start: bool,
    storage: Vec<(U256, U256, usize, usize)>,
}

#[derive(Deserialize)]
pub struct Bundle {
    chain_id: u64,
    hardfork: String,
    start_block: u64,
    end_block: u64,
    block_count: usize,
    total_transactions: usize,
    total_gas_used: u64,
    pub ancestor_hashes: HashMap<u64, B256>,
    pub codes: Vec<Bytes>,
    pub accounts: Vec<Account>,
    pub blocks: Vec<Block>,
}

pub struct EngineOpts {
    pub jit: bool,
    pub jit_threshold: usize,
    pub jit_workers: usize,
    pub jit_opt: String,
    pub jit_max_bytes: Option<usize>,
    pub jit_blocking: bool,
    pub ultrarealistic: Option<PathBuf>,
}

impl Default for EngineOpts {
    fn default() -> Self {
        Self {
            jit: false,
            jit_threshold: 256,
            jit_workers: 4,
            jit_opt: "default".into(),
            jit_max_bytes: None,
            jit_blocking: false,
            ultrarealistic: None,
        }
    }
}

struct Options {
    bundle: PathBuf,
    iterations: usize,
    warmup: usize,
    json: Option<PathBuf>,
    isolate_discovery: bool,
    dump_prestate: Option<PathBuf>,
    engine: EngineOpts,
}

impl Options {
    fn parse() -> Result<Self> {
        let mut opts = Self {
            bundle: ".cache/mainnet-blocks/26498000-26498099.json".into(),
            iterations: 5,
            warmup: 1,
            json: None,
            isolate_discovery: cfg!(feature = "kc"),
            dump_prestate: None,
            engine: EngineOpts::default(),
        };
        let mut args = env::args().skip(1);
        while let Some(flag) = args.next() {
            match flag.as_str() {
                "--jit" => opts.engine.jit = true,
                "--jit-blocking" => {
                    opts.engine.jit = true;
                    opts.engine.jit_blocking = true;
                }
                "--isolate-discovery" => opts.isolate_discovery = true,
                "--no-isolate-discovery" => opts.isolate_discovery = false,
                _ => {
                    let value = args
                        .next()
                        .ok_or_else(|| format!("missing value for {flag}"))?;
                    match flag.as_str() {
                        "--bundle" => opts.bundle = value.into(),
                        "--iterations" => opts.iterations = value.parse()?,
                        "--warmup" => opts.warmup = value.parse()?,
                        "--json" => opts.json = Some(value.into()),
                        "--dump-prestate" => opts.dump_prestate = Some(value.into()),
                        "--jit-threshold" => {
                            opts.engine.jit = true;
                            opts.engine.jit_threshold = value.parse()?;
                        }
                        "--jit-workers" => {
                            opts.engine.jit = true;
                            opts.engine.jit_workers = value.parse()?;
                        }
                        "--jit-opt" => {
                            opts.engine.jit = true;
                            opts.engine.jit_opt = value;
                        }
                        "--jit-max-bytes" => {
                            opts.engine.jit = true;
                            opts.engine.jit_max_bytes = Some(value.parse()?);
                        }
                        "--ultrarealistic" => {
                            opts.engine.ultrarealistic = Some(value.into());
                        }
                        _ => return Err(format!("unknown argument: {flag}").into()),
                    }
                }
            }
        }
        if opts.iterations == 0 && opts.dump_prestate.is_none() {
            return Err("--iterations must be positive".into());
        }
        Ok(opts)
    }
}

impl Bundle {
    fn load(path: &PathBuf) -> Result<Self> {
        let bundle: Self = serde_json::from_reader(BufReader::new(fs::File::open(path)?))?;
        if bundle.chain_id != 1 || bundle.hardfork != "OSAKA" {
            return Err("expected an Osaka mainnet bundle".into());
        }
        if bundle.blocks.is_empty()
            || bundle.blocks.len() != bundle.block_count
            || bundle.blocks.first().map(|block| block.number) != Some(bundle.start_block)
            || bundle.blocks.last().map(|block| block.number) != Some(bundle.end_block)
            || bundle.blocks.windows(2).any(|pair| {
                pair[0].number.checked_add(1) != Some(pair[1].number)
                    || pair[0].hash != pair[1].parent_hash
            })
        {
            return Err("bundle block range is inconsistent".into());
        }
        if bundle
            .accounts
            .iter()
            .any(|account| account.code_id >= bundle.codes.len())
        {
            return Err("bundle contains an invalid account code ID".into());
        }
        Ok(bundle)
    }
}

#[derive(Clone, Copy, Serialize, Deserialize)]
pub struct Slot {
    pub address: Address,
    pub key: U256,
    pub value: U256,
}

#[derive(Default)]
struct Seeds {
    account_indices: Vec<usize>,
    slots: Vec<Slot>,
}

#[derive(Serialize, Deserialize)]
struct SerializedSeeds {
    account_indices: Vec<usize>,
    slots: Vec<Slot>,
}

type Coordinates = (usize, usize);

fn partition_seeds(bundle: &Bundle) -> (Seeds, HashMap<Coordinates, Seeds>) {
    let mut prestate = Seeds::default();
    let mut later: HashMap<_, Seeds> = HashMap::new();
    for (idx, account) in bundle.accounts.iter().enumerate() {
        if !account.balance.is_zero() || account.nonce != 0 || account.code_id != 0 {
            let first = (account.first_block, account.first_tx);
            if account.exact_pre_start || first == (0, 0) {
                prestate.account_indices.push(idx);
            } else {
                later.entry(first).or_default().account_indices.push(idx);
            }
        }
        for &(key, value, block, tx) in &account.storage {
            if value.is_zero() {
                continue;
            }
            let slot = Slot {
                address: account.address,
                key,
                value,
            };
            if (block, tx) == (0, 0) {
                prestate.slots.push(slot);
            } else {
                later.entry((block, tx)).or_default().slots.push(slot);
            }
        }
    }
    (prestate, later)
}

pub trait Replay {
    fn seed_account(&mut self, account: &Account) -> Result<()>;
    fn seed_slot(&mut self, slot: Slot) -> Result<()>;
    fn has_seen_account(&self, address: Address) -> bool;
    fn slot_value(&mut self, slot: Slot) -> Result<U256>;
    fn start_block(&mut self, index: usize, block: &Block) -> Result<()>;
    fn transact(&mut self, block: usize, tx: usize) -> Result<(bool, u64)>;
    fn finish_block(&mut self, block: &Block) -> Result<()>;
    fn settle_between_passes(&mut self) {}
}

fn seed(engine: &mut impl Replay, bundle: &Bundle, prestate: &Seeds) -> Result<()> {
    for &idx in &prestate.account_indices {
        engine.seed_account(&bundle.accounts[idx])?;
    }
    for &slot in &prestate.slots {
        engine.seed_slot(slot)?;
    }
    Ok(())
}

fn discover(
    engine: &mut impl Replay,
    bundle: &Bundle,
    prestate: &mut Seeds,
    mut later: HashMap<Coordinates, Seeds>,
) -> Result<()> {
    seed(engine, bundle, prestate)?;
    // The bundle records values from each key's first traced transaction.
    // Discover which values weren't already produced by an earlier transaction or system call.
    for (bi, block) in bundle.blocks.iter().enumerate() {
        engine.start_block(bi, block)?;
        for ti in 0..block.transactions.len() {
            if let Some(seeds) = later.remove(&(bi, ti)) {
                for acc_idx in seeds.account_indices {
                    let account = &bundle.accounts[acc_idx];
                    if !engine.has_seen_account(account.address) {
                        engine.seed_account(account)?;
                        prestate.account_indices.push(acc_idx);
                    }
                }
                for slot in seeds.slots {
                    if engine.slot_value(slot)?.is_zero() {
                        engine.seed_slot(slot)?;
                        prestate.slots.push(slot);
                    }
                }
            }
            engine
                .transact(bi, ti)
                .map_err(|err| format!("discovery block {} tx {ti}: {err}", block.number))?;
        }
        engine.finish_block(block)?;
    }
    if !later.is_empty() {
        return Err("bundle contains out-of-range first-touch coordinates".into());
    }
    Ok(())
}

fn discover_in_child_process(bundle_path: &PathBuf) -> Result<Seeds> {
    let exe = env::current_exe()?;
    let tmp_path = env::temp_dir().join(format!(
        "blocks-evm2-prestate-{}-{}.json",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    ));
    let status = Command::new(exe)
        .arg("--bundle")
        .arg(bundle_path)
        .arg("--dump-prestate")
        .arg(&tmp_path)
        .arg("--no-isolate-discovery")
        .status()?;
    if !status.success() {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("isolated discovery child exited with {status}").into());
    }
    let bytes = fs::read(&tmp_path)?;
    let _ = fs::remove_file(&tmp_path);
    let parsed: SerializedSeeds = serde_json::from_slice(&bytes)?;
    Ok(Seeds {
        account_indices: parsed.account_indices,
        slots: parsed.slots,
    })
}

struct PassTiming {
    total_ms: f64,
    realistic_warm_ms: f64,
    realistic_warm_gas: u64,
}

fn timed_replay(mut engine: impl Replay, bundle: &Bundle, prestate: &Seeds) -> Result<PassTiming> {
    seed(&mut engine, bundle, prestate)?;
    let split_idx = bundle.blocks.len() / 2;
    let mut split_start: Option<Instant> = None;
    let mut realistic_warm_gas: u64 = 0;

    let start = Instant::now();
    let mut total_txs = 0;
    let mut total_gas = 0;
    for (bi, block) in bundle.blocks.iter().enumerate() {
        if bi == split_idx {
            split_start = Some(Instant::now());
        }
        engine.start_block(bi, block)?;
        let mut block_gas = 0;
        for (ti, tx) in block.transactions.iter().enumerate() {
            let (success, gas) = engine
                .transact(bi, ti)
                .map_err(|err| format!("block {} tx {ti}: {err}", block.number))?;
            if (success, gas) != (tx.expected_status, tx.expected_gas_used) {
                return Err(format!(
                    "receipt mismatch in block {} tx {ti}: status {success} expected {}, gas {gas} expected {}",
                    block.number, tx.expected_status, tx.expected_gas_used
                )
                .into());
            }
            total_txs += 1;
            block_gas += gas;
        }
        if block_gas != block.gas_used {
            return Err(format!(
                "block {} gas {block_gas} expected {}",
                block.number, block.gas_used
            )
            .into());
        }
        total_gas += block_gas;
        if bi >= split_idx {
            realistic_warm_gas += block_gas;
        }
        engine.finish_block(block)?;
    }
    let total_ms = start.elapsed().as_secs_f64() * 1000.0;
    let realistic_warm_ms = split_start
        .map(|s| s.elapsed().as_secs_f64() * 1000.0)
        .unwrap_or(total_ms);
    if total_txs != bundle.total_transactions || total_gas != bundle.total_gas_used {
        return Err("replay transaction count or gas total differs from bundle metadata".into());
    }
    engine.settle_between_passes();
    Ok(PassTiming {
        total_ms,
        realistic_warm_ms,
        realistic_warm_gas,
    })
}

#[derive(Serialize)]
struct Stats<'a> {
    engine: &'a str,
    cold_total_ms: f64,
    cold_mgas_per_sec: f64,
    realistic_warm_ms: f64,
    realistic_warm_mgas_per_sec: f64,
    warm_median_ms: f64,
    warm_per_block_ms: f64,
    warm_mgas_per_sec: f64,
    warm_tx_per_sec: f64,
    verified_txs: usize,
    total_txs: usize,
    total_gas_used: u64,
    discovery_isolated: bool,
}

pub fn run<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    prepare: impl FnOnce(&Bundle, &EngineOpts) -> Result<Build>,
) -> Result<()> {
    let opts = Options::parse()?;
    let bundle = Bundle::load(&opts.bundle)?;

    if let Some(dump_path) = &opts.dump_prestate {
        let mut build = prepare(&bundle, &EngineOpts::default())?;
        let (mut prestate, later) = partition_seeds(&bundle);
        discover(&mut build(true), &bundle, &mut prestate, later)?;
        let serialized = SerializedSeeds {
            account_indices: prestate.account_indices,
            slots: prestate.slots,
        };
        fs::write(dump_path, serde_json::to_vec(&serialized)?)?;
        return Ok(());
    }

    let prestate = if opts.isolate_discovery {
        discover_in_child_process(&opts.bundle)?
    } else {
        let (mut prestate, later) = partition_seeds(&bundle);
        // Temporary discovery-only engine will be constructed via `prepare` below.
        let mut build = prepare(&bundle, &opts.engine)?;
        discover(&mut build(true), &bundle, &mut prestate, later)?;
        return run_timed_passes(name, &opts, &bundle, &prestate, build);
    };

    let build = prepare(&bundle, &opts.engine)?;
    run_timed_passes(name, &opts, &bundle, &prestate, build)
}

fn run_timed_passes<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    opts: &Options,
    bundle: &Bundle,
    prestate: &Seeds,
    mut build: Build,
) -> Result<()> {
    let mut cold: Option<PassTiming> = None;
    for _ in 0..opts.warmup {
        let timing = timed_replay(build(false), bundle, prestate)?;
        if cold.is_none() {
            cold = Some(timing);
        }
    }
    let mut samples = Vec::with_capacity(opts.iterations);
    for _ in 0..opts.iterations {
        let timing = timed_replay(build(false), bundle, prestate)?;
        let elapsed = timing.total_ms;
        if cold.is_none() {
            cold = Some(timing);
        }
        samples.push(elapsed);
    }
    samples.sort_unstable_by(f64::total_cmp);
    let median = samples[samples.len() / 2];
    let cold = cold.ok_or("no replay samples")?;
    let stats = Stats {
        engine: name,
        cold_total_ms: cold.total_ms,
        cold_mgas_per_sec: bundle.total_gas_used as f64 / cold.total_ms / 1000.0,
        realistic_warm_ms: cold.realistic_warm_ms,
        realistic_warm_mgas_per_sec: cold.realistic_warm_gas as f64 / cold.realistic_warm_ms / 1000.0,
        warm_median_ms: median,
        warm_per_block_ms: median / bundle.blocks.len() as f64,
        warm_mgas_per_sec: bundle.total_gas_used as f64 / median / 1000.0,
        warm_tx_per_sec: bundle.total_transactions as f64 * 1000.0 / median,
        verified_txs: bundle.total_transactions,
        total_txs: bundle.total_transactions,
        total_gas_used: bundle.total_gas_used,
        discovery_isolated: opts.isolate_discovery,
    };
    println!(
        "{name}: {0}/{0} exact receipts, cold {1:.2} ms ({2:.1} MGas/s), realistic-warm {3:.2} ms ({4:.1} MGas/s), cached median {5:.2} ms ({6:.1} MGas/s)",
        stats.total_txs,
        stats.cold_total_ms,
        stats.cold_mgas_per_sec,
        stats.realistic_warm_ms,
        stats.realistic_warm_mgas_per_sec,
        stats.warm_median_ms,
        stats.warm_mgas_per_sec,
    );
    if let Some(path) = &opts.json {
        fs::write(path, serde_json::to_vec_pretty(&stats)?)?;
    }
    if opts.engine.jit {
        // evm2-jit background workers may still hold in-flight LLVM tasks; flush and leave via
        // _exit so LLVM static C++ destructors do not race active worker threads.
        use std::io::Write;
        let _ = std::io::stdout().flush();
        let _ = std::io::stderr().flush();
        #[cfg(unix)]
        {
            unsafe extern "C" {
                fn _exit(code: i32) -> !;
            }
            unsafe { _exit(0) }
        }
        #[cfg(not(unix))]
        std::process::exit(0);
    }
    Ok(())
}
