//! Reader for the `bench/blocks` bundle format (the file the shipped runners take as `--bundle`).

use crate::{Key, Lite, Val};
use revm::{
    context::{BlockEnv, TxEnv},
    context_interface::{
        block::BlobExcessGasAndPrice,
        either::Either,
        transaction::{AccessList, AccessListItem, Authorization, SignedAuthorization},
    },
    primitives::{Address, B256, Bytes, HashMap, KECCAK_EMPTY, TxKind, U256, address},
    state::Bytecode,
};
use serde_json::Value;

pub const BEACON_ROOTS: Address = address!("000f3df6d732807ef1319fb7b8bb8522d0beac02");
pub const HISTORY: Address = address!("0000f90827f1c53a10cb7a02335b175320002935");
pub const WITHDRAWAL_REQUESTS: Address = address!("00000961ef480eb55e80d19ad83579a64c007002");
pub const CONSOLIDATION_REQUESTS: Address = address!("0000bbddc7ce488642fb579f8b00f3a590007251");
const BLOB_UPDATE_FRACTION: u64 = 11_684_671;

pub struct Tx {
    pub env: TxEnv,
    pub expected_gas: u64,
    pub expected_success: bool,
}

pub struct Block {
    pub number: u64,
    pub hash: B256,
    pub parent_hash: B256,
    pub beacon_root: Option<B256>,
    pub env: BlockEnv,
    pub withdrawals: Vec<(Address, U256)>,
    pub txs: Vec<Tx>,
}

/// A prestate entry and the transaction at which the fetcher first saw it.
pub struct Seed {
    pub key: Key,
    pub val: Val,
    pub first: (usize, usize),
    pub at_start: bool,
}

pub struct Bundle {
    pub chain_id: u64,
    pub codes: HashMap<B256, Bytecode>,
    pub seeds: Vec<Seed>,
    pub blocks: Vec<Block>,
    /// Hashes for BLOCKHASH: ancestors, parents and the blocks themselves.
    pub hashes: HashMap<u64, B256>,
}

type R<T> = Result<T, String>;

fn text<'a>(v: &'a Value, name: &str) -> &'a str {
    v.get(name).and_then(Value::as_str).unwrap_or("")
}

fn digits(s: &str) -> &str {
    let s = s.trim();
    s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")).unwrap_or(s)
}

pub fn word(s: &str) -> R<U256> {
    match digits(s) {
        "" => Ok(U256::ZERO),
        d => U256::from_str_radix(d, 16).map_err(|e| format!("bad hex number {s:?}: {e}")),
    }
}

pub fn bytes(s: &str) -> R<Bytes> {
    let d = digits(s);
    let even = if d.len() % 2 == 1 { format!("0{d}") } else { d.to_owned() };
    hex::decode(even).map(Bytes::from).map_err(|e| format!("bad hex bytes: {e}"))
}

pub fn hash(s: &str) -> R<B256> {
    word(s).map(B256::from)
}

pub fn addr(s: &str) -> R<Address> {
    let w = word(s)?;
    if w.bit_len() > 160 {
        return Err(format!("address too long: {s:?}"));
    }
    Ok(Address::from_word(B256::from(w)))
}

fn small<T: TryFrom<U256>>(s: &str) -> R<T> {
    T::try_from(word(s)?).map_err(|_| format!("number out of range: {s:?}"))
}

fn uint(v: &Value, name: &str) -> R<u64> {
    v.get(name).and_then(Value::as_u64).ok_or_else(|| format!("missing number {name}"))
}

fn list<'a>(v: &'a Value, name: &str) -> &'a [Value] {
    v.get(name).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

fn strings(v: &Value, name: &str) -> R<Vec<B256>> {
    list(v, name).iter().map(|x| hash(x.as_str().unwrap_or(""))).collect()
}

fn tx(v: &Value, chain_id: u64) -> R<Tx> {
    let kind = v.get("type").and_then(Value::as_u64).unwrap_or(0) as u8;
    let dynamic = kind >= 2;
    let price = if dynamic && !text(v, "max_fee_per_gas").is_empty() { "max_fee_per_gas" } else { "gas_price" };
    let to = text(v, "to");
    let mut access = Vec::new();
    for item in list(v, "access_list") {
        access.push(AccessListItem { address: addr(text(item, "address"))?, storage_keys: strings(item, "storage_keys")? });
    }
    let mut auths = Vec::new();
    for a in list(v, "authorization_list") {
        let inner = Authorization {
            chain_id: word(text(a, "chain_id"))?,
            address: addr(text(a, "address"))?,
            nonce: uint(a, "nonce")?,
        };
        let (r, s) = (word(text(a, "r"))?, word(text(a, "s"))?);
        auths.push(Either::Left(SignedAuthorization::new_unchecked(inner, uint(a, "y_parity")? as u8, r, s)));
    }
    Ok(Tx {
        env: TxEnv {
            tx_type: kind,
            caller: addr(text(v, "from"))?,
            gas_limit: uint(v, "gas")?,
            gas_price: small(text(v, price))?,
            kind: if to.is_empty() { TxKind::Create } else { TxKind::Call(addr(to)?) },
            value: word(text(v, "value"))?,
            data: bytes(text(v, "input"))?,
            nonce: uint(v, "nonce")?,
            chain_id: Some(chain_id),
            access_list: AccessList(access),
            gas_priority_fee: if dynamic { Some(small(text(v, "max_priority_fee_per_gas"))?) } else { None },
            blob_hashes: strings(v, "blob_versioned_hashes")?,
            max_fee_per_blob_gas: small(text(v, "max_fee_per_blob_gas"))?,
            authorization_list: auths,
        },
        expected_gas: uint(v, "expected_gas_used")?,
        expected_success: v.get("expected_status").and_then(Value::as_bool).ok_or("missing expected_status")?,
    })
}

