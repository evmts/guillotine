//! Exercise the adapter's receipt contract independently of the Zig comparison.
use gpu_evm_revm::executor::{status, Account, BlockInput, Executor, Tx};
use revm::primitives::{Address, U256};

const FROM: Address = Address::repeat_byte(0x11);
const TO: Address = Address::repeat_byte(0x22);

fn block() -> BlockInput {
    BlockInput { gas_limit: 30_000_000, chain_id: 1, ..Default::default() }
}

fn call(nonce: u64) -> Tx {
    Tx { from: FROM, to: Some(TO), nonce, gas_limit: 100_000, ..Default::default() }
}

#[test]
fn last_nonce_succeeds_once_then_rejects_without_charging() {
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        evm.load(vec![Account { address: FROM, nonce: u64::MAX - 1, ..Default::default() }]).unwrap();
        let r = evm.execute(vec![call(u64::MAX - 1), call(u64::MAX)], &block()).unwrap();
        assert_eq!(r[0].status, status::SUCCESS);
        assert_eq!((r[1].status, r[1].gas_used), (status::BAD_NONCE_MAX, 0));
        assert_eq!(evm.dump().unwrap()[0].nonce, u64::MAX);
    }
}

#[test]
fn only_exact_designators_delegate_from_prague() {
    let mut marker = vec![0xef, 1, 0];
    marker.extend_from_slice(FROM.as_slice());
    for fork in 0..=2 {
        for len in [2, 3, 22, 23, 24] {
            let mut code = marker.clone();
            code.resize(len, 0);
            let mut evm = Executor::new(fork).unwrap();
            evm.load(vec![Account { address: TO, code: code.clone(), ..Default::default() }]).unwrap();
            let r = evm.execute(vec![call(0)], &block()).unwrap();
            let ok = fork >= 1 && len == 23;
            assert_eq!(
                r[0].status,
                if ok { status::SUCCESS } else { status::INVALID_OPCODE },
                "fork={fork}, len={len}"
            );
            assert_eq!(evm.dump().unwrap().iter().find(|a| a.address == TO).unwrap().code, code);
        }
    }
}

#[test]
fn reports_capped_refund_even_when_the_floor_controls_the_bill() {
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        evm.load(vec![Account {
            address: TO,
            code: vec![0x5f, 0x60, 1, 0x55],
            storage: vec![(U256::from(1), U256::from(9))],
            ..Default::default()
        }])
        .unwrap();
        let tx = Tx { data: vec![1; 512], ..call(0) };
        let r = evm.execute(vec![tx, call(1)], &block()).unwrap();
        assert_eq!(r[0].status, status::SUCCESS);
        assert_eq!(r[0].gas_used, if fork == 0 { 21000 + 512 * 16 + 5005 - 4800 } else { 21000 + 512 * 40 });
        assert_eq!(r[0].gas_refund, 4800);
        assert_eq!(r[1].gas_refund, 0);
    }
}

#[test]
fn storage_collision_comes_after_validation_and_consumes_one_nonce() {
    let target = FROM.create(0);
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        let slots = vec![(U256::ZERO, U256::from(1))];
        evm.load(vec![Account { address: target, storage: slots.clone(), ..Default::default() }]).unwrap();
        let tx = Tx { to: None, ..call(0) };
        let bad = Tx { nonce: 1, ..tx.clone() };
        let r = evm.execute(vec![bad, tx, call(1)], &block()).unwrap();
        assert_eq!((r[0].status, r[0].gas_used), (status::BAD_NONCE, 0));
        assert_eq!((r[1].status, r[1].gas_used, r[1].created), (status::CREATE_COLLISION, 100000, None));
        assert_eq!(r[2].status, status::SUCCESS);
        let state = evm.dump().unwrap();
        assert_eq!(state.iter().find(|a| a.address == target).unwrap().storage, slots);
        assert_eq!(state.iter().find(|a| a.address == FROM).unwrap().nonce, 2);
    }
}

