//! Stock revm on Ethereum. Arbitrum adds a fixture-scoped ArbOS 40 adapter to
//! both peers, since upstream revm does not implement Nitro.
use super::*;
use revm::{MainBuilder, MainContext, primitives::hardfork::SpecId};

#[cfg(feature = "arbitrum")]
#[path = "arbos_peer.rs"]
mod arbos;

#[cfg(feature = "ethereum")]
pub const SLUG: &str = "ethereum";
#[cfg(feature = "ethereum")]
pub const TITLE: &str = "Ethereum (`1`, Osaka)";
#[cfg(feature = "ethereum")]
pub const CHAIN_ID: u64 = 1;
#[cfg(feature = "ethereum")]
pub const BASE_FEE: u64 = 20_000_000_000;
#[cfg(feature = "ethereum")]
pub const TIP: u64 = 2_000_000_000;
#[cfg(feature = "ethereum")]
pub const TUNED: &str = "revm Ethereum-tuned";
#[cfg(feature = "ethereum")]
pub const BASE_VAULT: Address = Address::ZERO;
#[cfg(feature = "ethereum")]
pub const L1_VAULT: Address = Address::ZERO;

#[cfg(feature = "arbitrum")]
pub use arbos::{BASE_FEE, BASE_VAULT, CHAIN_ID, L1_VAULT, SLUG, TIP, TITLE, TUNED};

pub const DEFAULT: &str = "revm default";
pub const OPERATOR_VAULT: Address = Address::ZERO;

pub fn bench(fixture: &Fixture, envelope: &[u8], tuned: bool) -> Measurement {
    let seed = seed(fixture, tuned);
    #[cfg(feature = "ethereum")]
    let (spec, number, timestamp, limit, coinbase, poster_gas) = (
        SpecId::OSAKA,
        24_000_000,
        1_765_000_000,
        36_000_000,
        BENEFICIARY,
        0,
    );
    #[cfg(feature = "ethereum")]
    let _ = envelope;
    #[cfg(feature = "arbitrum")]
    let (spec, number, timestamp, limit, coinbase, poster_gas) = (
        SpecId::PRAGUE,
        22_000_000,
        1_750_000_000,
        1 << 50,
        arbos::BATCH_POSTER,
        arbos::poster_gas(envelope),
    );
    let mut cfg = CfgEnv::new_with_spec(spec);
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(number),
        beneficiary: coinbase,
        timestamp: U256::from(timestamp),
        gas_limit: limit,
        basefee: BASE_FEE,
        prevrandao: Some(B256::ZERO),
        ..Default::default()
    };
    let tx = tx(fixture, poster_gas);
    let make_vm = |db| {
        let vm = Context::mainnet()
            .with_db(db)
            .with_cfg(cfg.clone())
            .with_block(block.clone())
            .build_mainnet();
        #[cfg(feature = "arbitrum")]
        let vm = vm.with_precompiles(arbos::Provider::new(poster_gas));
        vm
    };

    let mut persistent = make_vm(seed.clone());
    measure(fixture, seed, |db| {
        let tx = tx.clone();
        let mut fresh;
        let start = Instant::now();
        let vm = if tuned {
            persistent.ctx.journaled_state.database = db;
            &mut persistent
        } else {
            fresh = make_vm(db);
            &mut fresh
        };
        #[cfg(feature = "arbitrum")]
        arbos::prepay(&mut vm.ctx.journaled_state.database, poster_gas);
        let res = vm.transact_commit(tx).expect("revm transaction");
        #[cfg(feature = "arbitrum")]
        arbos::settle(
            &mut vm.ctx.journaled_state.database,
            poster_gas,
            res.tx_gas_used(),
        );
        let elapsed = start.elapsed().as_nanos();
        (
            digest(fixture, &vm.ctx.journaled_state.database, &res, poster_gas),
            elapsed,
        )
    })
}
