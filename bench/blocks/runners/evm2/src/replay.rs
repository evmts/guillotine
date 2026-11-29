use alloy_primitives::{Address, B256, Bytes, U256, address};
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use std::{collections::HashMap, env, fs, io::BufReader, path::PathBuf, time::Instant};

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
    accounts: Vec<Account>,
    pub blocks: Vec<Block>,
}

struct Options {
    bundle: PathBuf,
    iterations: usize,
    warmup: usize,
    json: Option<PathBuf>,
}

impl Options {
    fn parse() -> Result<Self> {
        let mut opts = Self {
            bundle: ".cache/mainnet-blocks/26498000-26498099.json".into(),
            iterations: 5,
            warmup: 1,
            json: None,
        };
        let mut args = env::args().skip(1);
        while let Some(flag) = args.next() {
            let value = args
                .next()
                .ok_or_else(|| format!("missing value for {flag}"))?;
            match flag.as_str() {
                "--bundle" => opts.bundle = value.into(),
                "--iterations" => opts.iterations = value.parse()?,
                "--warmup" => opts.warmup = value.parse()?,
                "--json" => opts.json = Some(value.into()),
                _ => return Err(format!("unknown argument: {flag}").into()),
            }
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
    // The bundle records values from each key's first traced transaction.
    // Discover which values weren't already produced by an earlier transaction or system call.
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

fn timed_replay(mut engine: impl Replay, bundle: &Bundle, prestate: &Seeds<'_>) -> Result<f64> {
    seed(&mut engine, prestate)?;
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
                ).into());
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
        engine.finish_block(block)?;
    }
    let elapsed_ms = start.elapsed().as_secs_f64() * 1000.0;
    if total_txs != bundle.total_transactions || total_gas != bundle.total_gas_used {
        return Err("replay transaction count or gas total differs from bundle metadata".into());
    }
    Ok(elapsed_ms)
}

#[derive(Serialize)]
struct Stats<'a> {
    engine: &'a str,
    cold_total_ms: f64,
    warm_median_ms: f64,
    warm_per_block_ms: f64,
    warm_mgas_per_sec: f64,
    warm_tx_per_sec: f64,
    verified_txs: usize,
    total_txs: usize,
    total_gas_used: u64,
}

pub fn run<R: Replay, Build: FnMut(bool) -> R>(
    name: &str,
    prepare: impl FnOnce(&Bundle) -> Result<Build>,
) -> Result<()> {
    let opts = Options::parse()?;
    let bundle = Bundle::load(&opts.bundle)?;
    let mut build = prepare(&bundle)?;
    let (mut prestate, later) = partition_seeds(&bundle);
    discover(&mut build(true), &bundle, &mut prestate, later)?;

    let mut cold = None;
    for _ in 0..opts.warmup {
        let elapsed = timed_replay(build(false), &bundle, &prestate)?;
        cold.get_or_insert(elapsed);
    }
    let mut samples = Vec::with_capacity(opts.iterations);
    for _ in 0..opts.iterations {
        let elapsed = timed_replay(build(false), &bundle, &prestate)?;
        cold.get_or_insert(elapsed);
        samples.push(elapsed);
    }
    samples.sort_unstable_by(f64::total_cmp);
    let median = samples[samples.len() / 2];
    let cold = cold.ok_or("no replay samples")?;
    let stats = Stats {
        engine: name,
        cold_total_ms: cold,
        warm_median_ms: median,
        warm_per_block_ms: median / bundle.blocks.len() as f64,
        warm_mgas_per_sec: bundle.total_gas_used as f64 / median / 1000.0,
        warm_tx_per_sec: bundle.total_transactions as f64 * 1000.0 / median,
        verified_txs: bundle.total_transactions,
        total_txs: bundle.total_transactions,
        total_gas_used: bundle.total_gas_used,
    };
    println!(
        "{name}: {0}/{0} exact receipts, cold {cold:.2} ms, warm median {median:.2} ms",
        stats.total_txs
    );
    if let Some(path) = opts.json {
        fs::write(path, serde_json::to_vec_pretty(&stats)?)?;
    }
    Ok(())
}
