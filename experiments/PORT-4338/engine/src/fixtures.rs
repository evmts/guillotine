//! The best the current design can do: more hand-written single-transaction workloads.
//! These are the cases an engineer would list from the World Chain fee and receipt rules.

use crate::{
    generate::{BLOCK_GAS, ETHER, NUMBER, TIMESTAMP, contract, l1_account, sender},
    scenario::{Acct, Scenario, Stmt, Tx},
};
use op_revm::revm::primitives::U256;

fn base(code: &[u8]) -> Scenario {
    let acct = |addr, nonce, balance| Acct { addr, nonce, balance, code: vec![], slots: vec![] };
    let mut target = acct(contract(0), 1, U256::ZERO);
    if !code.is_empty() {
        target.code = vec![Stmt::Raw(code.to_vec())];
    }
    target.slots = vec![(U256::ZERO, U256::from(1)), (U256::from(1), U256::from(1)), (U256::from(2), U256::from(1))];
    Scenario {
        number: NUMBER,
        timestamp: TIMESTAMP,
        gas_limit: BLOCK_GAS,
        base_fee: 500_000,
        accts: vec![
            l1_account(0x09ea_7c16, 8_697, 0x88_ae63, 906_223, 2, 1_000),
            acct(sender(0), 5, U256::from(10_000 * ETHER)),
            target,
        ],
        txs: vec![Tx {
            kind: 2,
            from: sender(0),
            to: Some(contract(0)),
            gas: 200_000,
            nonce: 5,
            max_fee: 1_000_000,
            tip: 100_000,
            value: U256::ZERO,
            mint: 0,
            input: vec![],
            access: vec![],
            signed: None,
        }],
    }
}

const STORE: &[u8] = &[0x60, 7, 0x60, 9, 0x55];

pub fn all() -> Vec<(&'static str, Scenario)> {
    let with = |code: &[u8], f: &dyn Fn(&mut Scenario)| {
        let mut s = base(code);
        f(&mut s);
        s
    };
    let clear = [0x5f, 0x5f, 0x55, 0x5f, 0x60, 1, 0x55, 0x5f, 0x60, 2, 0x55];
    vec![
        ("revert_with_data", with(&[0x60, 9, 0x5f, 0x52, 0x60, 32, 0x5f, 0xfd], &|_| {})),
        ("return_data", with(&[0x60, 9, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3], &|_| {})),
        ("invalid_opcode_burns_gas", with(&[0xfe], &|_| {})),
        ("log_two_topics", with(&[0x60, 1, 0x60, 2, 0x60, 32, 0x5f, 0xa2], &|_| {})),
        ("clear_three_slots_refund", with(&clear, &|_| {})),
        ("clear_then_revert", with(&[&clear[..], &[0x5f, 0x5f, 0xfd]].concat(), &|_| {})),
        ("calldata_floor_4k", with(&[], &|s| (s.txs[0].input, s.txs[0].gas) = (vec![7; 4096], 1_000_000))),
        ("tip_capped_by_max_fee", with(&[], &|s| (s.txs[0].max_fee, s.txs[0].tip) = (550_000, 540_000))),
        ("zero_l1_scalars", with(&[], &|s| s.accts[0] = l1_account(1_000, 0, 1_000, 0, 0, 0))),
        ("access_list", with(&[0x5f, 0x54, 0x50], &|s| s.txs[0].access = vec![(contract(0), vec![U256::ZERO])])),
        ("create_contract", with(&[], &|s| (s.txs[0].to, s.txs[0].input) = (None, vec![0x60, 1, 0x5f, 0xf3]))),
        ("deposit_reverts", with(&[0x5f, 0x5f, 0xfd], &|s| (s.txs[0].kind, s.txs[0].mint) = (0x7E, 77))),
        ("deposit_fails", with(&[0xfe], &|s| (s.txs[0].kind, s.txs[0].mint) = (0x7E, 77))),
        ("nonce_too_low", with(STORE, &|s| s.txs[0].nonce = 4)),
        ("nonce_too_high", with(STORE, &|s| s.txs[0].nonce = 6)),
        ("insufficient_balance", with(STORE, &|s| s.accts[1].balance = U256::from(1_000_000))),
    ]
}