#[test]
fn overflowing_recipient_never_burns_value() {
    // Differential seed 141. Exercise the exact boundary and a second tx to
    // distinguish an exceptional halt from rejection or a reverted nonce.
    for fork in 0..=2 {
        for (space, value) in [(0u64, 0u64), (0, 1), (3, 3), (3, 4), (7, 1 << 50)] {
            let mut evm = Executor::new(fork).unwrap();
            let start = U256::from(1u64 << 55);
            let dest = U256::MAX - U256::from(space);
            evm.load(vec![
                Account { address: FROM, balance: start, ..Default::default() },
                Account { address: TO, balance: dest, ..Default::default() },
            ])
            .unwrap();
            let tx = Tx { max_fee: U256::from(2), value: U256::from(value), ..call(0) };
            let r = evm.execute(vec![tx, call(1)], &block()).unwrap();
            let ok = value <= space;
            let gas = if ok { 21000 } else { 100000 };
            let sent = U256::from(if ok { value } else { 0 });
            assert_eq!(r[0].status, if ok { status::SUCCESS } else { status::HALT });
            assert_eq!(r[0].gas_used, gas);
            assert_eq!(r[1].status, status::SUCCESS);
            let state = evm.dump().unwrap();
            let sender = state.iter().find(|a| a.address == FROM).unwrap();
            assert_eq!(sender.nonce, 2);
            assert_eq!(sender.balance, start - sent - U256::from(2 * gas));
            assert_eq!(state.iter().find(|a| a.address == TO).unwrap().balance, dest + sent);
        }
    }
}

#[test]
fn selfdestruct_checks_live_balance_before_credit() {
    // Seed 509 reduced to a contract transferring its existing balance.
    let to = Address::repeat_byte(0x33);
    let mut code = vec![0x73];
    code.extend_from_slice(to.as_slice());
    code.push(0xff);
    for fork in 0..=2 {
        for space in [0u64, 4, 5, 6] {
            let mut evm = Executor::new(fork).unwrap();
            let start = U256::MAX - U256::from(space);
            evm.load(vec![
                Account { address: TO, code: code.clone(), balance: U256::from(5), ..Default::default() },
                Account { address: to, balance: start, ..Default::default() },
            ])
            .unwrap();
            let result = evm.execute(vec![call(0)], &block()).unwrap();
            let ok = space >= 5;
            assert_eq!(result[0].status, if ok { status::SUCCESS } else { status::HALT });
            assert_eq!(result[0].gas_used, if ok { 28603 } else { 100000 });
            let state = evm.dump().unwrap();
            assert_eq!(
                state.iter().find(|a| a.address == to).unwrap().balance,
                if ok { start + U256::from(5) } else { start }
            );
            let source = state.iter().find(|a| a.address == TO).unwrap();
            assert_eq!(source.code, code);
            assert_eq!(source.balance, if ok { U256::ZERO } else { U256::from(5) });
        }
    }
}

