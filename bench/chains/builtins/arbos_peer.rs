//! Independent revm implementation of the ArbOS behavior exercised by the suite.
//! Poster units use Guillotine's bounded LZ77 model, so the comparison is exact
//! for this model. Nitro uses Brotli for actual batch poster pricing.
use super::*;
use revm::{
    handler::{
        EthPrecompiles, MainnetContext, PrecompileProvider, precompile_output_to_interpreter_result,
    },
    interpreter::{CallInputs, InterpreterResult},
    precompile::{PrecompileHalt, PrecompileOutput},
    primitives::AddressSet,
};

pub const SLUG: &str = "arbitrum";
pub const TITLE: &str = "Arbitrum One (`42161`, ArbOS 40/Prague)";
pub const CHAIN_ID: u64 = 42_161;
pub const BASE_FEE: u64 = 100_000_000;
pub const TIP: u64 = 0;
pub const TUNED: &str = "revm Arbitrum-tuned";
pub const BASE_VAULT: Address = BENEFICIARY;
pub const L1_VAULT: Address = address!("a4b00000000000000000000000000000000000f6");
pub const BATCH_POSTER: Address = address!("a4b000000000000000000073657175656e636572");
const ARBSYS: Address = address!("0000000000000000000000000000000000000064");
const ARBGASINFO: Address = address!("000000000000000000000000000000000000006c");
const L1_BASE_FEE: u64 = 1_000_000_000;

pub fn poster_gas(envelope: &[u8]) -> u64 {
    let mut bytes = 2;
    let mut offset: usize = 0;
    while offset < envelope.len() {
        let mut longest = 0;
        let max = (envelope.len() - offset).min(258);
        if max >= 4 {
            let start = offset.saturating_sub(4096).max(offset.saturating_sub(256));
            for previous in (start..offset).rev() {
                let matched = envelope[offset..offset + max]
                    .iter()
                    .zip(&envelope[previous..])
                    .take_while(|(a, b)| a == b)
                    .count();
                if matched >= 4 {
                    longest = longest.max(matched);
                    if longest >= 64 {
                        break;
                    }
                }
            }
        }
        if longest >= 4 {
            bytes += 3;
            offset += longest;
        } else {
            bytes += 1;
            offset += 1;
        }
    }
    u64::try_from(bytes.min(envelope.len() + 16)).unwrap() * 16 * L1_BASE_FEE / BASE_FEE
}

pub fn prepay(db: &mut Db, poster: u64) {
    db.cache.accounts.get_mut(&SENDER).unwrap().info.balance -= U256::from(poster * BASE_FEE);
}

pub fn settle(db: &mut Db, poster: u64, execution_gas: u64) {
    db.cache.accounts.entry(L1_VAULT).or_default().info.balance += U256::from(poster * BASE_FEE);
    db.cache
        .accounts
        .entry(BENEFICIARY)
        .or_default()
        .info
        .balance += U256::from(execution_gas * BASE_FEE);
}

pub struct Provider {
    eth: EthPrecompiles,
    warm: AddressSet,
    poster_fee: u64,
    block_selector: [u8; 4],
    fee_selector: [u8; 4],
}

impl Provider {
    pub fn new(poster_gas: u64) -> Self {
        let eth = EthPrecompiles::new(SpecId::PRAGUE);
        let mut warm =
            <EthPrecompiles as PrecompileProvider<MainnetContext<Db>>>::warm_addresses(&eth)
                .clone();
        warm.extend([ARBSYS, ARBGASINFO]);
        Self {
            eth,
            warm,
            poster_fee: poster_gas * BASE_FEE,
            block_selector: keccak256("arbBlockNumber()")[..4].try_into().unwrap(),
            fee_selector: keccak256("getCurrentTxL1GasFees()")[..4]
                .try_into()
                .unwrap(),
        }
    }
}

impl PrecompileProvider<MainnetContext<Db>> for Provider {
    type Output = InterpreterResult;

    fn set_spec(&mut self, spec: SpecId) -> bool {
        assert_eq!(spec, SpecId::PRAGUE);
        false
    }

    fn run(
        &mut self,
        ctx: &mut MainnetContext<Db>,
        inputs: &CallInputs,
    ) -> Result<Option<Self::Output>, String> {
        let (selector, word, cost) = match inputs.bytecode_address {
            ARBSYS => (self.block_selector, 320_000_000, 803),
            ARBGASINFO => (self.fee_selector, self.poster_fee, 100),
            _ => return self.eth.run(ctx, inputs),
        };
        if inputs.input.bytes(ctx).as_ref() != selector {
            return Err("unexpected ArbOS benchmark selector".to_owned());
        }
        let output = if inputs.gas_limit < cost {
            PrecompileOutput::halt(PrecompileHalt::OutOfGas, inputs.reservoir)
        } else {
            PrecompileOutput::new(
                cost,
                Bytes::copy_from_slice(&U256::from(word).to_be_bytes::<32>()),
                inputs.reservoir,
            )
        };
        Ok(Some(precompile_output_to_interpreter_result(
            output,
            inputs.gas_limit,
        )))
    }

    fn warm_addresses(&self) -> &AddressSet {
        &self.warm
    }

    fn contains(&self, address: &Address) -> bool {
        self.warm.contains(address)
    }
}
