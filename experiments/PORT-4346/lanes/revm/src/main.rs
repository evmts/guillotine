#[path = "../../common/lane.rs"]
mod lane;

use lane::{Answer, Engine, Fallible, Workload, address, blob, int, small, word};
use revm::{
    ExecuteEvm, MainBuilder, MainContext, MainnetEvm,
    context::{BlockEnv, CfgEnv, Context, Journal, TxEnv},
    context_interface::result::ExecutionResult,
    database::InMemoryDB,
    primitives::{Address, B256, TxKind, U256, hardfork::SpecId},
    state::{AccountInfo, Bytecode},
};

#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

type Ctx = Context<BlockEnv, TxEnv, CfgEnv, InMemoryDB, Journal<InMemoryDB>, ()>;

struct Revm {
    evm: MainnetEvm<Ctx>,
    tx: TxEnv,
}

impl Revm {
    /// `transact` finalizes the journal and never commits, so the next call sees the same pre-state.
    fn run(&mut self) -> Fallible<ExecutionResult> {
        let out = self.evm.transact(self.tx.clone()).map_err(|e| format!("{e:?}"))?;
        Ok(std::hint::black_box(out).result)
    }
}

impl Engine for Revm {
    fn call(&mut self) -> Fallible<(bool, u64)> {
        let r = self.run()?;
        Ok((r.is_success(), r.tx_gas_used()))
    }

    fn answer(&mut self) -> Fallible<Answer> {
        let r = self.run()?;
        let output = r.output().map(|o| o.to_vec()).unwrap_or_default();
        Ok(Answer { success: r.is_success(), gas: r.tx_gas_used(), output })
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
    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(spec);
    cfg = cfg.disable_tx_chain_id_check();
    cfg.chain_id = small(&w.block.chain_id)?;
    let block = BlockEnv {
        number: u(&w.block.number)?,
        beneficiary: Address::from(address(&w.block.coinbase)?),
        timestamp: u(&w.block.timestamp)?,
        gas_limit: small(&w.block.gas_limit)?,
        basefee: small(&w.block.basefee)?,
        prevrandao: Some(B256::from(word(&w.block.prevrandao)?)),
        ..BlockEnv::default()
    };
    let mut db = InMemoryDB::default();
    for a in &w.accounts {
        let who = Address::from(address(&a.address)?);
        let code = Bytecode::new_raw(blob(&a.code)?.into());
        let info = AccountInfo {
            balance: u(&a.balance)?,
            nonce: a.nonce,
            code_hash: code.hash_slow(),
            code: Some(code),
            ..AccountInfo::default()
        };
        db.insert_account_info(who, info);
        for [k, v] in &a.storage {
            db.insert_account_storage(who, u(k)?, u(v)?).map_err(|e| format!("{e:?}"))?;
        }
    }
    let tx = TxEnv::builder()
        .caller(Address::from(address(&w.tx.caller)?))
        .gas_limit(small(&w.tx.gas_limit)?)
        .gas_price(int(&w.tx.gas_price)?)
        .kind(TxKind::Call(Address::from(address(&w.tx.to)?)))
        .value(u(&w.tx.value)?)
        .data(blob(&w.tx.input)?.into())
        .nonce(w.tx.nonce)
        .build()
        .map_err(|e| format!("{e:?}"))?;
    let evm = Context::mainnet().with_db(db).with_cfg(cfg).with_block(block).build_mainnet();
    Ok(Box::new(Revm { evm, tx }))
}

fn main() {
    lane::main("revm", load);
}
