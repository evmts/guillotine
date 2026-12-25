#[path = "../../common/lane.rs"]
mod lane;

use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, ExecutionConfig, Precompiles, SpecId, Version,
    bytecode::Bytecode,
    env::BlockEnvExt,
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, EmptyDB},
};
use lane::{Answer, Engine, Fallible, Workload, address, blob, int, small, word};

#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

struct Evm2 {
    evm: Evm<'static, BaseEvmTypes>,
    tx: RecoveredTxEnvelope,
}

impl Engine for Evm2 {
    fn call(&mut self) -> Fallible<(bool, u64)> {
        let r = std::hint::black_box(self.evm.call_tx(&self.tx)).map_err(|e| format!("{e:?}"))?;
        Ok((r.is_success(), r.tx_gas_used()))
    }

    fn answer(&mut self) -> Fallible<Answer> {
        let r = self.evm.call_tx(&self.tx).map_err(|e| format!("{e:?}"))?;
        Ok(Answer { success: r.is_success(), gas: r.tx_gas_used(), output: r.output.to_vec() })
    }
}

fn u(s: &str) -> Fallible<U256> {
    word(s).map(U256::from_be_bytes)
}

fn load(w: Workload) -> Fallible<Box<dyn Engine>> {
    let spec = match w.hardfork.as_str() {
        "SHANGHAI" => SpecId::SHANGHAI,
        "CANCUN" => SpecId::CANCUN,
        "PRAGUE" => SpecId::PRAGUE,
        "OSAKA" => SpecId::OSAKA,
        other => return Err(format!("unsupported hardfork {other}")),
    };
    let mut version = Version::new(spec);
    version.chain_id = small(&w.block.chain_id)?;
    let block = BlockEnvExt {
        number: u(&w.block.number)?,
        beneficiary: Address::from(address(&w.block.coinbase)?),
        timestamp: u(&w.block.timestamp)?,
        gas_limit: u(&w.block.gas_limit)?,
        basefee: u(&w.block.basefee)?,
        prevrandao: u(&w.block.prevrandao)?,
        ..BlockEnvExt::default()
    };
    let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
        ExecutionConfig::for_spec_and_version(spec, version),
        spec,
        block,
        ethereum_tx_registry(spec),
        EmptyDB::default(),
        Precompiles::base(spec),
    );
    let db = evm.overlay_db_mut();
    for a in &w.accounts {
        let who = Address::from(address(&a.address)?);
        let code = Bytecode::from_stored(blob(&a.code)?.into());
        let _ = code.legacy_jump_table(); // analyse before timing starts
        let mut info = AccountInfo::default().with_code(code);
        info.balance = u(&a.balance)?;
        info.nonce = a.nonce;
        db.insert_account_info(&who, info);
        for [k, v] in &a.storage {
            db.insert_account_storage(&who, &u(k)?, &u(v)?);
        }
    }
    let tx = TxLegacy {
        chain_id: None,
        nonce: w.tx.nonce,
        gas_price: int(&w.tx.gas_price)?,
        gas_limit: small(&w.tx.gas_limit)?,
        to: TxKind::Call(Address::from(address(&w.tx.to)?)),
        value: u(&w.tx.value)?,
        input: blob(&w.tx.input)?.into(),
    };
    let tx = Recovered::new_unchecked(TxEnvelope::Legacy(tx), Address::from(address(&w.tx.caller)?));
    Ok(Box::new(Evm2 { evm, tx }))
}

fn main() {
    lane::main("evm2", load);
}
