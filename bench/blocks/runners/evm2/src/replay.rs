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
    /// Every `--bundle`, in order. Two or more select stream mode.
    bundles: Vec<PathBuf>,
    /// Blocks to skip before the realistic-warm window; a bundle boundary in stream mode.
    realistic_warm_after: Option<usize>,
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
            bundles: Vec::new(),
            realistic_warm_after: None,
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
                        "--bundle" => opts.bundles.push(value.into()),
                        "--realistic-warm-after" => {
                            opts.realistic_warm_after = Some(value.parse()?)
                        }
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
        if let Some(first) = opts.bundles.first() {
            opts.bundle = first.clone();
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
    /// Stream mode calls this at the end of each bundle, inside the clock, so background work the
    /// bundle queued (JIT compiles) is paid for before the untimed gap that follows.
    fn drain_background(&mut self) {}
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

/// First block of the realistic-warm window in single-bundle mode. Defaults to the second half.
fn single_warm_split(after: Option<usize>, blocks: usize) -> Result<usize> {
    let split = after.unwrap_or(blocks / 2);
    if split >= blocks {
        return Err(format!("--realistic-warm-after {split} leaves no blocks to time").into());
    }
    Ok(split)
}

/// Middle value of non-empty `sorted`; the mean of the two middle values for an even count.
fn median(sorted: &[f64]) -> f64 {
    let mid = sorted.len() / 2;
    if sorted.len() % 2 == 0 {
        (sorted[mid - 1] + sorted[mid]) / 2.0
    } else {
        sorted[mid]
    }
}

fn timed_replay(
    mut engine: impl Replay,
    bundle: &Bundle,
    prestate: &Seeds,
    split_idx: usize,
) -> Result<PassTiming> {
    seed(&mut engine, bundle, prestate)?;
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

/// `prepare(bundle, opts, stream)` builds the per-bundle engine factory. `stream` is true in stream
/// mode, where the factory must draw on engine state that persists across bundles.
pub fn run<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    mut prepare: impl FnMut(&Bundle, &EngineOpts, bool) -> Result<Build>,
) -> Result<()> {
    let opts = Options::parse()?;
    if opts.bundles.len() > 1 && opts.dump_prestate.is_none() {
        return run_stream(name, &opts, &mut prepare);
    }
    let bundle = Bundle::load(&opts.bundle)?;

    if let Some(dump_path) = &opts.dump_prestate {
        let mut build = prepare(&bundle, &EngineOpts::default(), false)?;
        let (mut prestate, later) = partition_seeds(&bundle);
        discover(&mut build(true), &bundle, &mut prestate, later)?;
        let serialized = SerializedSeeds {
            account_indices: prestate.account_indices,
            slots: prestate.slots,
        };
        fs::write(dump_path, serde_json::to_vec(&serialized)?)?;
        return Ok(());
    }

    let warm_split = single_warm_split(opts.realistic_warm_after, bundle.blocks.len())?;
    let prestate = if opts.isolate_discovery {
        discover_in_child_process(&opts.bundle)?
    } else {
        let (mut prestate, later) = partition_seeds(&bundle);
        // Temporary discovery-only engine will be constructed via `prepare` below.
        let mut build = prepare(&bundle, &opts.engine, false)?;
        discover(&mut build(true), &bundle, &mut prestate, later)?;
        return run_timed_passes(name, &opts, &bundle, &prestate, warm_split, build);
    };

    let build = prepare(&bundle, &opts.engine, false)?;
    run_timed_passes(name, &opts, &bundle, &prestate, warm_split, build)
}

fn run_timed_passes<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    opts: &Options,
    bundle: &Bundle,
    prestate: &Seeds,
    warm_split: usize,
    mut build: Build,
) -> Result<()> {
    let mut cold: Option<PassTiming> = None;
    for _ in 0..opts.warmup {
        let timing = timed_replay(build(false), bundle, prestate, warm_split)?;
        if cold.is_none() {
            cold = Some(timing);
        }
    }
    let mut samples = Vec::with_capacity(opts.iterations);
    for _ in 0..opts.iterations {
        let timing = timed_replay(build(false), bundle, prestate, warm_split)?;
        let elapsed = timing.total_ms;
        if cold.is_none() {
            cold = Some(timing);
        }
        samples.push(elapsed);
    }
    samples.sort_unstable_by(f64::total_cmp);
    let median = median(&samples);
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
    exit_if_jit(&opts);
    Ok(())
}

