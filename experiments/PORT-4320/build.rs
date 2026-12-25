//! Compile the Brotli encoder Guillotine already vendors for Nitro; it is the oracle.
use std::{fs, path::Path};

fn main() {
    let root = Path::new("../../lib/nitro-brotli/vendor/c");
    println!("cargo:rerun-if-changed={}", root.display());
    println!("cargo:rerun-if-changed=oracle.c");
    let mut build = cc::Build::new();
    build
        .include(root.join("include"))
        .define("BROTLI_ENCODER_CLEANUP_ON_OOM", None)
        .define("BROTLI_BUILD_PORTABLE", None)
        .file("oracle.c");
    for dir in ["common", "enc"] {
        let mut files: Vec<_> = fs::read_dir(root.join(dir))
            .expect("run inside a Guillotine checkout")
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.extension().is_some_and(|ext| ext == "c"))
            .collect();
        files.sort();
        build.files(files);
    }
    build.compile("nitro_oracle");
}