#[test]
fn a_failed_inner_call_does_not_debit_the_parent() {
    // Seed 320007622 reduced to CALL(value=54), followed by SELFBALANCE.
    let recipient = Address::repeat_byte(0x33);
    let mut code = vec![0x5f, 0x5f, 0x5f, 0x5f, 0x60, 54, 0x73];
    code.extend_from_slice(recipient.as_slice());
    code.extend([0x61, 0x27, 0x10, 0xf1, 0x5f, 0x52, 0x47, 0x60, 32, 0x52, 0x60, 64, 0x5f, 0xf3]);
    for fork in 0..=2 {
        for (funds, space) in [(54u64, 53u64), (54, 54), (55, 55), (53, 0)] {
            let mut evm = Executor::new(fork).unwrap();
            let start = U256::MAX - U256::from(space);
            evm.load(vec![
                Account { address: TO, code: code.clone(), balance: U256::from(funds), ..Default::default() },
                Account { address: recipient, balance: start, ..Default::default() },
            ])
            .unwrap();
            let result = evm.execute(vec![call(0)], &block()).unwrap();
            let sent = if funds >= 54 && space >= 54 { 54 } else { 0 };
            assert_eq!(result[0].status, status::SUCCESS);
            // Intrinsic 21,000 + pushes, memory and SELFBALANCE 44 + cold
            // value CALL 11,600. Overflow burns the gas sent to the child.
            // A successful empty call or insufficient funds returns the stipend.
            let overflow = funds >= 54 && space < 54;
            assert_eq!(result[0].gas_used, if overflow { 42644 } else { 30344 });
            let output = &result[0].output;
            assert_eq!(output.len(), 64);
            assert_eq!(U256::from_be_slice(&output[..32]), U256::from((sent > 0) as u8));
            assert_eq!(U256::from_be_slice(&output[32..]), U256::from(funds - sent));
            let state = evm.dump().unwrap();
            assert_eq!(state.iter().find(|a| a.address == TO).unwrap().balance, U256::from(funds - sent));
            assert_eq!(state.iter().find(|a| a.address == recipient).unwrap().balance, start + U256::from(sent));
        }
    }
}

#[test]
fn refuses_only_overflowing_beneficiary_fees_and_preserves_prestate() {
    let cb = Address::repeat_byte(0x55);
    for fork in 0..=2 {
        for space in [20999u64, 21000, 21001] {
            let mut evm = Executor::new(fork).unwrap();
            let start = U256::MAX - U256::from(space);
            evm.load(vec![
                Account { address: FROM, balance: U256::from(500000), ..Default::default() },
                Account { address: cb, balance: start, ..Default::default() },
            ])
            .unwrap();
            let env = BlockInput { coinbase: cb, base_fee: U256::from(2), ..block() };
            let tx = Tx { max_fee: U256::from(3), ..call(0) };
            let result = evm.execute(vec![tx], &env);
            let accepted = space >= 21000;
            if accepted {
                assert_eq!(result.unwrap()[0].gas_used, 21000);
            } else {
                assert_eq!(result.err().as_deref(), Some("BeneficiaryOverflow"));
            }
            let state = evm.dump().unwrap();
            let payer = state.iter().find(|a| a.address == FROM).unwrap();
            assert_eq!(payer.nonce, u64::from(accepted));
            assert_eq!(payer.balance, U256::from(if accepted { 437000u64 } else { 500000 }));
            let reward = if accepted { 21000u64 } else { 0 };
            assert_eq!(state.iter().find(|a| a.address == cb).unwrap().balance, start + U256::from(reward));
        }
    }
}

#[test]
fn inactive_clz_is_invalid_even_below_its_later_gas_cost() {
    for fork in 0..=2 {
        for left in 0..=6 {
            let mut evm = Executor::new(fork).unwrap();
            evm.load(vec![Account { address: TO, code: vec![0x60, 2, 0x1e, 0], ..Default::default() }]).unwrap();
            let result = evm.execute(vec![Tx { gas_limit: 21003 + left, ..call(0) }], &block()).unwrap();
            let expected = match (fork, left) {
                (0 | 1, _) => status::INVALID_OPCODE,
                (_, 0..=4) => status::OUT_OF_GAS,
                _ => status::SUCCESS,
            };
            assert_eq!(result[0].status, expected, "fork={fork}, left={left}");
        }
    }
}

