//! revm executing the same capsules: an independent check of the recorded reads, writes and logs.

use crate::{
    Result,
    bundle::Tx,
    capsule::{Acct, Action, BlockHead, Outcome, Write, logs_digest},
    state::{CapsuleView, Escape, Tap, withdraw},
};
use revm::{
    Context, Database, ExecuteEvm, MainBuilder, MainContext, SystemCallEvm,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::{
        block::BlobExcessGasAndPrice,
        either::Either,
        transaction::{AccessList, AccessListItem, Authorization, SignedAuthorization},
    },
    database_interface::DBErrorMarker,
    primitives::{Address, B256, KECCAK_EMPTY, TxKind, U256, hardfork::SpecId},
    state::{AccountInfo, Bytecode},
};
use std::rc::Rc;

/// Blob base fee update fraction of BPO2, as in `bench/blocks/runners/revm`.
const BLOB_UPDATE_FRACTION: u64 = 11_684_671;

impl DBErrorMarker for Escape {}

struct RevmDb(Tap<CapsuleView>);

impl Database for RevmDb {
    type Error = Escape;

    fn basic(&mut self, address: Address) -> Result<Option<AccountInfo>, Escape> {
        let Some(a) = self.0.account(&address)? else {
            return Ok(None);
        };
        let code = if a.code == KECCAK_EMPTY {
            Bytecode::default()
        } else {
            let hash = a.code;
            self.0
                .view
                .codes
                .revm(&hash)
                .ok_or_else(|| Escape(format!("code {hash}")))?
        };
        Ok(Some(AccountInfo {
            balance: a.balance,
            nonce: a.nonce,
            code_hash: a.code,
            code: Some(code),
            ..Default::default()
        }))
    }
    fn code_by_hash(&mut self, hash: B256) -> Result<Bytecode, Escape> {
        self.0
            .view
            .codes
            .revm(&hash)
            .ok_or_else(|| Escape(format!("code {hash}")))
    }
    fn storage(&mut self, address: Address, key: U256) -> Result<U256, Escape> {
        self.0.slot(&address, &key)
    }
    fn block_hash(&mut self, number: u64) -> Result<B256, Escape> {
        self.0.hash(&U256::from(number))
    }
}

pub fn run(head: &BlockHead, action: &Action, tap: Tap<CapsuleView>) -> Result<Outcome> {
    if let Action::Withdrawals(list) = action {
        return withdraw(&tap, list);
    }
    let capsule = Rc::clone(&tap.view.capsule);
    let escaped = Rc::clone(&tap.escaped);
    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(SpecId::OSAKA);
    cfg.chain_id = 1;
    let mut evm = Context::mainnet()
        .with_db(RevmDb(tap))
        .with_cfg(cfg)
        .with_block(BlockEnv {
            number: U256::from(head.number),
            beneficiary: head.coinbase,
            timestamp: U256::from(head.timestamp),
            gas_limit: head.gas_limit,
            basefee: head.base_fee.try_into()?,
            difficulty: U256::ZERO,
            prevrandao: Some(head.randao),
            blob_excess_gas_and_price: Some(BlobExcessGasAndPrice::new(
                head.excess_blob_gas,
                BLOB_UPDATE_FRACTION,
            )),
            ..Default::default()
        })
        .build_mainnet();
    let done = match action {
        Action::System { target, data } => evm.system_call(*target, data.clone()),
        Action::Tx(tx) => evm.transact(tx_env(tx)?),
        Action::Withdrawals(_) => unreachable!("handled above"),
    }
    .map_err(|e| format!("rejected: {e:?}"))?;
    if let Some(key) = escaped.take() {
        return Err(Escape(key).into());
    }

    let mut writes = Vec::new();
    for (address, account) in &done.state {
        if !account.is_touched() {
            continue;
        }
        let old = capsule.reads.account(address).flatten();
        let gone = account.is_selfdestructed() || account.info.is_empty();
        let new = (!gone).then(|| Acct {
            balance: account.info.balance,
            nonce: account.info.nonce,
            code: account.info.code_hash,
        });
        if old != new {
            writes.push(Write::Account(*address, new));
        }
        if account.is_selfdestructed() {
            if old.is_some_and(|a| a.code != KECCAK_EMPTY) {
                writes.push(Write::Wipe(*address));
            }
            continue;
        }
        for (key, slot) in &account.storage {
            if slot.is_changed() {
                writes.push(Write::Slot(*address, *key, slot.present_value()));
            }
        }
    }
    writes.sort_unstable();
    Ok(Outcome {
        status: done.result.is_success(),
        gas: match action {
            // The two engines report system-call gas differently and no receipt covers it.
            Action::System { .. } => capsule.outcome.gas,
            _ => done.result.tx_gas_used(),
        },
        logs: logs_digest(done.result.logs()),
        writes,
    })
}

fn tx_env(tx: &Tx) -> Result<TxEnv> {
    let dynamic = tx.r#type >= 2;
    let price = if dynamic {
        tx.max_fee_per_gas
    } else {
        tx.gas_price
    };
    Ok(TxEnv {
        tx_type: tx.r#type,
        caller: tx.from,
        gas_limit: tx.gas,
        gas_price: price.try_into()?,
        kind: tx.to.map_or(TxKind::Create, TxKind::Call),
        value: tx.value,
        data: tx.input.clone(),
        nonce: tx.nonce,
        chain_id: Some(1),
        access_list: AccessList(
            tx.access_list
                .iter()
                .map(|a| AccessListItem {
                    address: a.address,
                    storage_keys: a.storage_keys.clone(),
                })
                .collect(),
        ),
        gas_priority_fee: if dynamic {
            Some(tx.max_priority_fee_per_gas.try_into()?)
        } else {
            None
        },
        blob_hashes: tx.blob_versioned_hashes.clone(),
        max_fee_per_blob_gas: tx.max_fee_per_blob_gas.try_into()?,
        authorization_list: tx
            .authorization_list
            .iter()
            .map(|a| {
                let auth = Authorization {
                    chain_id: a.chain_id,
                    address: a.address,
                    nonce: a.nonce,
                };
                Either::Left(SignedAuthorization::new_unchecked(
                    auth, a.y_parity, a.r, a.s,
                ))
            })
            .collect(),
    })
}
