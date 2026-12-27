//! revm behind the C ABI of the reference library, so that ref.zig drives it like every other executor.

use crate::abi;
use crate::executor::{Account, BlockInput, Executor, Receipt, Tx};
use revm::primitives::{Address, B256, U256};
use std::ffi::{c_void, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

const FLAG_OUTPUTS: u32 = 1;
const FLAG_LOGS: u32 = 2;

/// An executor and the memory behind its last result.
struct Handle {
    executor: Executor,
    flags: u32,
    receipts: Vec<Receipt>,
    logs: Vec<Vec<abi::Log>>,
    receipts_out: Vec<abi::Receipt>,
    accounts: Vec<Account>,
    slots: Vec<Vec<abi::Slot>>,
    accounts_out: Vec<abi::Account>,
}

/// Runs `body` and turns errors and panics into a message. Messages are leaked: they are rare and the ABI
/// promises that they stay valid.
fn guard(body: impl FnOnce() -> Result<(), String>) -> abi::Failure {
    let message = match catch_unwind(AssertUnwindSafe(body)) {
        Ok(Ok(())) => return ptr::null(),
        Ok(Err(message)) if message == "BeneficiaryOverflow" => return c"BeneficiaryOverflow".as_ptr(),
        Ok(Err(message)) if message == "SenderOverflow" => return c"SenderOverflow".as_ptr(),
        Ok(Err(message)) => message,
        Err(_) => "revm panicked".to_string(),
    };
    CString::new(message.replace('\0', " ")).unwrap_or_default().into_raw()
}

unsafe extern "C" fn create<const FORK: u32>(config: *const abi::Config, out: *mut *mut c_void) -> abi::Failure {
    guard(|| {
        let handle = Handle {
            executor: Executor::new(FORK)?,
            flags: (*config).flags,
            receipts: Vec::new(),
            logs: Vec::new(),
            receipts_out: Vec::new(),
            accounts: Vec::new(),
            slots: Vec::new(),
            accounts_out: Vec::new(),
        };
        *out = Box::into_raw(Box::new(handle)).cast();
        Ok(())
    })
}

unsafe extern "C" fn destroy(handle: *mut c_void) {
    drop(Box::from_raw(handle.cast::<Handle>()));
}

unsafe extern "C" fn load(handle: *mut c_void, accounts: *const abi::Account, count: usize) -> abi::Failure {
    let handle = &mut *handle.cast::<Handle>();
    guard(|| {
        let accounts = abi::items(accounts, count).iter().map(|account| Account {
            address: Address::from(account.address),
            nonce: account.nonce,
            balance: U256::from_limbs(account.balance),
            code: abi::items(account.code.ptr, account.code.len).to_vec(),
            storage: abi::items(account.slots, account.slot_count)
                .iter()
                .map(|slot| (U256::from_limbs(slot.key), U256::from_limbs(slot.value)))
                .collect(),
        });
        handle.executor.load(accounts.collect())
    })
}

unsafe fn transaction(tx: &abi::Transaction) -> Tx {
    let accesses = abi::items(tx.accesses, tx.access_count).iter().map(|access| {
        let keys = abi::items(access.keys, access.key_count);
        (Address::from(access.address), keys.iter().map(|key| U256::from_limbs(*key)).collect())
    });
    Tx {
        kind: tx.kind as u8,
        from: Address::from(tx.from),
        to: if tx.creates != 0 { None } else { Some(Address::from(tx.to)) },
        nonce: tx.nonce,
        gas_limit: tx.gas_limit,
        max_fee: U256::from_limbs(tx.max_fee),
        priority_fee: U256::from_limbs(tx.priority_fee),
        value: U256::from_limbs(tx.value),
        data: abi::items(tx.data.ptr, tx.data.len).to_vec(),
        access_list: accesses.collect(),
    }
}

unsafe fn block(source: &abi::Block) -> BlockInput {
    BlockInput {
        coinbase: Address::from(source.coinbase),
        number: source.number,
        timestamp: source.timestamp,
        gas_limit: source.gas_limit,
        base_fee: U256::from_limbs(source.base_fee),
        blob_base_fee: U256::from_limbs(source.blob_base_fee),
        prevrandao: U256::from_limbs(source.prevrandao),
        chain_id: source.chain_id,
        hashes: abi::items(source.hashes, source.hash_count).iter().map(|hash| B256::from(*hash)).collect(),
    }
}

unsafe extern "C" fn execute(handle: *mut c_void, batch: *const abi::Batch, out: *mut abi::Outcome) -> abi::Failure {
    let handle = &mut *handle.cast::<Handle>();
    let batch = &*batch;
    guard(|| {
        let txs = abi::items(batch.transactions, batch.count).iter().map(|tx| transaction(tx)).collect();
        handle.receipts = handle.executor.execute(txs, &block(&batch.block))?;
        handle.publish();
        *out = abi::Outcome {
            receipts: handle.receipts_out.as_ptr(),
            stats: abi::Stats {
                ns: handle.executor.last_ns,
                gas: handle.receipts.iter().map(|receipt| receipt.gas_used).sum(),
                threads: 1,
                executions: handle.receipts.len() as u64,
                ..Default::default()
            },
        };
        Ok(())
    })
}

impl Handle {
    /// Fills the C arrays that point into the owned results.
    fn publish(&mut self) {
        let (outputs, logs) = (self.flags & FLAG_OUTPUTS != 0, self.flags & FLAG_LOGS != 0);
        self.logs = self.receipts.iter().map(|receipt| if logs { log_array(receipt) } else { Vec::new() }).collect();
        self.receipts_out = self
            .receipts
            .iter()
            .zip(&self.logs)
            .map(|(receipt, logs)| abi::Receipt {
                gas_used: receipt.gas_used,
                gas_refund: receipt.gas_refund,
                output: abi::Bytes::from(if outputs { &receipt.output } else { &[] }),
                logs: logs.as_ptr(),
                log_count: logs.len(),
                status: receipt.status,
                has_created: receipt.created.is_some() as u32,
                created: receipt.created.unwrap_or_default().into_array(),
                reserved: [0; 4],
            })
            .collect();
    }
}

fn log_array(receipt: &Receipt) -> Vec<abi::Log> {
    let logs = receipt.logs.iter().map(|log| {
        let mut topics = [[0; 4]; 4];
        for (out, topic) in topics.iter_mut().zip(log.data.topics()) {
            *out = U256::from_be_bytes(topic.0).into_limbs();
        }
        abi::Log {
            topics,
            data: abi::Bytes::from(&log.data.data),
            address: log.address.into_array(),
            topic_count: log.data.topics().len() as u32,
        }
    });
    logs.collect()
}

unsafe extern "C" fn dump(handle: *mut c_void, out: *mut abi::State) -> abi::Failure {
    let handle = &mut *handle.cast::<Handle>();
    guard(|| {
        handle.accounts = handle.executor.dump()?;
        let slots = handle.accounts.iter().map(|account| {
            let slots = account.storage.iter();
            slots.map(|(key, value)| abi::Slot { key: key.into_limbs(), value: value.into_limbs() }).collect()
        });
        handle.slots = slots.collect();
        handle.accounts_out = handle
            .accounts
            .iter()
            .zip(&handle.slots)
            .map(|(account, slots)| abi::Account {
                balance: account.balance.into_limbs(),
                nonce: account.nonce,
                code: abi::Bytes::from(&account.code),
                slots: slots.as_ptr(),
                slot_count: slots.len(),
                address: account.address.into_array(),
                reserved: [0; 4],
            })
            .collect();
        *out = abi::State { accounts: handle.accounts_out.as_ptr(), count: handle.accounts_out.len() };
        Ok(())
    })
}

const fn engine<const FORK: u32>() -> abi::Engine {
    abi::Engine { create: create::<FORK>, destroy, load, execute, dump }
}

static ENGINES: [abi::Engine; 3] = [engine::<0>(), engine::<1>(), engine::<2>()];

/// The executor of a fork (values of types.Fork), or null.
#[no_mangle]
pub extern "C" fn gref_revm_engine(fork: u32) -> *const abi::Engine {
    ENGINES.get(fork as usize).map_or(ptr::null(), |engine| engine as *const abi::Engine)
}