#[test]
fn beneficiary_receives_the_effective_tip_after_reimbursement() {
    for fork in 0..=2 {
        for (cap, priority, tip) in [(10, 2, 2), (9, 5, 2), (7, 0, 0)] {
            for miner in [FROM, TO] {
                let mut evm = Executor::new(fork).unwrap();
                let payer = if miner == FROM { U256::MAX } else { U256::from(1_000_000) };
                let reward = U256::from(21_000 * tip);
                let start = U256::MAX - reward;
                evm.load(vec![
                    Account { address: FROM, balance: payer, ..Default::default() },
                    Account { address: TO, balance: start, ..Default::default() },
                ])
                .unwrap();
                let env = BlockInput { coinbase: miner, base_fee: U256::from(7), ..block() };
                let tx = Tx { kind: 2, max_fee: U256::from(cap), priority_fee: U256::from(priority), ..call(0) };
                let result = evm.execute(vec![tx], &env).unwrap();
                assert_eq!((result[0].status, result[0].gas_used), (status::SUCCESS, 21_000));
                let state = evm.dump().unwrap();
                let paid = U256::from(147_000) + if miner == FROM { U256::ZERO } else { reward };
                assert_eq!(state.iter().find(|a| a.address == FROM).unwrap().balance, payer - paid);
                let received = if miner == FROM { start } else { U256::MAX };
                assert_eq!(state.iter().find(|a| a.address == TO).unwrap().balance, received);
            }
        }
    }
}

#[test]
fn fee_product_is_not_truncated_at_128_bits() {
    let price = U256::from(1) << 120;
    let bill = price * U256::from(21_000);
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        evm.load(vec![Account { address: FROM, balance: U256::MAX, ..Default::default() }]).unwrap();
        let env = BlockInput { coinbase: TO, ..block() };
        let tx = Tx { gas_limit: 21_000, max_fee: price, ..call(0) };
        let result = evm.execute(vec![tx], &env).unwrap();
        assert_eq!(result[0].status, status::SUCCESS);
        let state = evm.dump().unwrap();
        assert_eq!(state.iter().find(|a| a.address == FROM).unwrap().balance, U256::MAX - bill);
        assert_eq!(state.iter().find(|a| a.address == TO).unwrap().balance, bill);
    }
}

#[test]
fn wide_fee_checks_value_and_cap_before_charging_effective_price() {
    let cap = U256::from(u128::MAX);
    let funds = cap * U256::from(100_000);
    let env = BlockInput { base_fee: U256::from(7), coinbase: TO, ..block() };
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        evm.load(vec![Account { address: FROM, balance: funds, ..Default::default() }]).unwrap();
        let tx = Tx { kind: 2, max_fee: cap, priority_fee: U256::from(2), ..call(0) };
        let short = Tx { value: U256::from(1), ..tx.clone() };
        let overflow = Tx { value: U256::MAX, ..tx.clone() };
        let results = evm.execute(vec![short, overflow, tx], &env).unwrap();
        assert_eq!(results[0].status, status::BAD_BALANCE);
        assert_eq!(results[1].status, status::BAD_BALANCE);
        assert_eq!(results[2].status, status::SUCCESS);
        let state = evm.dump().unwrap();
        let payer = state.iter().find(|a| a.address == FROM).unwrap();
        assert_eq!((payer.nonce, payer.balance), (1, funds - U256::from(189_000)));
        assert_eq!(state.iter().find(|a| a.address == TO).unwrap().balance, U256::from(42_000));
    }
}

#[test]
fn sender_refund_cannot_wrap_after_a_payment_during_execution() {
    for fork in 0..=2 {
        let mut evm = Executor::new(fork).unwrap();
        // The sender buys 100,000 gas, then receives 50,000 through
        // SELFDESTRUCT. It cannot also receive the entire unused gas refund.
        evm.load(vec![
            Account { address: FROM, balance: U256::MAX, ..Default::default() },
            Account { address: TO, code: vec![0x33, 0xff], balance: U256::from(50_000), ..Default::default() },
        ])
        .unwrap();
        let tx = Tx { max_fee: U256::from(1), ..call(0) };
        assert_eq!(evm.execute(vec![tx], &block()).err().as_deref(), Some("SenderOverflow"));
        let state = evm.dump().unwrap();
        assert_eq!(state[0].balance, U256::MAX);
        assert_eq!(state[0].nonce, 0);
        assert_eq!(state[1].balance, U256::from(50_000));
    }
}
