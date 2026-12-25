//! gpu-evm-revm INPUT [OUTPUT]: runs a batch file on revm. The format is described in src/format.rs, `-` is
//! standard input or output.

use std::io::{Read, Write};
use std::process::ExitCode;

fn read(path: &str) -> std::io::Result<String> {
    if path != "-" {
        return std::fs::read_to_string(path);
    }
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text)?;
    Ok(text)
}

fn work(input: &str, output: &str) -> Result<(), String> {
    let text = read(input).map_err(|error| format!("{input}: {error}"))?;
    let result = gpu_evm_revm::format::run(&text).map_err(|error| format!("{input}: {error}"))?;
    let written = match output {
        "-" => std::io::stdout().write_all(result.as_bytes()),
        path => std::fs::write(path, result),
    };
    written.map_err(|error| format!("{output}: {error}"))
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (input, output) = match args.as_slice() {
        [input] => (input.as_str(), "-"),
        [input, output] => (input.as_str(), output.as_str()),
        _ => {
            eprintln!("usage: gpu-evm-revm INPUT [OUTPUT]");
            return ExitCode::from(2);
        }
    };
    match work(input, output) {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}
