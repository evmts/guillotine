use super::*;

const ALICE: Address = Address::repeat_byte(0xaa);
const BOB: Address = Address::repeat_byte(0xbb);

fn withdrawal(address: Address, amount_wei: u64) -> ParsedWithdrawal {
    ParsedWithdrawal { address, amount_wei: U256::from(amount_wei) }
}

fn block(number: u64, withdrawals: Vec<ParsedWithdrawal>, txs: Vec<ParsedTx>) -> ParsedBlock {
    ParsedBlock {
        number,
        hash: B256::repeat_byte(number as u8),
        parent_hash: B256::repeat_byte(number as u8 - 1),
        block_env: BlockEnv {
            number: U256::from(number),
            timestamp: U256::from(number),
            ..BlockEnv::default()
        },
        beacon_root: None,
        withdrawals,
        txs,
    }
}

#[test]
fn withdrawal_to_absent_account_is_spendable_in_next_block() {
    let spend = ParsedTx {
        tx_type: 0,
        tx_env: TxEnv {
            caller: ALICE,
            gas_limit: 21_000,
            kind: TxKind::Call(BOB),
            value: U256::from(1),
            ..TxEnv::default()
        },
        expected_gas_used: 21_000,
        expected_status: true,
    };
    let bundle = Bundle {
        chain_id: 1,
        start_block: 1,
        end_block: 2,
        total_transactions: Some(1),
        total_gas_used: Some(21_000),
        ancestor_hashes: Vec::new(),
        raw_codes: vec![Bytes::new()],
        accounts: Vec::new(),
        slots: Vec::new(),
        blocks: vec![
            block(1, vec![withdrawal(ALICE, 1_000_000_000)], Vec::new()),
            block(2, Vec::new(), vec![spend]),
        ],
    };
    let pre = discover_true_prestate(&bundle);
    let codes = make_bytecodes(&bundle.raw_codes);
    let stats = replay_all_blocks(&bundle, populate_db(&bundle, &pre, &codes), 0);
    assert_eq!(stats.exact_matches, 1);
}

#[test]
fn withdrawals_credit_absent_and_existing_accounts() {
    let mut db = StateClearDb::default();
    db.insert_account_info(BOB, AccountInfo { balance: U256::from(5), ..AccountInfo::default() });
    apply_withdrawals(&mut db, &[withdrawal(ALICE, 7), withdrawal(BOB, 7)]);
    assert_eq!(db.basic(ALICE).unwrap().unwrap().balance, U256::from(7));
    assert_eq!(db.basic(BOB).unwrap().unwrap().balance, U256::from(12));
}

#[test]
fn zero_withdrawal_leaves_absent_account_absent() {
    let mut db = StateClearDb::default();
    apply_withdrawals(&mut db, &[withdrawal(ALICE, 0)]);
    assert!(db.basic(ALICE).unwrap().is_none());
}

#[test]
fn cold_time_is_the_first_replay() {
    assert_eq!(cold_elapsed_ns(None, &[100, 50, 51]), 100);
    assert_eq!(cold_elapsed_ns(Some(120), &[100, 50, 51]), 120);
}
