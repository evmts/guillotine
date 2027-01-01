//! The two files the tools exchange: the existing `guillotine-mainnet-blocks-v2` bundle and the
//! ledger, a list of what every step of a replay wrote. No engine types, so any engine can emit one.
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error as _};
use std::{collections::BTreeMap, fs, io::BufReader, path::Path};

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

fn encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut text = String::with_capacity(2 + bytes.len() * 2);
    text.push_str("0x");
    for byte in bytes {
        text.push(DIGITS[usize::from(byte >> 4)] as char);
        text.push(DIGITS[usize::from(byte & 15)] as char);
    }
    text
}

fn decode(text: &str) -> std::result::Result<Vec<u8>, String> {
    let digits = text.strip_prefix("0x").unwrap_or(text);
    let nibble = |digit: u8| {
        (digit as char)
            .to_digit(16)
            .map(|value| value as u8)
            .ok_or_else(|| format!("invalid hex {text:?}"))
    };
    let mut out = Vec::with_capacity(digits.len().div_ceil(2));
    let (head, tail) = digits.as_bytes().split_at(digits.len() % 2);
    if let [digit] = head {
        out.push(nibble(*digit)?);
    }
    for pair in tail.chunks_exact(2) {
        out.push(nibble(pair[0])? << 4 | nibble(pair[1])?);
    }
    Ok(out)
}

/// `N` big-endian bytes, written as `0x` hex. Short input is left-padded; empty input is zero.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Fixed<const N: usize>(pub [u8; N]);
pub type Word = Fixed<32>;
pub type Addr = Fixed<20>;

impl<const N: usize> Default for Fixed<N> {
    fn default() -> Self {
        Self([0; N])
    }
}

impl<const N: usize> Fixed<N> {
    pub fn parse(text: &str) -> std::result::Result<Self, String> {
        let bytes = decode(text)?;
        let skip = bytes.len().saturating_sub(N);
        if bytes[..skip].iter().any(|byte| *byte != 0) {
            return Err(format!("{text:?} does not fit in {N} bytes"));
        }
        let bytes = &bytes[skip..];
        let mut out = [0; N];
        out[N - bytes.len()..].copy_from_slice(bytes);
        Ok(Self(out))
    }
    pub fn is_zero(&self) -> bool {
        self.0 == [0; N]
    }
}

impl<const N: usize> std::fmt::Display for Fixed<N> {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str(&encode(&self.0))
    }
}

impl<const N: usize> Serialize for Fixed<N> {
    fn serialize<S: Serializer>(&self, out: S) -> std::result::Result<S::Ok, S::Error> {
        out.serialize_str(&encode(&self.0))
    }
}

impl<'de, const N: usize> Deserialize<'de> for Fixed<N> {
    fn deserialize<D: Deserializer<'de>>(input: D) -> std::result::Result<Self, D::Error> {
        Self::parse(&String::deserialize(input)?).map_err(D::Error::custom)
    }
}

#[derive(Clone, Default, PartialEq, Eq)]
pub struct Blob(pub Vec<u8>);

impl Serialize for Blob {
    fn serialize<S: Serializer>(&self, out: S) -> std::result::Result<S::Ok, S::Error> {
        out.serialize_str(&encode(&self.0))
    }
}