fn exit_if_jit(opts: &Options) {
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
}

/// Process CPU time (all threads, including JIT compile workers) in milliseconds, or `None` where
/// it is not measured.
fn process_cpu_ms() -> Option<f64> {
    #[cfg(target_os = "linux")]
    {
        #[repr(C)]
        struct Timespec {
            sec: i64,
            nsec: i64,
        }
        unsafe extern "C" {
            fn clock_gettime(clock: i32, ts: *mut Timespec) -> i32;
        }
        const CLOCK_PROCESS_CPUTIME_ID: i32 = 2;
        let mut ts = Timespec { sec: 0, nsec: 0 };
        if unsafe { clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &mut ts) } == 0 {
            return Some(ts.sec as f64 * 1000.0 + ts.nsec as f64 / 1e6);
        }
    }
    None
}

/// Renders an optional measurement for the console.
fn format_metric(value: Option<f64>, decimals: usize, unit: &str) -> String {
    value.map_or_else(|| "unavailable".into(), |v| format!("{v:.decimals$} {unit}"))
}

/// One bundle's timed replay in stream mode.
#[derive(Serialize)]
struct Chunk {
    start_block: u64,
    end_block: u64,
    blocks: usize,
    transactions: usize,
    exact_matches: usize,
    gas: u64,
    ms: f64,
    /// `null` in JSON where process CPU time is not measured.
    cpu_ms: Option<f64>,
    /// Load + discovery + state build before the clock starts.
    untimed_ms: f64,
    /// Part of `ms` spent waiting for background JIT compiles after the last block.
    drain_ms: f64,
}

/// Replays every block of `bundle` once on a seeded engine, verifying each receipt, block gas and
/// the bundle totals. The clock covers exactly the block loop plus the background drain.
/// Returns wall, CPU and drain milliseconds.
fn stream_replay(engine: &mut impl Replay, bundle: &Bundle) -> Result<(f64, Option<f64>, f64)> {
    let cpu_start = process_cpu_ms();
    let start = Instant::now();
    let mut total_txs = 0;
    let mut total_gas = 0;
    for (bi, block) in bundle.blocks.iter().enumerate() {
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
            return Err(format!("block {} gas {block_gas} expected {}", block.number, block.gas_used).into());
        }
        total_gas += block_gas;
        engine.finish_block(block)?;
    }
    let drain_start = Instant::now();
    engine.drain_background();
    let drain_ms = drain_start.elapsed().as_secs_f64() * 1000.0;
    let wall_ms = start.elapsed().as_secs_f64() * 1000.0;
    let cpu_ms = process_cpu_ms().zip(cpu_start).map(|(end, start)| end - start);
    if total_txs != bundle.total_transactions || total_gas != bundle.total_gas_used {
        return Err("replay transaction count or gas total differs from bundle metadata".into());
    }
    Ok((wall_ms, cpu_ms, drain_ms))
}

/// Checks `--realistic-warm-after` against the bundle about to be replayed, so that a boundary
/// inside it, or past the end of the last bundle, is rejected before that replay starts.
fn check_warm_boundary(
    after: usize,
    done_blocks: usize,
    bundle_blocks: usize,
    is_last: bool,
    path: &PathBuf,
) -> Result<()> {
    let end = done_blocks + bundle_blocks;
    if done_blocks < after && after < end {
        return Err(format!(
            "--realistic-warm-after {after} falls inside bundle {} ({bundle_blocks} blocks starting after {done_blocks}); it must be a bundle boundary",
            path.display()
        )
        .into());
    }
    if is_last && after >= end {
        return Err(format!("--realistic-warm-after {after} leaves no blocks to time").into());
    }
    Ok(())
}

