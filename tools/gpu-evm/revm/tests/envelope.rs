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