fn block(v: &Value, chain_id: u64) -> R<Block> {
    let excess = v.get("excess_blob_gas").and_then(Value::as_u64).unwrap_or(0);
    let number = uint(v, "number")?;
    let mut withdrawals = Vec::new();
    for w in list(v, "withdrawals") {
        withdrawals.push((addr(text(w, "address"))?, U256::from(uint(w, "amount_gwei")?) * U256::from(1_000_000_000u64)));
    }
    let root = text(v, "parent_beacon_block_root");
    Ok(Block {
        number,
        hash: hash(text(v, "hash"))?,
        parent_hash: hash(text(v, "parent_hash"))?,
        beacon_root: if root.is_empty() { None } else { Some(hash(root)?) },
        env: BlockEnv {
            number: U256::from(number),
            beneficiary: addr(text(v, "coinbase"))?,
            timestamp: U256::from(uint(v, "timestamp")?),
            gas_limit: uint(v, "gas_limit")?,
            basefee: small(text(v, "base_fee"))?,
            difficulty: U256::ZERO,
            prevrandao: Some(hash(text(v, "prev_randao"))?),
            blob_excess_gas_and_price: Some(BlobExcessGasAndPrice::new(excess, BLOB_UPDATE_FRACTION)),
            ..BlockEnv::default()
        },
        withdrawals,
        txs: list(v, "transactions").iter().map(|t| tx(t, chain_id)).collect::<R<_>>()?,
    })
}

pub fn code(raw: Bytes) -> R<(B256, Bytecode)> {
    if raw.is_empty() {
        return Ok((KECCAK_EMPTY, Bytecode::default()));
    }
    let code = Bytecode::new_raw_checked(raw).map_err(|e| format!("bad bytecode: {e}"))?;
    Ok((code.hash_slow(), code))
}

pub fn parse(v: &Value) -> R<Bundle> {
    let chain_id = uint(v, "chain_id")?;
    let mut ids = Vec::new();
    let mut codes = HashMap::default();
    for c in list(v, "codes") {
        let (hash, code) = code(bytes(c.as_str().unwrap_or(""))?)?;
        ids.push(hash);
        codes.insert(hash, code);
    }
    codes.insert(KECCAK_EMPTY, Bytecode::default());

    let mut seeds = Vec::new();
    for a in list(v, "accounts") {
        let address = addr(text(a, "address"))?;
        let tag = |x: Option<&Value>, or: usize| x.and_then(Value::as_u64).map_or(or, |n| n as usize);
        let first = (tag(a.get("first_block"), 0), tag(a.get("first_tx"), 0));
        let exact = a.get("exact_pre_start").and_then(Value::as_bool).unwrap_or(false);
        let code_hash = match tag(a.get("code_id"), 0) {
            0 => KECCAK_EMPTY,
            id => *ids.get(id).ok_or("code_id out of range")?,
        };
        let info = Lite { balance: word(text(a, "balance"))?, nonce: uint(a, "nonce")?, code_hash };
        seeds.push(Seed { key: Key::Info(address), val: Val::Info(info.normalize()), first, at_start: exact || first == (0, 0) });
        for s in list(a, "storage").iter().filter_map(Value::as_array).filter(|s| s.len() >= 2) {
            let at = (tag(s.get(2), first.0), tag(s.get(3), first.1));
            let (slot, val) = (word(s[0].as_str().unwrap_or(""))?, word(s[1].as_str().unwrap_or(""))?);
            seeds.push(Seed { key: Key::Slot(address, slot), val: Val::Slot(val), first: at, at_start: at == (0, 0) });
        }
    }

    let blocks: Vec<Block> = list(v, "blocks").iter().map(|b| block(b, chain_id)).collect::<R<_>>()?;
    if blocks.is_empty() {
        return Err("bundle has no blocks".into());
    }
    let mut hashes = HashMap::default();
    if let Some(map) = v.get("ancestor_hashes").and_then(Value::as_object) {
        for (n, h) in map {
            hashes.insert(n.parse().map_err(|_| format!("bad ancestor {n}"))?, hash(h.as_str().unwrap_or(""))?);
        }
    }
    for b in &blocks {
        hashes.insert(b.number - 1, b.parent_hash);
        hashes.insert(b.number, b.hash);
    }
    Ok(Bundle { chain_id, codes, seeds, blocks, hashes })
}

pub fn load(path: &str) -> R<(Value, Bundle)> {
    let raw = std::fs::read(path).map_err(|e| format!("{path}: {e}"))?;
    let json = serde_json::from_slice(&raw).map_err(|e| format!("{path}: {e}"))?;
    let bundle = parse(&json)?;
    Ok((json, bundle))
}
