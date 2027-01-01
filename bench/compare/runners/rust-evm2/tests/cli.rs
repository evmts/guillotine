//! CLI regression tests for the compare-evm2 benchmark runner.

use serde_json::{Value, json};
use std::{
    fs,
    path::Path,
    process::{Command, Output},
};

const TRICKY: &str = "call \"hot\" C:\\bench\nnext";

fn workload(name: &str, hardfork: &str, code: &str) -> Value {
    let caller = format!("0x{}", "11".repeat(20));
    let target = format!("0x{}", "22".repeat(20));
    json!({
        "name": name,
        "hardfork": hardfork,
        "block": {
            "number": "0x1",
            "timestamp": "0x1",
            "coinbase": format!("0x{}", "33".repeat(20)),
            "basefee": "0x0",
            "prevrandao": format!("0x{}", "00".repeat(32)),
            "gas_limit": "0x1c9c380",
            "chain_id": "0x1"
        },
        "accounts": [
            { "address": caller, "balance": "0xde0b6b3a7640000", "nonce": 0, "code": "0x", "storage": [] },
            { "address": target, "balance": "0x0", "nonce": 0, "code": code, "storage": [] }
        ],
        "tx": {
            "caller": caller,
            "to": target,
            "value": "0x0",
            "input": "0x",
            "gas_limit": "0x186a0",
            "gas_price": "0x0",
            "nonce": 0
        }
    })
}

fn run(id: &str, workload: &Value, args: &[&str]) -> Output {
    let path = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("{id}.json"));
    fs::write(&path, workload.to_string()).expect("write workload");
    Command::new(env!("CARGO_BIN_EXE_compare-evm2"))
        .arg("--workload")
        .arg(&path)
        .args(args)
        .output()
        .expect("run compare-evm2")
}

fn record(output: &Output) -> Value {
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "stderr: {stderr}");
    serde_json::from_str(&stdout).unwrap_or_else(|e| panic!("invalid record: {e}\n{stdout}"))
}

fn assert_rejected(output: &Output, message: &str) {
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success());
    assert!(output.stdout.is_empty(), "unexpected record on stdout");
    assert!(stderr.contains(message), "stderr: {stderr}");
}

#[cfg(not(feature = "jit"))]
#[test]
fn jit_engine_fails_without_jit_feature() {
    let w = workload("stop", "CANCUN", "0x00");
    for mode in ["warm", "cold"] {
        let args = ["--engine", "evm2-jit", "--mode", mode, "--iterations", "1", "--target-ms", "0"];
        let r = record(&run(&format!("jit_{mode}"), &w, &args));
        assert_eq!(r["status"], "failed", "mode {mode}: {r}");
        assert_eq!(r["reason"], "evm2-jit feature not enabled in this build");
    }
}

#[test]
fn unknown_mode_is_rejected() {
    let w = workload("stop", "CANCUN", "0x00");
    let out = run("unknown_mode", &w, &["--mode", "clod", "--iterations", "1", "--target-ms", "0"]);
    assert_rejected(&out, "unknown --mode: clod");
}

#[test]
fn zero_samples_are_rejected() {
    let w = workload("stop", "CANCUN", "0x00");
    for mode in ["warm", "cold", "init"] {
        for flag in ["--iterations", "--max-samples"] {
            let out = run(&format!("zero_{mode}{flag}"), &w, &["--mode", mode, flag, "0"]);
            assert_rejected(&out, "--max-samples must be at least 1");
        }
    }
}

#[test]
fn small_warmup_requests_are_honored() {
    let w = workload("stop", "CANCUN", "0x00");
    for mode in ["warm", "cold"] {
        for warmup in ["0", "1", "2"] {
            let args = ["--mode", mode, "--warmup", warmup, "--iterations", "1", "--target-ms", "0"];
            let r = record(&run(&format!("warmup_{mode}_{warmup}"), &w, &args));
            assert_eq!(r["status"], "ok", "{r}");
            assert_eq!(r["warmup_runs"].to_string(), warmup, "mode {mode}");
        }
    }
}

#[test]
fn records_escape_workload_strings() {
    let fork = "fork \"x\"\\y\nz";
    let cases = [
        ("ok", "CANCUN", "0x00"),
        ("failed", "CANCUN", "0xfe"),
        ("unsupported_hardfork", fork, "0x00"),
    ];
    for (status, hardfork, code) in cases {
        let w = workload(TRICKY, hardfork, code);
        let args = ["--mode", "cold", "--iterations", "1", "--target-ms", "0"];
        let r = record(&run(&format!("escape_{status}"), &w, &args));
        assert_eq!(r["status"], status, "{r}");
        assert_eq!(r["workload"], TRICKY);
        assert_eq!(r["hardfork"], hardfork);
    }
}
