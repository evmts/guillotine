use std::process::Command;

fn assert_usage_error(args: &[&str], message: &str) {
    let out = Command::new(env!("CARGO_BIN_EXE_op-compare"))
        .args(args)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(2), "{stderr}");
    assert!(stderr.contains(message) && stderr.contains("usage:"), "{stderr}");
}

#[test]
fn missing_out_is_rejected_before_loading_library() {
    assert_usage_error(&["--lib", "missing.so", "--fixtures", "."], "--out is required");
}

#[test]
fn unknown_flag_is_rejected() {
    assert_usage_error(&["--lib", "missing.so", "--output", "x.json"], "unknown argument --output");
}

#[test]
fn trailing_flag_is_rejected() {
    assert_usage_error(&["--out", "x.json", "--lib"], "--lib requires a value");
}