/// Stream mode: one cold pass over consecutive bundles, loaded and freed one at a time, on one
/// persistent engine. State is rebuilt from each bundle's own prestate.
fn run_stream<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    opts: &Options,
    prepare: &mut impl FnMut(&Bundle, &EngineOpts, bool) -> Result<Build>,
) -> Result<()> {
    if opts.engine.ultrarealistic.is_some() {
        return Err("--ultrarealistic is not supported with several --bundle".into());
    }
    let count = opts.bundles.len();
    let width = count.to_string().len();
    let mut chunks: Vec<Chunk> = Vec::with_capacity(count);
    let mut previous: Option<(u64, u64)> = None;
    let (mut done_blocks, mut done_ms, mut done_gas) = (0usize, 0.0f64, 0u64);
    for (index, path) in opts.bundles.iter().enumerate() {
        let untimed = Instant::now();
        let bundle = Bundle::load(path)?;
        if let Some((chain_id, end_block)) = previous {
            if bundle.chain_id != chain_id {
                return Err(format!(
                    "{}: chain id {} differs from the previous bundle's {chain_id}",
                    path.display(),
                    bundle.chain_id
                )
                .into());
            }
            if bundle.start_block != end_block + 1 {
                return Err(format!(
                    "{}: starts at block {}, expected {} (previous bundle ended at {end_block})",
                    path.display(),
                    bundle.start_block,
                    end_block + 1
                )
                .into());
            }
        }
        previous = Some((bundle.chain_id, bundle.end_block));
        if let Some(after) = opts.realistic_warm_after {
            check_warm_boundary(after, done_blocks, bundle.blocks.len(), index + 1 == count, path)?;
        }
        let mut build = prepare(&bundle, &opts.engine, true)?;
        let prestate = if opts.isolate_discovery {
            discover_in_child_process(path)?
        } else {
            let (mut prestate, later) = partition_seeds(&bundle);
            discover(&mut build(true), &bundle, &mut prestate, later)?;
            prestate
        };
        let mut engine = build(false);
        seed(&mut engine, &bundle, &prestate)?;
        let untimed_ms = untimed.elapsed().as_secs_f64() * 1000.0;
        let (ms, cpu_ms, drain_ms) = stream_replay(&mut engine, &bundle).map_err(|err| {
            format!("chunk {}/{count} {}..{}: {err}", index + 1, bundle.start_block, bundle.end_block)
        })?;
        drop(engine);
        let chunk = Chunk {
            start_block: bundle.start_block,
            end_block: bundle.end_block,
            blocks: bundle.blocks.len(),
            transactions: bundle.total_transactions,
            exact_matches: bundle.total_transactions,
            gas: bundle.total_gas_used,
            ms,
            cpu_ms,
            untimed_ms,
            drain_ms,
        };
        done_blocks += chunk.blocks;
        done_ms += ms;
        done_gas += chunk.gas;
        let cpu = format_metric(cpu_ms, 2, "ms");
        println!(
            "Chunk {:>width$}/{count} {}..{}: {} blocks, {} txs, {} gas, {ms:.2} ms ({:.1} MGas/s), cpu {cpu} | cumulative {done_blocks} blocks, {done_ms:.2} ms ({:.1} MGas/s) | drain {drain_ms:.2} ms",
            index + 1,
            chunk.start_block,
            chunk.end_block,
            chunk.blocks,
            chunk.transactions,
            chunk.gas,
            chunk.gas as f64 / ms / 1000.0,
            done_gas as f64 / done_ms / 1000.0,
        );
        chunks.push(chunk);
    }
    stream_report(name, opts, &chunks)?;
    exit_if_jit(opts);
    Ok(())
}

