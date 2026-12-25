//! `txcapsule`: turn a replay bundle into self-contained transactions, then check any of them, in
//! any order, on any number of threads, comparing state as well as receipts.

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

mod bundle;
mod capsule;
mod engine;
mod link;
mod record;
#[cfg(feature = "revm")]
mod revm_engine;
mod state;
mod verify;

use alloy_primitives::{Address, U256};
use capsule::{Footprint, Reader};
use evm2::interpreter::opcode::OpCode;
use state::Fault;
use std::{collections::HashMap, fs, path::PathBuf, process::ExitCode};

pub type Result<T, E = Box<dyn std::error::Error>> = std::result::Result<T, E>;

const USAGE: &str = "\
txcapsule record  --bundle BUNDLE.json --out FILE [--seal BUNDLE_OUT.json]
txcapsule verify  FILE [--threads N] [--engine evm2|revm] [--in-order] [--no-link]
                       [--tx BLOCK:INDEX] [--affected-by OP,OP,0xPRECOMPILE]
                       [--fault OP:OP] [--show N] [--json REPORT.json]
txcapsule extract FILE --tx BLOCK:INDEX --out FILE
txcapsule stats   FILE

verify exits 1 when a capsule diverges and 2 when it cannot run.
--seal writes the bundle with the receipts evm2 produced (synthetic bundles only).
--in-order replays on one evolving state, as bench/blocks does, for comparison.
--fault swaps two opcodes in all loaded code to imitate an engine bug.";

struct Args {
    file: Option<PathBuf>,
    flags: HashMap<String, String>,
}

impl Args {
    fn parse(args: impl Iterator<Item = String>) -> Result<Self> {
        let mut out = Self {
            file: None,
            flags: HashMap::new(),
        };
        let mut args = args.peekable();
        while let Some(arg) = args.next() {
            match arg.strip_prefix("--") {
                Some(name @ ("in-order" | "no-link")) => {
                    out.flags.insert(name.into(), String::new());
                }
                Some(
                    name @ ("bundle" | "out" | "seal" | "threads" | "engine" | "tx" | "affected-by"
                    | "fault" | "show" | "json"),
                ) => {
                    let value = args
                        .next()
                        .ok_or_else(|| format!("missing value for --{name}"))?;
                    out.flags.insert(name.into(), value);
                }
                Some(name) => return Err(format!("unknown flag --{name}").into()),
                None if out.file.is_none() => out.file = Some(arg.into()),
                None => return Err(format!("unexpected argument {arg}").into()),
            }
        }
        Ok(out)
    }
    fn get(&self, name: &str) -> Option<&str> {
        self.flags.get(name).map(String::as_str)
    }
    fn need(&self, name: &str) -> Result<&str> {
        self.get(name)
            .ok_or_else(|| format!("--{name} is required").into())
    }
    fn open(&self) -> Result<Reader> {
        Reader::open(self.file.as_deref().ok_or("capsule file is required")?)
    }
}

fn opcode(name: &str) -> Result<u8> {
    OpCode::parse(name)
        .map(OpCode::get)
        .ok_or_else(|| format!("unknown opcode {name}").into())
}

fn find(reader: &Reader, name: &str) -> Result<usize> {
    (0..reader.entries.len())
        .find(|&i| reader.name(i) == name)
        .ok_or_else(|| format!("no capsule {name}").into())
}

fn affected(list: &str) -> Result<Footprint> {
    let mut f = Footprint::default();
    for name in list.split(',') {
        if name.starts_with("0x") {
            let n: U256 = name.parse()?;
            let address = Address::from_word(n.into());
            f.precompiles |= Footprint::precompile_bit(&address)
                .ok_or_else(|| format!("{name} is not a precompile address"))?;
        } else {
            f.opcodes.set_bit(opcode(name)? as usize, true);
        }
    }
    Ok(f)
}

fn run() -> Result<bool> {
    let mut args = std::env::args().skip(1);
    let command = args.next().unwrap_or_default();
    let args = Args::parse(args)?;
    match command.as_str() {
        "record" => {
            let bundle = PathBuf::from(args.need("bundle")?);
            record::run(
                &bundle,
                args.need("out")?.as_ref(),
                args.get("seal").map(str::as_ref),
            )?;
        }
        "verify" => {
            let reader = args.open()?;
            let only = args.get("tx").map(|name| find(&reader, name)).transpose()?;
            let select = args.get("affected-by").map(affected).transpose()?;
            let fault = args
                .get("fault")
                .map(|f| {
                    let (a, b) = f.split_once(':').ok_or("--fault wants OP:OP")?;
                    Ok::<_, Box<dyn std::error::Error>>(Fault(opcode(a)?, opcode(b)?))
                })
                .transpose()?;
            let revm = match args.get("engine").unwrap_or("evm2") {
                "evm2" => false,
                "revm" if cfg!(feature = "revm") => true,
                name => return Err(format!("engine {name} is not available").into()),
            };
            let threads: usize = args.get("threads").unwrap_or("1").parse()?;
            if threads == 0 {
                return Err("--threads must be positive".into());
            }
            let in_order = args.get("in-order").is_some();
            if in_order && (threads > 1 || revm || only.is_some() || select.is_some()) {
                return Err("--in-order runs every capsule on one evm2 thread".into());
            }
            let report = verify::run(
                &reader,
                &verify::Options {
                    threads,
                    revm,
                    in_order,
                    // Linkage is a property of the file. A partial run does not depend on it.
                    link: args.get("no-link").is_none() && only.is_none() && select.is_none(),
                    only,
                    select,
                    fault,
                },
            )?;
            report.print(args.get("show").unwrap_or("5").parse()?);
            if let Some(path) = args.get("json") {
                fs::write(path, serde_json::to_vec_pretty(&report)?)?;
            }
            return Ok(report.divergent.is_empty());
        }
        "extract" => {
            let reader = args.open()?;
            let data = reader.extract(find(&reader, args.need("tx")?)?)?;
            fs::write(args.need("out")?, &data)?;
            println!("wrote {} bytes", data.len());
        }
        "stats" => {
            let reader = args.open()?;
            println!(
                "{} blocks, {} capsules, {} codes, {} bytes, root {}",
                reader.blocks.len(),
                reader.entries.len(),
                reader.code_hashes.len(),
                reader.size,
                reader.root
            );
            for op in (0..=255).filter_map(OpCode::new) {
                let n = reader
                    .entries
                    .iter()
                    .filter(|e| e.footprint.opcodes.bit(op.get() as usize))
                    .count();
                if n != 0 {
                    println!("{:<16}{n}", op.as_str());
                }
            }
        }
        _ => return Err(USAGE.into()),
    }
    Ok(true)
}

fn main() -> ExitCode {
    match run() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::from(1),
        Err(error) => {
            eprintln!("{error}");
            ExitCode::from(2)
        }
    }
}
