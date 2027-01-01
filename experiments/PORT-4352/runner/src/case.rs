//! Typed benchmark case, decoded once from the suite's fixture schema.
use alloy_primitives::keccak256;
use suite_core::{Workload, parse_bytes, parse_fixed, parse_u64, parse_u128};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fork {
    Cancun,
    Osaka,
}

#[derive(Clone)]
pub struct Account {
    pub address: [u8; 20],
    pub balance: [u8; 32],
    pub nonce: u64,
    pub code: Vec<u8>,
    pub slots: Vec<([u8; 32], [u8; 32])>,
}

#[derive(Clone)]
pub struct Case {
    pub name: String,
    pub fork: Fork,
    pub number: u64,
    pub timestamp: u64,
    pub block_gas_limit: u64,
    pub base_fee: u64,
    pub chain_id: u64,
    pub coinbase: [u8; 20],
    pub prevrandao: [u8; 32],
    pub accounts: Vec<Account>,
    pub from: [u8; 20],
    pub to: [u8; 20],
    pub nonce: u64,
    pub gas_limit: u64,
    pub gas_price: u128,
    pub value: [u8; 32],
    pub input: Vec<u8>,
}

impl Case {
    pub fn decode(w: &Workload) -> Result<Self, String> {
        let fork = match w.hardfork.as_str() {
            "CANCUN" => Fork::Cancun,
            "OSAKA" => Fork::Osaka,
            other => return Err(format!("{}: unsupported hardfork {other}", w.name)),
        };
        let accounts = w
            .accounts
            .iter()
            .map(|a| Account {
                address: parse_fixed(&a.address),
                balance: parse_fixed(&a.balance),
                nonce: a.nonce,
                code: parse_bytes(&a.code),
                slots: a
                    .storage
                    .iter()
                    .map(|[k, v]| (parse_fixed(k), parse_fixed(v)))
                    .collect(),
            })
            .collect();
        Ok(Self {
            name: w.name.clone(),
            fork,
            number: parse_u64(&w.block.number),
            timestamp: parse_u64(&w.block.timestamp),
            block_gas_limit: parse_u64(&w.block.gas_limit),
            base_fee: parse_u64(&w.block.basefee),
            chain_id: parse_u64(&w.block.chain_id),
            coinbase: parse_fixed(&w.block.coinbase),
            prevrandao: parse_fixed(&w.block.prevrandao),
            accounts,
            from: parse_fixed(&w.tx.caller),
            to: parse_fixed(&w.tx.to),
            nonce: w.tx.nonce,
            gas_limit: parse_u64(&w.tx.gas_limit),
            gas_price: parse_u128(&w.tx.gas_price),
            value: parse_fixed(&w.tx.value),
            input: parse_bytes(&w.tx.input),
        })
    }

    /// Total bytes of code the case installs.
    pub fn code_bytes(&self) -> usize {
        self.accounts.iter().map(|a| a.code.len()).sum()
    }

    /// The same program under a code hash nobody has seen: every contract gets 33
    /// unreachable bytes after its last byte (one INVALID, then 32 derived from
    /// `seed`). `run` proves on every call that gas and output did not change.
    pub fn salted(&self, seed: u64) -> Self {
        let mut fresh = self.clone();
        for account in fresh.accounts.iter_mut().filter(|a| !a.code.is_empty()) {
            let tail = keccak256([&seed.to_be_bytes()[..], &account.address[..]].concat());
            account.code.push(0xfe);
            account.code.extend_from_slice(tail.as_slice());
        }
        fresh
    }
}