/// Prints the stream summary and writes `--json`.
fn stream_report(name: &str, opts: &Options, chunks: &[Chunk]) -> Result<()> {
    let after = opts.realistic_warm_after.unwrap_or(chunks[0].blocks);
    let (mut boundary, mut on_boundary) = (0usize, after == 0);
    let (mut warm_ms, mut warm_gas, mut warm_blocks) = (0.0f64, 0u64, 0usize);
    for chunk in chunks {
        if boundary >= after {
            warm_ms += chunk.ms;
            warm_gas += chunk.gas;
            warm_blocks += chunk.blocks;
        }
        boundary += chunk.blocks;
        on_boundary |= boundary == after;
    }
    if warm_blocks == 0 {
        return Err(format!("--realistic-warm-after {after} leaves no blocks to time").into());
    }
    if !on_boundary {
        return Err(format!("--realistic-warm-after {after} is not a bundle boundary").into());
    }
    let blocks: usize = chunks.iter().map(|c| c.blocks).sum();
    let txs: usize = chunks.iter().map(|c| c.transactions).sum();
    let gas: u64 = chunks.iter().map(|c| c.gas).sum();
    let cold_ms: f64 = chunks.iter().map(|c| c.ms).sum();
    let cold_cpu_ms: Option<f64> = chunks.iter().map(|c| c.cpu_ms).sum();
    let untimed_ms: f64 = chunks.iter().map(|c| c.untimed_ms).sum();
    let cold_mgas = gas as f64 / cold_ms / 1000.0;
    let warm_mgas = warm_gas as f64 / warm_ms / 1000.0;
    let (start_block, end_block) = (chunks[0].start_block, chunks[chunks.len() - 1].end_block);
    let peak = peak_rss_mib();
    println!(
        "{name} stream: {} bundles, blocks {start_block}..{end_block} ({blocks} blocks), {txs}/{txs} exact receipts, {gas} gas",
        chunks.len()
    );
    println!("Cold:           {cold_ms:.2} ms ({cold_mgas:.1} MGas/s)");
    println!("CPU time:     cold {}", format_metric(cold_cpu_ms, 2, "ms"));
    println!(
        "Realistic Warm: {warm_ms:.2} ms ({warm_mgas:.1} MGas/s), {warm_blocks} blocks after the first {after}"
    );
    println!("Untimed:        {untimed_ms:.2} ms (load, discovery, state build)");
    println!("Peak RSS:       {}", format_metric(peak, 1, "MiB"));
    if let Some(path) = &opts.json {
        let stats = serde_json::json!({
            "engine": name,
            "mode": "stream",
            "bundles": chunks.len(),
            "start_block": start_block,
            "end_block": end_block,
            "blocks": blocks,
            "transactions": txs,
            "exact_matches": txs,
            "status_matches": txs,
            "gas_matches": txs,
            "actual_gas_total": gas,
            "expected_gas_total": gas,
            "cold_ms": cold_ms,
            "cold_cpu_ms": cold_cpu_ms,
            "realistic_warm_after_blocks": after,
            "realistic_warm_blocks": warm_blocks,
            "realistic_warm_ms": warm_ms,
            "realistic_warm_gas": warm_gas,
            "realistic_warm_mgas": warm_mgas,
            "untimed_ms": untimed_ms,
            "chunks": chunks,
            "cold_total_ms": cold_ms,
            "cold_mgas_per_sec": cold_mgas,
            "realistic_warm_mgas_per_sec": warm_mgas,
            "peak_rss_mib": peak,
            "verified_txs": txs,
            "discovery_isolated": opts.isolate_discovery,
            "total_txs": txs,
            "total_gas_used": gas,
        });
        fs::write(path, serde_json::to_vec_pretty(&stats)?)?;
    }
    Ok(())
}

