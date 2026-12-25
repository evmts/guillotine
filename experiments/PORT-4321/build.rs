//! Compiles the maintained comparator (`bench/chains/arc/compare/src/main.rs`) into this
//! crate unmodified, so the baseline and the oracle are the shipped Arc rules, not a copy.
//! Only two mechanical edits are made: inner doc comments are dropped (they are illegal in
//! `include!`) and the genesis `include_bytes!` paths become absolute.

use std::{env, fs, path::PathBuf};

fn main() {
    let here = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"));
    let root = here.join("../..").canonicalize().expect("experiment lives two levels below the repository root");
    let source = root.join("bench/chains/arc/compare/src/main.rs");
    println!("cargo:rerun-if-changed={}", source.display());
    let text = fs::read_to_string(&source).expect("read the maintained Arc comparator");
    let relative = "\"../../../../../";
    assert!(text.contains(relative), "comparator no longer embeds the genesis bytecode by relative path");
    let body: String = text.lines().filter(|l| !l.starts_with("//!")).flat_map(|l| [l, "\n"]).collect();
    let body = body.replace(relative, &format!("\"{}/", root.display()));
    let out = PathBuf::from(env::var("OUT_DIR").expect("cargo sets OUT_DIR")).join("original.rs");
    fs::write(out, body).expect("write the generated module");
}
