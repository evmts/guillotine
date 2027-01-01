use super::*;

#[derive(Default)]
struct StubHandle {
    resets: u32,
    execs: u32,
}

unsafe extern "C" fn flz_zero(_: *const u8, _: usize) -> u32 {
    0
}

unsafe extern "C" fn fees_zero(
    _: u8, _: u64, _: u64, _: u64, _: u64, _: u64, _: u64, _: *const u8, _: usize, _: u64,
    _: *mut [u8; 32], _: *mut [u8; 32],
) -> i32 {
    0
}

unsafe extern "C" fn fees_fail(
    _: u8, _: u64, _: u64, _: u64, _: u64, _: u64, _: u64, _: *const u8, _: usize, _: u64,
    _: *mut [u8; 32], _: *mut [u8; 32],
) -> i32 {
    1
}

unsafe extern "C" fn prepare(_: *const L2OpBlock, _: *const L2Account, _: usize, _: *const L2OpTx) -> *mut c_void {
    Box::into_raw(Box::new(StubHandle::default())).cast()
}

unsafe extern "C" fn reset_ok(_: *mut c_void) -> i32 {
    0
}

unsafe extern "C" fn reset_fails_second(h: *mut c_void) -> i32 {
    let h = unsafe { &mut *h.cast::<StubHandle>() };
    h.resets += 1;
    (h.resets > 1) as i32
}

fn outcome(success: u8, gas_used: u64) -> L2OpOutcome {
    L2OpOutcome {
        success,
        gas_used,
        caller_balance_after: U256::from(100_000_000_000_000_000_000u128).to_be_bytes(),
        ..Default::default()
    }
}

unsafe extern "C" fn exec_stop(_: *mut c_void, out: *mut L2OpOutcome) -> i32 {
    unsafe { *out = outcome(1, 21_000) };
    0
}

unsafe extern "C" fn exec_revert(_: *mut c_void, out: *mut L2OpOutcome) -> i32 {
    unsafe { *out = outcome(0, 21_006) };
    0
}

unsafe extern "C" fn exec_drifts(h: *mut c_void, out: *mut L2OpOutcome) -> i32 {
    let h = unsafe { &mut *h.cast::<StubHandle>() };
    h.execs += 1;
    unsafe { *out = outcome(1, if h.execs == 1 { 21_000 } else { 21_001 }) };
    0
}

unsafe extern "C" fn destroy(h: *mut c_void) {
    drop(unsafe { Box::from_raw(h.cast::<StubHandle>()) });
}

fn stub(calc_fees: CalcFeesFn, reset: ResetFn, exec: ExecFn) -> GuillotineL2 {
    GuillotineL2 { _dl: std::ptr::null_mut(), flz: flz_zero, calc_fees, prepare, reset, exec, destroy }
}

fn deposit(code: &[u8]) -> OpScenario {
    OpScenario {
        name: "stub_deposit".into(),
        category: "test".into(),
        spec: OpSpecId::ISTHMUS,
        spec_id: 3,
        tx_type_label: "0x7E_deposit".into(),
        is_deposit: true,
        is_system_tx: false,
        mint: None,
        gas_limit: 100_000,
        max_fee: 0,
        max_prio: 0,
        value: U256::ZERO,
        to: address!("0x4000000000000000000000000000000000000004"),
        code: code.to_vec(),
        init_storage: Vec::new(),
        input: Vec::new(),
        envelope: vec![0x7E],
    }
}

#[test]
#[should_panic(expected = "gl2_calc_fees failed")]
fn fee_check_rejects_error_code() {
    check_fee_parity(&stub(fees_fail, reset_ok, exec_stop), "1kb", &make_payload(1024), 300_000);
}

#[test]
#[should_panic(expected = "L1 fee mismatch")]
fn fee_check_rejects_wrong_fees() {
    check_fee_parity(&stub(fees_zero, reset_ok, exec_stop), "1kb", &make_payload(1024), 300_000);
}

#[test]
#[should_panic(expected = "FastLZ length mismatch")]
fn flz_check_rejects_wrong_length_below_estimate_floor() {
    check_flz_parity(&stub(fees_zero, reset_ok, exec_stop), "fastlz_128b", &make_payload(128));
}

#[test]
fn flz_reference_matches_op_revm_above_floor() {
    for len in [1024, 4096, 32768] {
        let data = make_payload(len);
        let estimate = estimate_tx_compressed_size(&data);
        assert!(estimate > 100_000_000);
        assert_eq!(u64::from(flz::reference_len(&data)) * 836_500 - 42_585_600, estimate);
    }
}

#[test]
fn estimate_is_reported_in_bytes() {
    assert_eq!(estimated_compressed_bytes(&make_payload(128)).to_string(), "100");
}

#[test]
fn reported_op_revm_version_is_pinned() {
    let pin = format!("op-revm = \"={OP_REVM_VERSION}\"");
    assert!(include_str!("../Cargo.toml").lines().any(|line| line == pin));
}

#[test]
fn successful_scenario_is_reported() {
    let row = run_op_scenario(&stub(fees_zero, reset_ok, exec_stop), &deposit(&[0x00]));
    assert!(row.parity_ok);
    assert_eq!(row.gas_used, 21_000);
}

#[test]
#[should_panic(expected = "reverted in both engines")]
fn matching_revert_is_rejected() {
    run_op_scenario(&stub(fees_zero, reset_ok, exec_revert), &deposit(&[0x60, 0x00, 0x60, 0x00, 0xfd]));
}

#[test]
#[should_panic(expected = "gl2_reset_op failed")]
fn reset_failure_after_preflight_is_rejected() {
    run_op_scenario(&stub(fees_zero, reset_fails_second, exec_stop), &deposit(&[0x00]));
}

#[test]
#[should_panic(expected = "drifted from preflight")]
fn sampled_outcome_drift_is_rejected() {
    run_op_scenario(&stub(fees_zero, reset_ok, exec_drifts), &deposit(&[0x00]));
}
