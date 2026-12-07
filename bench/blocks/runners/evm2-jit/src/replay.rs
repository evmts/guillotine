use alloy_primitives::{Address, B256, Bytes, U256, address};
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use std::{
    collections::HashMap, env, fs, io::BufReader, path::PathBuf, process::Command, time::Instant,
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
    #[allow(dead_code)]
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
    accounts: Vec<Account>,
    pub blocks: Vec<Block>,
}

struct Options {
    bundle: PathBuf,
    /// Every `--bundle`, in order. Two or more select stream mode.
    bundles: Vec<PathBuf>,
    iterations: usize,
    warmup: usize,
    json: Option<PathBuf>,
    realistic_warm_after: Option<usize>,
    /// Internal: run discovery only and write the discovered seeds here (stream-mode child).
    dump_prestate: Option<PathBuf>,
}

impl Options {
    fn parse() -> Result<Self> {
        let mut opts = Self {
            bundle: ".cache/mainnet-blocks/26498000-26498099.json".into(),
            bundles: Vec::new(),
            iterations: 3,
            warmup: 0,
            json: None,
            realistic_warm_after: None,
            dump_prestate: None,
        };
        let mut args = env::args().skip(1);
        while let Some(flag) = args.next() {
            let value = args
                .next()
                .ok_or_else(|| format!("missing value for {flag}"))?;
            match flag.as_str() {
                "--bundle" => opts.bundles.push(value.into()),
                "--iterations" => opts.iterations = value.parse()?,
                "--warmup" => opts.warmup = value.parse()?,
                "--json" => opts.json = Some(value.into()),
                "--realistic-warm-after" => opts.realistic_warm_after = Some(value.parse()?),
                "--dump-prestate" => opts.dump_prestate = Some(value.into()),
                _ => return Err(format!("unknown argument: {flag}").into()),
            }
        }
        if let Some(first) = opts.bundles.first() {
            opts.bundle = first.clone();
        }
        if opts.iterations == 0 {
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

#[derive(Clone, Copy)]
pub struct Slot {
    pub address: Address,
    pub key: U256,
    pub value: U256,
}

#[derive(Default)]
struct Seeds<'a> {
    accounts: Vec<&'a Account>,
    slots: Vec<Slot>,
}

type Coordinates = (usize, usize);

fn partition_seeds(bundle: &Bundle) -> (Seeds<'_>, HashMap<Coordinates, Seeds<'_>>) {
    let mut prestate = Seeds::default();
    let mut later: HashMap<_, Seeds<'_>> = HashMap::new();
    for account in &bundle.accounts {
        if !account.balance.is_zero() || account.nonce != 0 || account.code_id != 0 {
            let first = (account.first_block, account.first_tx);
            if account.exact_pre_start || first == (0, 0) {
                prestate.accounts.push(account);
            } else {
                later.entry(first).or_default().accounts.push(account);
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
    /// Stream mode calls this at the end of each bundle, inside the clock, so background work the
    /// bundle queued (JIT compiles) is paid for before the untimed gap that follows.
    fn drain_background(&mut self) {}
}

fn seed(engine: &mut impl Replay, prestate: &Seeds<'_>) -> Result<()> {
    for account in &prestate.accounts {
        engine.seed_account(account)?;
    }
    for &slot in &prestate.slots {
        engine.seed_slot(slot)?;
    }
    Ok(())
}

fn discover<'a>(
    engine: &mut impl Replay,
    bundle: &Bundle,
    prestate: &mut Seeds<'a>,
    mut later: HashMap<Coordinates, Seeds<'a>>,
) -> Result<()> {
    seed(engine, prestate)?;
    for (bi, block) in bundle.blocks.iter().enumerate() {
        engine.start_block(bi, block)?;
        for ti in 0..block.transactions.len() {
            if let Some(seeds) = later.remove(&(bi, ti)) {
                for account in seeds.accounts {
                    if !engine.has_seen_account(account.address) {
                        engine.seed_account(account)?;
                        prestate.accounts.push(account);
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

#[cfg(unix)]
unsafe extern "C" {
    fn fork() -> i32;
    fn pipe(fds: *mut i32) -> i32;
    fn read(fd: i32, buf: *mut u8, count: usize) -> isize;
    fn write(fd: i32, buf: *const u8, count: usize) -> isize;
    fn close(fd: i32) -> i32;
    fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
    fn _exit(code: i32) -> !;
}

/// Runs [`discover`] in a forked child so process-global caches (keccak cache, allocator,
/// page-cache warmth) stay cold at block 0 of pass 1.
#[cfg(unix)]
fn discover_isolated<'a, R: Replay>(
    build: &mut impl FnMut(bool) -> R,
    bundle: &'a Bundle,
    prestate: &mut Seeds<'a>,
    later: HashMap<Coordinates, Seeds<'a>>,
) -> Result<()> {
    let (base_accounts, base_slots) = (prestate.accounts.len(), prestate.slots.len());
    let mut fds = [0i32; 2];
    if unsafe { pipe(fds.as_mut_ptr()) } != 0 {
        return Err("pipe failed".into());
    }
    let pid = unsafe { fork() };
    if pid < 0 {
        return Err("fork failed".into());
    }
    if pid == 0 {
        unsafe { close(fds[0]) };
        if let Err(err) = discover(&mut build(true), bundle, prestate, later) {
            eprintln!("Error: {err}");
            unsafe { _exit(1) };
        }
        let out = encode_discovered(bundle, prestate, base_accounts, base_slots);
        let mut sent = 0;
        while sent < out.len() {
            let n = unsafe { write(fds[1], out[sent..].as_ptr(), out.len() - sent) };
            if n <= 0 {
                unsafe { _exit(2) };
            }
            sent += n as usize;
        }
        unsafe { _exit(0) };
    }
    drop(later);
    unsafe { close(fds[1]) };
    let mut data = Vec::new();
    let mut chunk = vec![0u8; 1 << 16];
    loop {
        let n = unsafe { read(fds[0], chunk.as_mut_ptr(), chunk.len()) };
        if n < 0 {
            return Err("read from discovery child failed".into());
        }
        if n == 0 {
            break;
        }
        data.extend_from_slice(&chunk[..n as usize]);
    }
    unsafe { close(fds[0]) };
    let mut status = 0i32;
    if unsafe { waitpid(pid, &mut status, 0) } != pid || status != 0 {
        return Err(format!("discovery child failed with wait status {status}").into());
    }
    decode_discovered(bundle, prestate, &data)
}

/// Serializes the seeds discovery appended after `base_accounts` / `base_slots`.
fn encode_discovered(
    bundle: &Bundle,
    prestate: &Seeds<'_>,
    base_accounts: usize,
    base_slots: usize,
) -> Vec<u8> {
    let mut out = Vec::new();
    let accounts = &prestate.accounts[base_accounts..];
    out.extend_from_slice(&(accounts.len() as u64).to_le_bytes());
    for account in accounts {
        let index = unsafe { (*account as *const Account).offset_from(bundle.accounts.as_ptr()) };
        out.extend_from_slice(&(index as u64).to_le_bytes());
    }
    let slots = &prestate.slots[base_slots..];
    out.extend_from_slice(&(slots.len() as u64).to_le_bytes());
    for slot in slots {
        out.extend_from_slice(slot.address.as_slice());
        out.extend_from_slice(&slot.key.to_be_bytes::<32>());
        out.extend_from_slice(&slot.value.to_be_bytes::<32>());
    }
    out
}

/// Appends seeds written by [`encode_discovered`] to `prestate`, in discovery order.
fn decode_discovered<'a>(bundle: &'a Bundle, prestate: &mut Seeds<'a>, data: &[u8]) -> Result<()> {
    let mut at = 0;
    let mut take = |n: usize| -> Result<&[u8]> {
        let bytes = data.get(at..at + n).ok_or("truncated discovery output")?;
        at += n;
        Ok(bytes)
    };
    let count = u64::from_le_bytes(take(8)?.try_into()?) as usize;
    for _ in 0..count {
        let index = u64::from_le_bytes(take(8)?.try_into()?) as usize;
        prestate.accounts.push(
            bundle
                .accounts
                .get(index)
                .ok_or("bad discovered account index")?,
        );
    }
    let count = u64::from_le_bytes(take(8)?.try_into()?) as usize;
    for _ in 0..count {
        let address = Address::from_slice(take(20)?);
        let key = U256::from_be_slice(take(32)?);
        let value = U256::from_be_slice(take(32)?);
        prestate.slots.push(Slot {
            address,
            key,
            value,
        });
    }
    Ok(())
}

#[cfg(not(unix))]
fn discover_isolated<'a, R: Replay>(
    build: &mut impl FnMut(bool) -> R,
    bundle: &'a Bundle,
    prestate: &mut Seeds<'a>,
    later: HashMap<Coordinates, Seeds<'a>>,
) -> Result<()> {
    discover(&mut build(true), bundle, prestate, later)
}

struct Pass {
    wall_ms: f64,
    cpu_ms: f64,
    tail_ms: f64,
    tail_gas: u64,
}

fn cpu_ms() -> f64 {
    let stat = fs::read_to_string("/proc/self/stat").unwrap_or_default();
    let rest = stat.rsplit(')').next().unwrap_or("");
    let f: Vec<&str> = rest.split_whitespace().collect();
    let t = |i: usize| f.get(i).and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
    (t(11) + t(12)) * 10.0
}

fn peak_rss_mib() -> f64 {
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("VmHWM:"))
                .and_then(|l| l.split_whitespace().nth(1)?.parse::<f64>().ok())
        })
        .map_or(0.0, |kb| kb / 1024.0)
}

fn timed_replay(mut engine: impl Replay, bundle: &Bundle, prestate: &Seeds<'_>) -> Result<Pass> {
    seed(&mut engine, prestate)?;
    let split = bundle.blocks.len() / 2;
    let cpu_start = cpu_ms();
    let start = Instant::now();
    let mut tail_start = start;
    let mut tail_gas = 0;
    let mut total_txs = 0;
    let mut total_gas = 0;
    for (bi, block) in bundle.blocks.iter().enumerate() {
        if bi == split {
            tail_start = Instant::now();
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
        if bi >= split {
            tail_gas += block_gas;
        }
        engine.finish_block(block)?;
    }
    let wall_ms = start.elapsed().as_secs_f64() * 1000.0;
    let tail_ms = tail_start.elapsed().as_secs_f64() * 1000.0;
    let cpu_ms = cpu_ms() - cpu_start;
    if total_txs != bundle.total_transactions || total_gas != bundle.total_gas_used {
        return Err("replay transaction count or gas total differs from bundle metadata".into());
    }
    Ok(Pass {
        wall_ms,
        cpu_ms,
        tail_ms,
        tail_gas,
    })
}

#[derive(Serialize)]
struct Stats<'a> {
    engine: &'a str,
    cold_total_ms: f64,
    cold_cpu_ms: f64,
    cold_mgas_per_sec: f64,
    realistic_warm_ms: f64,
    realistic_warm_gas: u64,
    realistic_warm_mgas_per_sec: f64,
    cached_median_ms: f64,
    cached_min_ms: f64,
    cached_samples_ms: Vec<f64>,
    cached_cpu_ms: Vec<f64>,
    cached_mgas_per_sec: f64,
    warm_median_ms: f64,
    warm_per_block_ms: f64,
    warm_mgas_per_sec: f64,
    warm_tx_per_sec: f64,
    peak_rss_mib: f64,
    verified_txs: usize,
    total_txs: usize,
    total_gas_used: u64,
}

/// `prepare(bundle, stream)` builds the per-bundle engine factory. `stream` is true in stream
/// mode, where the factory must draw on engine state that persists across bundles.
pub fn run<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    mut prepare: impl FnMut(&Bundle, bool) -> Result<Build>,
) -> Result<()> {
    let opts = Options::parse()?;
    if let Some(out) = &opts.dump_prestate {
        return dump_prestate(&opts.bundle, out, &mut prepare);
    }
    if opts.bundles.len() > 1 {
        return run_stream(name, &opts, &mut prepare);
    }
    let bundle = Bundle::load(&opts.bundle)?;
    let mut build = prepare(&bundle, false)?;
    let (mut prestate, later) = partition_seeds(&bundle);
    if env::var("FABLE_FORK_DISCOVERY").as_deref() == Ok("0") {
        discover(&mut build(true), &bundle, &mut prestate, later)?;
    } else {
        discover_isolated(&mut build, &bundle, &mut prestate, later)?;
    }

    let _ = opts.warmup;
    let cold = timed_replay(build(false), &bundle, &prestate)?;
    crate::on_pass_end(0);
    let mut samples = Vec::with_capacity(opts.iterations);
    let mut cpus = Vec::with_capacity(opts.iterations);
    for i in 0..opts.iterations {
        let pass = timed_replay(build(false), &bundle, &prestate)?;
        crate::on_pass_end(i + 1);
        samples.push(pass.wall_ms);
        cpus.push(pass.cpu_ms);
    }
    let mut sorted = samples.clone();
    sorted.sort_unstable_by(f64::total_cmp);
    let median = sorted[sorted.len() / 2];
    let gas = bundle.total_gas_used as f64;
    let stats = Stats {
        engine: name,
        cold_total_ms: cold.wall_ms,
        cold_cpu_ms: cold.cpu_ms,
        cold_mgas_per_sec: gas / cold.wall_ms / 1000.0,
        realistic_warm_ms: cold.tail_ms,
        realistic_warm_gas: cold.tail_gas,
        realistic_warm_mgas_per_sec: cold.tail_gas as f64 / cold.tail_ms / 1000.0,
        cached_median_ms: median,
        cached_min_ms: sorted[0],
        cached_samples_ms: samples,
        cached_cpu_ms: cpus,
        cached_mgas_per_sec: gas / median / 1000.0,
        warm_median_ms: median,
        warm_per_block_ms: median / bundle.blocks.len() as f64,
        warm_mgas_per_sec: gas / median / 1000.0,
        warm_tx_per_sec: bundle.total_transactions as f64 * 1000.0 / median,
        peak_rss_mib: peak_rss_mib(),
        verified_txs: bundle.total_transactions,
        total_txs: bundle.total_transactions,
        total_gas_used: bundle.total_gas_used,
    };
    println!(
        "{name}: {0}/{0} exact receipts, cold {1:.2} ms, blocks {2}.. {3:.2} ms ({4:.1} MGas/s), cached median {median:.2} ms, peak RSS {5:.1} MiB",
        stats.total_txs,
        stats.cold_total_ms,
        bundle.blocks.len() / 2,
        stats.realistic_warm_ms,
        stats.realistic_warm_mgas_per_sec,
        stats.peak_rss_mib,
    );
    if let Some(path) = opts.json {
        fs::write(path, serde_json::to_vec_pretty(&stats)?)?;
    }
    Ok(())
}

/// Child half of stream-mode discovery: replays `bundle_path` once on the interpreter and writes
/// the seeds it discovered to `out`.
fn dump_prestate<R: Replay, Build: FnMut(bool) -> R>(
    bundle_path: &PathBuf,
    out: &PathBuf,
    prepare: &mut impl FnMut(&Bundle, bool) -> Result<Build>,
) -> Result<()> {
    let bundle = Bundle::load(bundle_path)?;
    let mut build = prepare(&bundle, false)?;
    let (mut prestate, later) = partition_seeds(&bundle);
    let (base_accounts, base_slots) = (prestate.accounts.len(), prestate.slots.len());
    discover(&mut build(true), &bundle, &mut prestate, later)?;
    fs::write(out, encode_discovered(&bundle, &prestate, base_accounts, base_slots))?;
    Ok(())
}

/// Runs discovery for one stream-mode bundle in a fresh child process (`--dump-prestate`), so the
/// persistent engine's process-global caches see none of it. A child process rather than a fork:
/// by the second bundle the JIT's worker threads exist, and forking a multithreaded process is
/// unsafe.
fn discover_in_child<'a>(
    bundle_path: &PathBuf,
    bundle: &'a Bundle,
    prestate: &mut Seeds<'a>,
) -> Result<()> {
    let out = env::temp_dir().join(format!(
        "blocks-evm2-jit-prestate-{}-{}.bin",
        std::process::id(),
        bundle.start_block
    ));
    let status = Command::new(env::current_exe()?)
        .arg("--bundle")
        .arg(bundle_path)
        .arg("--dump-prestate")
        .arg(&out)
        .status()?;
    if !status.success() {
        let _ = fs::remove_file(&out);
        return Err(format!("discovery child for {} exited with {status}", bundle_path.display()).into());
    }
    let data = fs::read(&out)?;
    fs::remove_file(&out)?;
    decode_discovered(bundle, prestate, &data)
}

/// Process CPU time (all threads, including JIT compile workers) in milliseconds.
fn process_cpu_ms() -> f64 {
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
            return ts.sec as f64 * 1000.0 + ts.nsec as f64 / 1e6;
        }
    }
    cpu_ms()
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
    cpu_ms: f64,
    /// Load + discovery + state build before the clock starts.
    untimed_ms: f64,
    /// Part of `ms` spent waiting for background JIT compiles after the last block.
    drain_ms: f64,
}