impl<'de> Deserialize<'de> for Blob {
    fn deserialize<D: Deserializer<'de>>(input: D) -> std::result::Result<Self, D::Error> {
        let text = String::deserialize(input)?;
        if text.len() % 2 == 1 {
            return Err(D::Error::custom("odd-length byte string"));
        }
        decode(&text).map(Self).map_err(D::Error::custom)
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Access {
    pub address: Addr,
    pub storage_keys: Vec<Word>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Authorization {
    pub chain_id: Word,
    pub address: Addr,
    pub nonce: u64,
    pub y_parity: u8,
    pub r: Word,
    pub s: Word,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Tx {
    pub r#type: u8,
    pub from: Addr,
    /// Empty for a contract creation.
    pub to: String,
    pub nonce: u64,
    pub gas: u64,
    pub gas_price: Word,
    pub max_fee_per_gas: Word,
    pub max_priority_fee_per_gas: Word,
    pub max_fee_per_blob_gas: Word,
    pub value: Word,
    pub input: Blob,
    pub access_list: Vec<Access>,
    pub blob_versioned_hashes: Vec<Word>,
    pub authorization_list: Vec<Authorization>,
    pub expected_gas_used: u64,
    pub expected_status: bool,
}

impl Tx {
    pub fn target(&self) -> Result<Option<Addr>> {
        if self.to.is_empty() {
            return Ok(None);
        }
        Ok(Some(Addr::parse(&self.to)?))
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Withdrawal {
    pub address: Addr,
    pub amount_gwei: u64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Block {
    pub number: u64,
    pub hash: Word,
    pub parent_hash: Word,
    pub timestamp: u64,
    pub coinbase: Addr,
    pub gas_limit: u64,
    pub gas_used: u64,
    pub base_fee: Word,
    pub prev_randao: Word,
    pub excess_blob_gas: u64,
    pub blob_gas_used: u64,
    pub parent_beacon_block_root: Word,
    pub withdrawals: Vec<Withdrawal>,
    pub transactions: Vec<Tx>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Account {
    pub address: Addr,
    pub balance: Word,
    pub nonce: u64,
    pub code_id: usize,
    pub first_block: usize,
    pub first_tx: usize,
    pub exact_pre_start: bool,
    /// `(slot, value, first_block, first_tx)`
    pub storage: Vec<(Word, Word, usize, usize)>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Bundle {
    pub schema: String,
    pub chain_id: u64,
    pub hardfork: String,
    pub start_block: u64,
    pub end_block: u64,
    pub block_count: usize,
    pub total_transactions: usize,
    pub total_gas_used: u64,
    pub ancestor_hashes: BTreeMap<String, Word>,
    pub codes: Vec<Blob>,
    pub accounts: Vec<Account>,
    pub blocks: Vec<Block>,
}

/// Balance, nonce and code hash after a step.
pub type Info = (Word, u64, Word);

/// What one step changed. Only real changes are listed; an account that ends a step empty is
/// written as `(0, 0, keccak(""))`.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Writes {
    #[serde(with = "pairs")]
    pub accounts: BTreeMap<Addr, Info>,
    #[serde(with = "pairs")]
    pub slots: BTreeMap<(Addr, Word), Word>,
}

/// Maps with structured keys, as sorted lists of pairs.
mod pairs {
    use super::*;
    pub fn serialize<K: Serialize, V: Serialize, S: Serializer>(
        map: &BTreeMap<K, V>,
        out: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        out.collect_seq(map)
    }
    pub fn deserialize<'de, K, V, D>(input: D) -> std::result::Result<BTreeMap<K, V>, D::Error>
    where
        K: Ord + Deserialize<'de>,
        V: Deserialize<'de>,
        D: Deserializer<'de>,
    {
        let list = Vec::<(K, V)>::deserialize(input)?;
        let count = list.len();
        let map: BTreeMap<_, _> = list.into_iter().collect();
        if map.len() != count {
            return Err(D::Error::custom("duplicate key in write set"));
        }
        Ok(map)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    /// System calls before the first transaction.
    Begin,
    Tx(usize),
    /// Withdrawals and system calls after the last transaction.
    End,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Step {
    pub block: usize,
    pub kind: Kind,
    pub status: bool,
    pub gas: u64,
    #[serde(flatten)]
    pub writes: Writes,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Ledger {
    pub schema: String,
    pub engine: String,
    /// Code deployed during the window. Its hash is recomputed on load, never trusted.
    pub codes: Vec<Blob>,
    pub steps: Vec<Step>,
}

pub const LEDGER_SCHEMA: &str = "port-4315-ledger-v1";

/// The steps of a bundle in serial order. A step's position is its sequence number.
pub fn schedule(bundle: &Bundle) -> Vec<(usize, Kind)> {
    let mut steps = Vec::new();
    for (index, block) in bundle.blocks.iter().enumerate() {
        steps.push((index, Kind::Begin));
        steps.extend((0..block.transactions.len()).map(|tx| (index, Kind::Tx(tx))));
        steps.push((index, Kind::End));
    }
    steps
}

pub fn read<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T> {
    let file = fs::File::open(path).map_err(|err| format!("{}: {err}", path.display()))?;
    Ok(serde_json::from_reader(BufReader::with_capacity(1 << 20, file))?)
}

pub fn write<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    fs::write(path, serde_json::to_vec(value)?)?;
    Ok(())
}

impl Bundle {
    pub fn check(&self) -> Result<()> {
        if self.chain_id != 1 || self.hardfork != "OSAKA" {
            return Err("expected an Osaka mainnet-rules bundle".into());
        }
        let linked = self.blocks.windows(2).all(|pair| {
            pair[0].number + 1 == pair[1].number && pair[0].hash == pair[1].parent_hash
        });
        if self.blocks.is_empty() || !linked {
            return Err("bundle blocks are not one contiguous chain".into());
        }
        if self.accounts.iter().any(|account| account.code_id >= self.codes.len()) {
            return Err("bundle account names a code that is not in the bundle".into());
        }
        Ok(())
    }
}
