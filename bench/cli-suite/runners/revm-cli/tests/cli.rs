use serde_json::{Value, json};
use std::{
    fs,
    path::Path,
    process::{Command, Output},
};

fn write_workload(file: &str, name: &str, hardfork: &str) -> String {
    // PUSH1 1, CLZ, STOP: CLZ exists in Osaka but halts as an invalid opcode in Cancun.
    let workload = json!({
        "name": name,
        "hardfork": hardfork,
        "block": {
            "number": "0x1",
            "timestamp": "0x1",
            "coinbase": "0x0000000000000000000000000000000000000000",
            "basefee": "0x0",
            "prevrandao": format!("0x{}", "00".repeat(32)),
            "gas_limit": "0x1c9c380",
            "chain_id": "0x1"
        },
        "accounts": [{
            "address": "0x1000000000000000000000000000000000000001",
            "balance": "0x0",
            "nonce": 0,
            "code": "0x60011e00",
            "storage": []
        }],
        "tx": {
            "caller": "0x2000000000000000000000000000000000000002",
            "to": "0x1000000000000000000000000000000000000001",
            "value": "0x0",
            "input": "0x",
            "gas_limit": "0x186a0",
            "gas_price": "0x0",
            "nonce": 0
        }
    });
    let path = Path::new(env!("CARGO_TARGET_TMPDIR")).join(file);
    fs::write(&path, workload.to_string()).unwrap();
    path.to_str().unwrap().to_owned()
}

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_revm-cli-bench")).args(args).output().unwrap()
}

fn run_ok(args: &[&str]) -> Value {
    let output = run(args);
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    serde_json::from_slice(&output.stdout).unwrap()
}

fn assert_rejected(args: &[&str], message: &str) {
    let output = run(args);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "{args:?} unexpectedly succeeded");
    assert!(output.stdout.is_empty(), "{args:?} wrote a result to stdout");
    assert!(stderr.contains(message), "{args:?} stderr: {stderr}");
}

#[test]
fn supported_hardforks_select_their_own_rules() {
    for (hardfork, clz_available) in [("CANCUN", false), ("OSAKA", true)] {
        let path = write_workload(&format!("supported-{hardfork}.json"), "clz", hardfork);
        assert_eq!(run_ok(&["--workload", &path])["success"], clz_available);
    }
}

#[test]
fn unsupported_hardforks_are_rejected() {
    for hardfork in ["PRAGUE", "cancun", "not-a-fork"] {
        let path = write_workload(&format!("unsupported-{hardfork}.json"), "clz", hardfork);
        assert_rejected(&["--workload", &path], "unsupported hardfork");
    }
}

#[test]
fn unknown_arguments_are_rejected() {
    let path = write_workload("unknown-arguments.json", "clz", "OSAKA");
    assert_rejected(&["--workload", &path, "--internal-runs=100"], "unknown argument");
    assert_rejected(&["--workload", &path, "--internal-run", "100"], "unknown argument");
}

#[test]
fn internal_runs_must_be_positive() {
    let path = write_workload("internal-runs.json", "clz", "OSAKA");
    assert_rejected(&["--workload", &path, "--internal-runs", "0"], "must be a positive integer");
    for runs in [1, 2] {
        let result = run_ok(&["--workload", &path, "--internal-runs", &runs.to_string()]);
        assert_eq!(result["internal_runs"], runs);
    }
}

#[test]
fn workload_names_round_trip_as_json() {
    let name = "call \"hot\" \\ path\nline two";
    let path = write_workload("escaped-name.json", name, "OSAKA");
    assert_eq!(run_ok(&["--workload", &path])["workload"], name);
}

#[test]
fn missing_option_values_are_reported() {
    assert_rejected(&["--workload"], "missing value for --workload");
    assert_rejected(&["--internal-runs"], "missing value for --internal-runs");
}