/// Replays every block of `bundle` once on a seeded engine, verifying each receipt, block gas and
/// the bundle totals. The clock covers exactly the block loop plus the background drain.
/// Returns wall, CPU and drain milliseconds.
fn stream_replay(engine: &mut impl Replay, bundle: &Bundle) -> Result<(f64, f64, f64)> {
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
    let cpu_ms = process_cpu_ms() - cpu_start;
    if total_txs != bundle.total_transactions || total_gas != bundle.total_gas_used {
        return Err("replay transaction count or gas total differs from bundle metadata".into());
    }
    Ok((wall_ms, cpu_ms, drain_ms))
}

/// Stream mode: one cold pass over consecutive bundles, loaded and freed one at a time, on one
/// persistent engine. State is rebuilt from each bundle's own prestate.
fn run_stream<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    opts: &Options,
    prepare: &mut impl FnMut(&Bundle, bool) -> Result<Build>,
) -> Result<()> {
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
            if done_blocks < after && after < done_blocks + bundle.blocks.len() {
                return Err(format!(
                    "--realistic-warm-after {after} falls inside bundle {} ({} blocks starting after {done_blocks}); it must be a bundle boundary",
                    path.display(),
                    bundle.blocks.len()
                )
                .into());
            }
        }
        let mut build = prepare(&bundle, true)?;
        let (mut prestate, later) = partition_seeds(&bundle);
        if env::var("FABLE_FORK_DISCOVERY").as_deref() == Ok("0") {
            discover(&mut build(true), &bundle, &mut prestate, later)?;
        } else {
            drop(later);
            discover_in_child(path, &bundle, &mut prestate)?;
        }
        let mut engine = build(false);
        seed(&mut engine, &prestate)?;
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
        println!(
            "Chunk {:>width$}/{count} {}..{}: {} blocks, {} txs, {} gas, {ms:.2} ms ({:.1} MGas/s), cpu {cpu_ms:.2} ms | cumulative {done_blocks} blocks, {done_ms:.2} ms ({:.1} MGas/s) | drain {drain_ms:.2} ms",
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
    stream_report(name, opts, &chunks)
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
    let cold_cpu_ms: f64 = chunks.iter().map(|c| c.cpu_ms).sum();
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
    println!("CPU time:     cold {cold_cpu_ms:.2} ms");
    println!(
        "Realistic Warm: {warm_ms:.2} ms ({warm_mgas:.1} MGas/s), {warm_blocks} blocks after the first {after}"
    );
    println!("Untimed:        {untimed_ms:.2} ms (load, discovery, state build)");
    println!("Peak RSS:       {peak:.1} MiB");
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
            "total_txs": txs,
            "total_gas_used": gas,
        });
        fs::write(path, serde_json::to_vec_pretty(&stats)?)?;
    }
    Ok(())
}
