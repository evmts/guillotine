use super::*;

#[test]
fn keccak_workload_slot0_is_xor_of_distinct_digests() {
    let expected = (1..=64u64).fold(U256::ZERO, |acc, n| {
        let mut preimage = [0u8; 64];
        preimage[..32].copy_from_slice(&U256::from(n).to_be_bytes::<32>());
        preimage[63] = 2;
        acc ^ U256::from_be_bytes(keccak256(preimage).0)
    });
    assert_ne!(expected, U256::ZERO);

    let all = workloads();
    let wl = all.iter().find(|wl| wl.name == "keccak_mapping_slot_64").unwrap();
    let mut cfg = CfgEnv::new_with_spec(SpecId::PRAGUE);
    cfg.chain_id = CHAIN_ID;
    let mut evm = Context::mainnet().with_db(build_revm_db(wl, true)).with_cfg(cfg).build_mainnet();
    let tx = TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(wl.to))
        .gas_limit(wl.gas_limit)
        .chain_id(Some(CHAIN_ID))
        .build()
        .unwrap();

    let outcome = run_tx!(evm, wl, tx);
    assert_eq!(outcome.success, 1);
    assert_eq!(slot(&evm.ctx.journaled_state.database, CONTRACT, U256::ZERO), expected);
}

#[test]
fn unloadable_bridge_reports_path_and_loader_reason() {
    let path = env::temp_dir().join(format!("plasma-compare-not-a-library-{}", std::process::id()));
    std::fs::write(&path, "not a shared library").unwrap();
    let result = open_library(path.to_str().unwrap());
    std::fs::remove_file(&path).unwrap();

    let message = result.unwrap_err();
    let prefix = format!("dlopen failed for {}: ", path.display());
    let reason = message.strip_prefix(prefix.as_str()).expect("message should name the library path");
    assert!(!reason.is_empty() && reason != "unknown error", "missing loader reason: {message}");
}
