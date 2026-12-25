//! Reader for the `guillotine-mainnet-blocks-v2` JSON bundles that `bench/blocks` replays.

use crate::Result;
use alloy_primitives::{Address, B256, Bytes, U256};
use serde::{Deserialize, Deserializer};
use std::{collections::HashMap, fs, path::Path};

/// Quantity that the fetcher writes as `""` when the field does not apply to the transaction type.
fn quantity<'de, D: Deserializer<'de>>(de: D) -> std::result::Result<U256, D::Error> {
    let text = String::deserialize(de)?;
    if text.is_empty() {
        return Ok(U256::ZERO);
    }
    text.parse().map_err(serde::de::Error::custom)
}

fn recipient<'de, D: Deserializer<'de>>(de: D) -> std::result::Result<Option<Address>, D::Error> {
    let text = String::deserialize(de)?;
    if text.is_empty() {
        return Ok(None);
    }
    text.parse().map(Some).map_err(serde::de::Error::custom)
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Access {
    pub address: Address,
    pub storage_keys: Vec<B256>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Auth {
    pub chain_id: U256,
    pub address: Address,
    pub nonce: u64,
    pub y_parity: u8,
    pub r: U256,
    pub s: U256,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Tx {
    pub r#type: u8,
    pub from: Address,
    #[serde(deserialize_with = "recipient")]
    pub to: Option<Address>,
    pub nonce: u64,
    pub gas: u64,
    #[serde(deserialize_with = "quantity")]
    pub gas_price: U256,
    #[serde(deserialize_with = "quantity")]
    pub max_fee_per_gas: U256,
    #[serde(deserialize_with = "quantity")]
    pub max_priority_fee_per_gas: U256,
    #[serde(deserialize_with = "quantity")]
    pub max_fee_per_blob_gas: U256,
    pub value: U256,
    pub input: Bytes,
    pub access_list: Vec<Access>,
    pub blob_versioned_hashes: Vec<B256>,
    pub authorization_list: Vec<Auth>,
    #[serde(default)]
    pub expected_gas_used: u64,
    #[serde(default)]
    pub expected_status: bool,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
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
    pub parent_beacon_block_root: B256,
    pub withdrawals: Vec<Withdrawal>,
    pub transactions: Vec<Tx>,
}

#[derive(Deserialize)]
pub struct Account {
    pub address: Address,
    pub balance: U256,
    pub nonce: u64,
    pub code_id: usize,
    pub first_block: usize,
    pub first_tx: usize,
    pub exact_pre_start: bool,
    pub storage: Vec<(U256, U256, usize, usize)>,
}

#[derive(Deserialize)]
pub struct Bundle {
    pub chain_id: u64,
    pub hardfork: String,
    pub ancestor_hashes: HashMap<u64, B256>,
    pub codes: Vec<Bytes>,
    pub accounts: Vec<Account>,
    pub blocks: Vec<Block>,
}

impl Bundle {
    pub fn load(path: &Path) -> Result<Self> {
        let bundle: Self = serde_json::from_slice(&fs::read(path)?)?;
        if bundle.chain_id != 1 || bundle.hardfork != "OSAKA" {
            return Err("expected an Osaka mainnet bundle".into());
        }
        if bundle.blocks.is_empty() {
            return Err("bundle has no blocks".into());
        }
        let linked = bundle
            .blocks
            .windows(2)
            .all(|w| w[0].number + 1 == w[1].number && w[0].hash == w[1].parent_hash);
        if !linked {
            return Err("bundle blocks are not contiguous".into());
        }
        if bundle
            .accounts
            .iter()
            .any(|a| a.code_id >= bundle.codes.len())
        {
            return Err("bundle contains an invalid code id".into());
        }
        Ok(bundle)
    }
}
