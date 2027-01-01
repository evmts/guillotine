use super::*;

const STOP: &[u8] = &[0x00];
/// PUSH1 0, PUSH1 0, REVERT.
const REVERT: &[u8] = &[0x60, 0x00, 0x60, 0x00, 0xfd];

/// Deposit calling `code`, so no fee fields or envelope are needed.
fn workload(code: &[u8]) -> Workload {
    let mut l1_block = [0u8; 20];
    l1_block[0] = 0x42;
    l1_block[19] = 0x15;
    Workload {
        name: "test".to_string(),
        chain_id: 480,
        block_number: 1,
        timestamp: 1,
        block_gas_limit: 30_000_000,
        base_fee: 0,
        max_fee: 0,
        max_priority_fee: 0,
        gas_limit: 100_000,
        warmup: 0,
        iters: 1,
        is_deposit: true,
        sender: Address::from([0x11u8; 20]),
        to: Address::from([0x22u8; 20]),
        coinbase: Address::from([0x33u8; 20]),
        l1_block: Address::from(l1_block),
        start_balance: U256::from(1_000_000u64),
        value: U256::ZERO,
        mint: 0,
        probe_slot: U256::from(1u64),
        code: code.to_vec(),
        input: Vec::new(),
        envelope: Vec::new(),
        seeds: Vec::new(),
        l1_slots: Vec::new(),
    }
}

fn verified(wl: &Workload) -> Digest {
    execute(wl, build_db(wl), L1BlockInfo::default(), op_tx(wl))
}

fn timed(wl: &Workload, expected: &Digest) -> u64 {
    timed_run(wl, build_db(wl), cfg_env(wl), block_env(wl), L1BlockInfo::default(), op_tx(wl), expected)
}

#[test]
fn timed_run_accepts_matching_execution() {
    let wl = workload(STOP);
    let expected = verified(&wl);
    assert!(expected.success);
    timed(&wl, &expected);
}

#[test]
#[should_panic(expected = "timed run diverged")]
fn timed_run_rejects_revert() {
    let expected = verified(&workload(STOP));
    timed(&workload(REVERT), &expected);
}

#[test]
#[should_panic(expected = "timed run diverged")]
fn timed_run_rejects_gas_mismatch() {
    let wl = workload(STOP);
    let mut expected = verified(&wl);
    expected.gas_used += 1;
    timed(&wl, &expected);
}

#[test]
fn check_counts_requires_workloads_and_every_profile() {
    assert!(check_counts(0, 7).is_err());
    assert!(check_counts(1, 0).is_err());
    assert!(check_counts(1, 6).is_err());
    assert!(check_counts(1, 7).is_ok());
}

/// `cargo test` runs in the package root, where `Cargo.toml` exists but is not a library.
#[test]
fn open_library_resolves_bare_name_and_reports_loader_detail() {
    let path = env::current_dir().expect("current directory").join("Cargo.toml");
    let err = open_library("Cargo.toml").expect_err("Cargo.toml is not a library");
    assert!(err.contains(path.to_str().expect("UTF-8 path")), "{err}");
}
