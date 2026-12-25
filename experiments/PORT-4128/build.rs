//! Optional native engines. Nothing is downloaded: point the variables at
//! archives you built yourself (commands in README.md).
use std::env;

fn main() {
    println!("cargo:rustc-check-cfg=cfg(have_mcl)");
    println!("cargo:rustc-check-cfg=cfg(have_zig)");
    for (var, lib, cfg) in [
        ("MCL_LIB_DIR", "mcl", "have_mcl"),
        ("ZIG_BN254_LIB_DIR", "zigbn254", "have_zig"),
    ] {
        println!("cargo:rerun-if-env-changed={var}");
        let Ok(dir) = env::var(var) else { continue };
        println!("cargo:rerun-if-changed={dir}/lib{lib}.a");
        println!("cargo:rustc-link-search=native={dir}");
        println!("cargo:rustc-link-lib=static={lib}");
        println!("cargo:rustc-cfg={cfg}");
        if lib == "mcl" {
            println!("cargo:rustc-link-lib=dylib=stdc++");
        }
    }
}
