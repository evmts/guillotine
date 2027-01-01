use serde_json::{Value, json};
use std::{
    fs,
    path::Path,
    process::{Command, Output},
};

const CALLER: &str = "0x1000000000000000000000000000000000000001";
const CONTRACT: &str = "0x2000000000000000000000000000000000000002";

fn run(test: &str, name: &str, hardfork: &str, args: &[&str]) -> Output {
    let workload = json!({
        "name": name,
        "hardfork": hardfork,
        "block": {
            "number": "0x1", "timestamp": "0x1", "coinbase": "0x3000000000000000000000000000000000000003",
            "basefee": "0x0", "prevrandao": "0x00", "gas_limit": "0x1c9c380", "chain_id": "0x1"
        },
        "accounts": [
            { "address": CALLER, "balance": "0xde0b6b3a7640000", "nonce": 0, "code": "0x", "storage": [] },
            { "address": CONTRACT, "balance": "0x0", "nonce": 1, "code": "0x00", "storage": [] }
        ],
        "tx": {
            "caller": CALLER, "to": CONTRACT, "value": "0x0", "input": "0x",
            "gas_limit": "0x186a0", "gas_price": "0x0", "nonce": 0
        }
    });
    let path = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("{test}.json"));
    fs::write(&path, workload.to_string()).unwrap();
    Command::new(env!("CARGO_BIN_EXE_compare-ethrex"))
        .arg("--workload")
        .arg(&path)
        .args(args)
        .output()
        .unwrap()
}

fn record(output: &Output) -> Value {
    assert!(output.status.success(), "{output:?}");
    serde_json::from_slice(&output.stdout).expect("one valid JSON record")
}

fn assert_rejected(output: &Output, flag: &str) {
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(output.stdout.is_empty(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stderr).contains(flag), "{output:?}");
}

#[test]
fn rejects_unknown_mode() {
    assert_rejected(&run("unknown_mode", "stop", "CANCUN", &["--mode", "clod", "--target-ms", "0"]), "--mode");
}

#[test]
fn rejects_zero_max_samples() {
    assert_rejected(&run("zero_max_samples", "stop", "CANCUN", &["--max-samples", "0"]), "--max-samples");
}

#[test]
fn max_samples_caps_default_min_samples() {
    let output = run("sample_cap", "stop", "CANCUN", &["--max-samples", "1"]);
    assert_eq!(record(&output)["sample_count"], 1);
}

#[test]
fn honors_small_warmup_requests() {
    for requested in ["0", "1"] {
        let args = ["--mode", "cold", "--warmup", requested, "--max-samples", "1"];
        let record = record(&run("small_warmup", "stop", "CANCUN", &args));
        assert_eq!(record["status"], "ok");
        assert_eq!(record["warmup_runs"].to_string(), requested);
    }
}

#[test]
fn escapes_names_in_success_and_unsupported_records() {
    let name = "quote \" backslash \\ newline \n";
    let success = record(&run("escaped_success", name, "CANCUN", &["--max-samples", "1"]));
    assert_eq!(success["status"], "ok");
    assert_eq!(success["workload"], name);

    let unsupported = record(&run("escaped_unsupported", name, "NO\"PE", &[]));
    assert_eq!(unsupported["status"], "unsupported_hardfork");
    assert_eq!(unsupported["workload"], name);
    assert_eq!(unsupported["hardfork"], "NO\"PE");
}