/// Peak resident set size, or `None` where `/proc` does not report it.
fn peak_rss_mib() -> Option<f64> {
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("VmHWM:"))
                .and_then(|l| l.split_whitespace().nth(1)?.parse::<f64>().ok())
        })
        .map(|kb| kb / 1024.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Reports a fixed gas amount for the single transaction in each block.
    struct FakeEngine(Vec<u64>);

    impl Replay for FakeEngine {
        fn seed_account(&mut self, _: &Account) -> Result<()> {
            Ok(())
        }

        fn seed_slot(&mut self, _: Slot) -> Result<()> {
            Ok(())
        }

        fn has_seen_account(&self, _: Address) -> bool {
            false
        }

        fn slot_value(&mut self, _: Slot) -> Result<U256> {
            Ok(U256::ZERO)
        }

        fn start_block(&mut self, _: usize, _: &Block) -> Result<()> {
            Ok(())
        }

        fn transact(&mut self, block: usize, _: usize) -> Result<(bool, u64)> {
            Ok((true, self.0[block]))
        }

        fn finish_block(&mut self, _: &Block) -> Result<()> {
            Ok(())
        }
    }

    fn block(number: u64, gas: u64) -> Block {
        let transaction = Transaction {
            r#type: 0,
            from: Address::ZERO,
            to: None,
            nonce: 0,
            gas,
            gas_price: U256::ZERO,
            max_fee_per_gas: U256::ZERO,
            max_priority_fee_per_gas: U256::ZERO,
            max_fee_per_blob_gas: U256::ZERO,
            value: U256::ZERO,
            input: Bytes::new(),
            access_list: Vec::new(),
            blob_versioned_hashes: Vec::new(),
            authorization_list: Vec::new(),
            expected_gas_used: gas,
            expected_status: true,
        };
        Block {
            number,
            hash: B256::ZERO,
            parent_hash: B256::ZERO,
            timestamp: 0,
            coinbase: Address::ZERO,
            gas_limit: gas,
            gas_used: gas,
            base_fee: U256::ZERO,
            prev_randao: B256::ZERO,
            excess_blob_gas: 0,
            blob_gas_used: 0,
            parent_beacon_block_root: B256::ZERO,
            withdrawals: Vec::new(),
            transactions: vec![transaction],
        }
    }

    fn bundle(gas: &[u64]) -> Bundle {
        Bundle {
            chain_id: 1,
            hardfork: "OSAKA".into(),
            start_block: 1,
            end_block: gas.len() as u64,
            block_count: gas.len(),
            total_transactions: gas.len(),
            total_gas_used: gas.iter().sum(),
            ancestor_hashes: HashMap::new(),
            codes: Vec::new(),
            accounts: Vec::new(),
            blocks: (1..).zip(gas).map(|(number, &gas)| block(number, gas)).collect(),
        }
    }

    #[test]
    fn single_bundle_honors_realistic_warm_after() {
        let gas = [1u64, 10, 100, 1000];
        let bundle = bundle(&gas);
        for (after, expected) in [(None, 1100), (Some(0), 1111), (Some(1), 1110), (Some(3), 1000)] {
            let split = single_warm_split(after, gas.len()).unwrap();
            let timing =
                timed_replay(FakeEngine(gas.to_vec()), &bundle, &Seeds::default(), split).unwrap();
            assert_eq!(timing.realistic_warm_gas, expected, "after {after:?}");
        }
        assert!(single_warm_split(Some(4), gas.len()).is_err());
    }

    #[test]
    fn median_averages_the_middle_pair() {
        assert_eq!(median(&[10.0]), 10.0);
        assert_eq!(median(&[10.0, 20.0]), 15.0);
        assert_eq!(median(&[10.0, 20.0, 60.0]), 20.0);
        assert_eq!(median(&[10.0, 20.0, 40.0, 90.0]), 30.0);
    }

    #[test]
    fn unavailable_metrics_are_not_zero() {
        let chunk = Chunk {
            start_block: 1,
            end_block: 1,
            blocks: 1,
            transactions: 0,
            exact_matches: 0,
            gas: 0,
            ms: 1.0,
            cpu_ms: None,
            untimed_ms: 0.0,
            drain_ms: 0.0,
        };
        let json = serde_json::to_value(&chunk).unwrap();
        assert_eq!(json.get("cpu_ms"), Some(&serde_json::Value::Null));
        assert_eq!(format_metric(None, 2, "ms"), "unavailable");
        assert_eq!(format_metric(Some(1.5), 2, "ms"), "1.50 ms");
        #[cfg(not(target_os = "linux"))]
        assert_eq!(process_cpu_ms(), None);
    }

    #[test]
    fn stream_warm_boundary_is_checked_before_replay() {
        let path = PathBuf::from("bundle.json");
        let check = |after, done, last| check_warm_boundary(after, done, 100, last, &path).is_ok();
        assert!(check(100, 0, false));
        assert!(check(100, 100, true));
        assert!(check(200, 0, false));
        assert!(!check(150, 100, true));
        assert!(!check(200, 100, true));
    }
}
