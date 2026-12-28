use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_guillotine-rs-cli"))
        .args(args)
        .env_remove("GUILLOTINE_FFI_LIB")
        .output()
        .unwrap()
}

fn assert_usage_error(args: &[&str], message: &str) {
    let out = run(args);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(2), "{stderr}");
    assert!(out.stdout.is_empty());
    assert!(stderr.contains(message), "{stderr}");
}

#[test]
fn zero_internal_runs_is_rejected() {
    assert_usage_error(&["--workload", "w.json", "--internal-runs", "0"], "--internal-runs must be at least 1");
}

#[test]
fn missing_option_values_are_rejected() {
    assert_usage_error(&["--workload"], "--workload requires a value");
    assert_usage_error(&["--internal-runs"], "--internal-runs requires a value");
}

#[test]
fn startup_mode_ignores_zero_runs() {
    let out = run(&["--measure-startup", "--internal-runs", "0"]);
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stdout).contains("\"startup_only\":true"));
}
