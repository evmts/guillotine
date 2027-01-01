//! Loads the repository's canonical `bench/compare/workloads/*.json` files.
use revm::{
    context::{BlockEnv, CfgEnv, TxEnv},
    database::InMemoryDB,
    primitives::{Address, B256, Bytes, TxKind, U256, hardfork::SpecId, map::B256Map},
    state::{AccountInfo, Bytecode},
};
use serde::Deserialize;
use std::{collections::BTreeSet, error::Error, sync::Arc};

type Res<T> = Result<T, Box<dyn Error>>;

#[derive(Deserialize)]
struct Block {
    number: String,
    timestamp: String,
    coinbase: String,
    basefee: String,
    prevrandao: String,
    gas_limit: String,
    chain_id: String,
}

#[derive(Deserialize)]
struct Account {
    address: String,
    balance: String,
    nonce: u64,
    code: String,
    storage: Vec<[String; 2]>,
}

#[derive(Deserialize)]
struct Tx {
    caller: String,
    to: String,
    value: String,
    input: String,
    gas_limit: String,
    gas_price: String,
    nonce: u64,
}

#[derive(Deserialize)]
struct File {
    name: String,
    hardfork: String,
    block: Block,
    accounts: Vec<Account>,
    tx: Tx,
}

pub struct Workload {
    pub name: String,
    pub spec: SpecId,
    pub db: Arc<InMemoryDB>,
    pub cfg: CfgEnv,
    pub block: BlockEnv,
    pub tx: TxEnv,
    /// Every distinct non-empty contract, in file order.
    pub codes: Vec<(B256, Bytes)>,
    pub target: Bytes,
}

fn word(s: &str) -> Res<U256> {
    let h = s.trim().trim_start_matches("0x");
    Ok(if h.is_empty() { U256::ZERO } else { U256::from_str_radix(h, 16)? })
}

fn small(s: &str) -> Res<u64> {
    Ok(u64::try_from(word(s)?)?)
}

fn bytes(s: &str) -> Res<Bytes> {
    Ok(hex::decode(s.trim().trim_start_matches("0x"))?.into())
}

pub fn load(path: &str) -> Res<Workload> {
    let f: File = serde_json::from_str(&std::fs::read_to_string(path)?)?;
    let spec = match f.hardfork.as_str() {
        "OSAKA" => SpecId::OSAKA,
        "PRAGUE" => SpecId::PRAGUE,
        "CANCUN" => SpecId::CANCUN,
        other => return Err(format!("unsupported hardfork {other}").into()),
    };
    let to: Address = f.tx.to.parse()?;
    let mut db = InMemoryDB::default();
    let mut known = B256Map::<()>::default();
    let mut codes = Vec::new();
    let mut target = Bytes::new();
    for a in &f.accounts {
        let addr: Address = a.address.parse()?;
        let code = bytes(&a.code)?;
        if addr == to {
            target = code.clone();
        }
        let bytecode = if code.is_empty() { Bytecode::default() } else { Bytecode::new_legacy(code.clone()) };
        let hash = bytecode.hash_slow();
        if !code.is_empty() && known.insert(hash, ()).is_none() {
            codes.push((hash, code));
        }
        db.insert_account_info(addr, AccountInfo::new(word(&a.balance)?, a.nonce, hash, bytecode));
        for [k, v] in &a.storage {
            db.insert_account_storage(addr, word(k)?, word(v)?)?;
        }
    }
    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(spec);
    cfg = cfg.disable_tx_chain_id_check();
    cfg.chain_id = small(&f.block.chain_id)?;
    let block = BlockEnv {
        number: word(&f.block.number)?,
        beneficiary: f.block.coinbase.parse()?,
        timestamp: word(&f.block.timestamp)?,
        gas_limit: small(&f.block.gas_limit)?,
        basefee: small(&f.block.basefee)?,
        difficulty: U256::ZERO,
        prevrandao: Some(f.block.prevrandao.parse()?),
        ..BlockEnv::default()
    };
    let tx = TxEnv::builder()
        .caller(f.tx.caller.parse()?)
        .gas_limit(small(&f.tx.gas_limit)?)
        .gas_price(u128::try_from(word(&f.tx.gas_price)?)?)
        .kind(TxKind::Call(to))
        .value(word(&f.tx.value)?)
        .data(bytes(&f.tx.input)?)
        .nonce(f.tx.nonce)
        .build()
        .map_err(|e| format!("{e:?}"))?;
    Ok(Workload { name: f.name, spec, db: Arc::new(db), cfg, block, tx, codes, target })
}

/// Inputs meant to leave the profiled path: every 4-byte constant in the target contract as a
/// selector (bare and with argument words), plus empty, junk and gas-starved calls.
pub fn sweep(w: &Workload) -> Vec<TxEnv> {
    let mut selectors = BTreeSet::new();
    let mut pc = 0;
    while pc < w.target.len() {
        let op = w.target[pc];
        if op == 0x63 && pc + 5 <= w.target.len() {
            selectors.insert(w.target[pc + 1..pc + 5].to_vec());
        }
        pc += 1 + if (0x60..=0x7f).contains(&op) { op as usize - 0x5f } else { 0 };
    }
    let mut data: Vec<Vec<u8>> = vec![vec![], vec![0xff; 3], vec![0xff; 68]];
    for s in selectors {
        data.push(s.clone());
        for fill in [0u8, 1] {
            let mut d = s.clone();
            for _ in 0..6 {
                d.extend_from_slice(&[0; 31]);
                d.push(fill);
            }
            data.push(d);
        }
    }
    // Bound runaway loops reached with odd arguments; the original keeps its own limit.
    let cap = w.tx.gas_limit.min(3_000_000);
    let mut out = vec![w.tx.clone()];
    for d in data {
        let mut tx = w.tx.clone();
        tx.data = d.into();
        tx.gas_limit = cap;
        out.push(tx);
    }
    // Enough for intrinsic gas, then progressively further into the original call.
    for extra in [100u64, 700, 3_000, 9_000, 30_000] {
        let mut tx = w.tx.clone();
        tx.gas_limit = (21_000 + 40 * tx.data.len() as u64 + extra).min(w.tx.gas_limit);
        out.push(tx);
    }
    out
}
