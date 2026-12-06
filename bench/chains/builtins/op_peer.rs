//! Base Denim workloads use Karst's Osaka execution and Jovian-derived fee rules.
use super::*;
use op_revm::{DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction, constants};

pub const SLUG: &str = "base";
pub const TITLE: &str = "Base (`8453`, Denim/Osaka)";
pub const CHAIN_ID: u64 = 8453;
pub const BASE_FEE: u64 = 1_000_000;
pub const TIP: u64 = 500_000;
pub const DEFAULT: &str = "op-revm default";
pub const TUNED: &str = "op-revm Base-tuned";
pub const BASE_VAULT: Address = constants::BASE_FEE_RECIPIENT;
pub const L1_VAULT: Address = constants::L1_FEE_RECIPIENT;
pub const OPERATOR_VAULT: Address = constants::OPERATOR_FEE_RECIPIENT;

pub fn bench(fixture: &Fixture, envelope: &[u8], tuned: bool) -> Measurement {
    let seed = seed(fixture, tuned);
    let mut cfg = CfgEnv::new_with_spec(OpSpecId::KARST);
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(53_000_000),
        beneficiary: BENEFICIARY,
        timestamp: U256::from(1_793_901_600),
        gas_limit: 150_000_000,
        basefee: BASE_FEE,
        prevrandao: Some(B256::ZERO),
        ..Default::default()
    };
    let mut info = L1BlockInfo::default();
    info.l2_block = Some(block.number);
    info.l1_base_fee = U256::from(1_000_000_000u64);
    info.l1_base_fee_scalar = U256::from(1_368);
    info.l1_blob_base_fee = Some(U256::from(2_000_000_000u64));
    info.l1_blob_base_fee_scalar = Some(U256::from(810_949));
    info.operator_fee_scalar = Some(U256::from(500));
    info.operator_fee_constant = Some(U256::from(10_000));
    let tx = OpTransaction {
        base: tx(fixture, 0),
        enveloped_tx: Some(Bytes::copy_from_slice(envelope)),
        ..Default::default()
    };

    let make_vm = |db| {
        Context::op()
            .with_db(db)
            .with_cfg(cfg.clone())
            .with_block(block.clone())
            .with_chain(info.clone())
            .build_op()
    };
    let mut persistent = make_vm(seed.clone());
    measure(fixture, seed, |db| {
        let tx = tx.clone();
        let mut fresh;
        let start = Instant::now();
        let vm = if tuned {
            persistent.0.ctx.journaled_state.database = db;
            persistent.0.ctx.chain = info.clone();
            &mut persistent
        } else {
            fresh = make_vm(db);
            &mut fresh
        };
        let res = vm.transact_commit(tx).expect("op-revm transaction");
        let elapsed = start.elapsed().as_nanos();
        (
            digest(fixture, &vm.0.ctx.journaled_state.database, &res, 0),
            elapsed,
        )
    })
}
