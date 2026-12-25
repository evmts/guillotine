//! Counterfactual block replay: record a block range once, then answer "what if this contract,
//! slot, balance, input or gas price had been different?" by re-executing only the transactions
//! whose inputs the edit reaches.

pub mod bundle;
pub mod edit;
pub mod engine;
pub mod generate;
pub mod reference;

use revm::{
    context::{BlockEnv, CfgEnv, result::ExecutionResult},
    primitives::{Address, B256, Bytes, KECCAK_EMPTY, U256, hardfork::SpecId, keccak256},
    state::AccountInfo,
};

/// Position in the replay. Every state read sees exactly the writes of smaller versions.
pub type Ver = u32;

/// Account fields that execution can observe.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Lite {
    pub balance: U256,
    pub nonce: u64,
    pub code_hash: B256,
}

impl Lite {
    pub const EMPTY: Self = Self { balance: U256::ZERO, nonce: 0, code_hash: KECCAK_EMPTY };

    /// EIP-161: an empty account is the same as no account.
    pub fn normalize(self) -> Option<Self> {
        (self != Self::EMPTY).then_some(self)
    }

    pub fn from_info(info: &AccountInfo) -> Option<Self> {
        let code_hash = if info.code_hash.is_zero() { KECCAK_EMPTY } else { info.code_hash };
        Self { balance: info.balance, nonce: info.nonce, code_hash }.normalize()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Key {
    Info(Address),
    Slot(Address, U256),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Val {
    Info(Option<Lite>),
    Slot(U256),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Success,
    Revert,
    Halt,
    /// Rejected before execution (nonce, balance, ...). It leaves no state behind.
    Invalid,
    Dropped,
}

/// Everything a receipt reader can see, with logs and return data reduced to one digest.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Outcome {
    pub status: Status,
    pub gas: u64,
    pub digest: B256,
}

impl Outcome {
    pub const DROPPED: Self = Self { status: Status::Dropped, gas: 0, digest: B256::ZERO };
    pub const INVALID: Self = Self { status: Status::Invalid, gas: 0, digest: B256::ZERO };

    pub fn from_result(result: &ExecutionResult) -> Self {
        let status = match result {
            ExecutionResult::Success { .. } => Status::Success,
            ExecutionResult::Revert { .. } => Status::Revert,
            ExecutionResult::Halt { .. } => Status::Halt,
        };
        let mut raw = Vec::with_capacity(256);
        for log in result.logs() {
            raw.extend_from_slice(log.address.as_slice());
            raw.push(log.data.topics().len() as u8);
            for topic in log.data.topics() {
                raw.extend_from_slice(topic.as_slice());
            }
            raw.extend_from_slice(&(log.data.data.len() as u64).to_be_bytes());
            raw.extend_from_slice(&log.data.data);
        }
        raw.push(0xff);
        if let Some(output) = result.output() {
            raw.extend_from_slice(output);
        }
        Self { status, gas: result.tx_gas_used(), digest: keccak256(&raw) }
    }
}

/// One step of the replay, in execution order.
#[derive(Clone, Debug)]
pub enum Step {
    /// Block boundary where state edits land. Does nothing in the original history.
    Edit,
    System { to: Address, data: Bytes },
    Tx { index: usize },
    Withdrawals(Vec<(Address, U256)>),
}

#[derive(Clone, Debug)]
pub struct Node {
    pub block: usize,
    pub step: Step,
}

/// Flattens the bundle into the step order used by `bench/blocks/runners/revm`.
pub fn schedule(bundle: &bundle::Bundle) -> Vec<Node> {
    let mut nodes = Vec::new();
    for (block, b) in bundle.blocks.iter().enumerate() {
        let mut push = |step| nodes.push(Node { block, step });
        push(Step::Edit);
        if let Some(root) = b.beacon_root {
            push(Step::System { to: bundle::BEACON_ROOTS, data: Bytes::copy_from_slice(root.as_slice()) });
        }
        push(Step::System { to: bundle::HISTORY, data: Bytes::copy_from_slice(b.parent_hash.as_slice()) });
        (0..b.txs.len()).for_each(|index| push(Step::Tx { index }));
        push(Step::System { to: bundle::WITHDRAWAL_REQUESTS, data: Bytes::new() });
        push(Step::System { to: bundle::CONSOLIDATION_REQUESTS, data: Bytes::new() });
        let mut credits: Vec<(Address, U256)> = Vec::new();
        for &(to, wei) in b.withdrawals.iter().filter(|(_, wei)| !wei.is_zero()) {
            match credits.iter_mut().find(|(seen, _)| *seen == to) {
                Some((_, sum)) => *sum += wei,
                None => credits.push((to, wei)),
            }
        }
        push(Step::Withdrawals(credits));
    }
    nodes
}

pub fn config(chain_id: u64, edits: &edit::Edits) -> CfgEnv {
    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(SpecId::OSAKA);
    cfg.chain_id = chain_id;
    cfg.tx_chain_id_check = false;
    if !edits.gas.is_empty() {
        let mut params = cfg.gas_params.clone();
        params.override_gas(edits.gas.iter().copied());
        cfg.set_gas_params(params);
    }
    cfg
}

pub fn first_block(bundle: &bundle::Bundle) -> BlockEnv {
    bundle.blocks[0].env.clone()
}
