#![cfg(unix)]

use std::{env, fs, os::unix::fs::PermissionsExt, path::Path, process::Command};

/// Cargo must locate the binary itself so configured target directories work.
/// A stub stands in for cargo and `--dry-run` is passed, so no replay can start.
#[test]
fn launcher_lets_cargo_locate_the_binary() {
    let root = env!("CARGO_MANIFEST_DIR");
    let bin = Path::new(env!("CARGO_TARGET_TMPDIR")).join("stub-bin");
    fs::create_dir_all(&bin).unwrap();
    let cargo = bin.join("cargo");
    fs::write(&cargo, "#!/bin/sh\necho \"$*\"\n").unwrap();
    fs::set_permissions(&cargo, fs::Permissions::from_mode(0o755)).unwrap();

    let output = Command::new("bash")
        .arg(format!("{root}/run-manual.sh"))
        .arg("--dry-run")
        .env("CONFIRM_FULL_CHAIN_REPLAY", "1")
        .env("CARGO_TARGET_DIR", "/nonexistent/target")
        .env("PATH", format!("{}:{}", bin.display(), env::var("PATH").unwrap()))
        .output()
        .unwrap();

    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert_eq!(
        String::from_utf8(output.stdout).unwrap().trim(),
        format!("run --release --manifest-path {root}/Cargo.toml -- --i-know-full-chain-is-expensive --dry-run")
    );
}
