use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

/// A one-block bundle holding a single plain transfer.
fn bundle(number: u64) -> Value {
    json!({
        "chain_id": 1,
        "start_block": number,
        "end_block": number,
        "total_transactions": 1,
        "total_gas_used": 21_000,
        "ancestor_hashes": {},
        "codes": [""],
        "accounts": [{
            "address": "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "balance": "0xde0b6b3a7640000",
            "nonce": 0,
            "exact_pre_start": true
        }],
        "blocks": [{
            "number": number,
            "hash": "0x02",
            "parent_hash": "0x01",
            "timestamp": 1,
            "coinbase": "0xcccccccccccccccccccccccccccccccccccccccc",
            "gas_limit": 30_000_000,
            "gas_used": 21_000,
            "base_fee": "0x0",
            "prev_randao": "0x0",
            "transactions": [{
                "from": "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "to": "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                "nonce": 0,
                "gas": 21_000,
                "value": "0x1",
                "expected_gas_used": 21_000,
                "expected_status": true
            }]
        }]
    })
}

fn temp_path(name: &str) -> PathBuf {
    Path::new(env!("CARGO_TARGET_TMPDIR")).join(name)
}

fn write_bundle(name: &str, value: &Value) -> String {
    let path = temp_path(name);
    fs::write(&path, value.to_string()).unwrap();
    path.to_str().unwrap().to_owned()
}

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_blocks-revm")).args(args).output().unwrap()
}

#[test]
fn single_bundle_exit_status_reflects_validation() {
    let good = write_bundle("single-good.json", &bundle(1));
    let out = run(&["--bundle", &good, "--iterations", "1"]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));

    let mut wrong_gas = bundle(1);
    wrong_gas["blocks"][0]["transactions"][0]["expected_gas_used"] = json!(21_001);
    let mut wrong_status = bundle(1);
    wrong_status["blocks"][0]["transactions"][0]["expected_status"] = json!(false);
    let mut wrong_total_gas = bundle(1);
    wrong_total_gas["total_gas_used"] = json!(21_001);
    let mut wrong_total_txs = bundle(1);
    wrong_total_txs["total_transactions"] = json!(2);
    for (name, value, message) in [
        ("wrong-gas", wrong_gas, "transactions differ"),
        ("wrong-status", wrong_status, "transactions differ"),
        ("wrong-total-gas", wrong_total_gas, "totals differ"),
        ("wrong-total-txs", wrong_total_txs, "totals differ"),
    ] {
        let path = write_bundle(&format!("{name}.json"), &value);
        let out = run(&["--bundle", &path, "--iterations", "1"]);
        assert!(!out.status.success(), "{name} exited successfully");
        assert!(String::from_utf8_lossy(&out.stderr).contains(message), "{name}");
    }
}

#[test]
fn invalid_options_are_named_before_loading() {
    for (args, message) in [
        (vec!["--bundle"], "--bundle requires a value"),
        (vec!["--iterations", "0"], "--iterations must be at least 1"),
        (vec!["--warmup", "many"], "--warmup: invalid number"),
    ] {
        let out = run(&args);
        assert!(!out.status.success());
        assert!(String::from_utf8_lossy(&out.stderr).contains(message), "{args:?}");
    }
}

#[test]
fn stream_metrics_are_null_only_where_unavailable() {
    let (first, second) = (write_bundle("stream-1.json", &bundle(1)), write_bundle("stream-2.json", &bundle(2)));
    let report = temp_path("stream-report.json");
    let out = run(&["--bundle", &first, "--bundle", &second, "--json", report.to_str().unwrap()]);
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let stats: Value = serde_json::from_slice(&fs::read(&report).unwrap()).unwrap();
    for value in [&stats["cold_cpu_ms"], &stats["chunks"][0]["cpu_ms"], &stats["peak_rss_mib"]] {
        assert_eq!(value.is_number(), cfg!(target_os = "linux"), "{value}");
    }
}
