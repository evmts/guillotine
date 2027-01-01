//! Language-neutral "lane" protocol: a benchmark process that stays alive and executes one timed
//! block per request, so a referee can alternate engines every few milliseconds.
//!
//! stdin                      stdout (one JSON object per line)
//! (start)                    {"ready":true,"engine":..,"gas":..,"success":..,"output":"0x.."}
//! `run <calls> <settle>`     {"calls":N,"wall_ns":..,"cpu_ns":..}  or  {"error":".."}
//! `quit` or EOF              exits 0
use serde::Deserialize;
use std::hash::{BuildHasher, RandomState};
use std::io::{BufRead, Write};

#[derive(Deserialize)]
pub struct Block {
    pub number: String,
    pub timestamp: String,
    pub coinbase: String,
    pub basefee: String,
    pub prevrandao: String,
    pub gas_limit: String,
    pub chain_id: String,
}

#[derive(Deserialize)]
pub struct Account {
    pub address: String,
    pub balance: String,
    pub nonce: u64,
    pub code: String,
    #[serde(default)]
    pub storage: Vec<[String; 2]>,
}

#[derive(Deserialize)]
pub struct Tx {
    pub caller: String,
    pub to: String,
    pub value: String,
    pub input: String,
    pub gas_limit: String,
    pub gas_price: String,
    pub nonce: u64,
}

#[derive(Deserialize)]
pub struct Workload {
    pub hardfork: String,
    pub block: Block,
    pub accounts: Vec<Account>,
    pub tx: Tx,
}

pub type Fallible<T> = Result<T, String>;

fn digits(s: &str) -> &str {
    s.strip_prefix("0x").unwrap_or(s)
}

pub fn int(s: &str) -> Fallible<u128> {
    match digits(s) {
        "" => Ok(0),
        h => u128::from_str_radix(h, 16).map_err(|e| format!("bad integer {s:?}: {e}")),
    }
}

pub fn small(s: &str) -> Fallible<u64> {
    int(s)?.try_into().map_err(|_| format!("integer {s:?} exceeds 64 bits"))
}

pub fn blob(s: &str) -> Fallible<Vec<u8>> {
    hex::decode(digits(s)).map_err(|e| format!("bad hex: {e}"))
}

/// Left-pads to a 32-byte big-endian word.
pub fn word(s: &str) -> Fallible<[u8; 32]> {
    let h = digits(s);
    if h.len() > 64 {
        return Err(format!("word {s:?} exceeds 32 bytes"));
    }
    let raw = hex::decode(format!("{h:0>64}")).map_err(|e| format!("bad word {s:?}: {e}"))?;
    raw.try_into().map_err(|_| "word length".to_string())
}

pub fn address(s: &str) -> Fallible<[u8; 20]> {
    blob(s)?.try_into().map_err(|_| format!("address {s:?} is not 20 bytes"))
}

#[derive(PartialEq, Eq)]
pub struct Answer {
    pub success: bool,
    pub gas: u64,
    pub output: Vec<u8>,
}

/// One engine holding a loaded pre-state. Every call must start from that same pre-state.
pub trait Engine {
    /// Hot path: execute once and return (success, gas) without copying the output.
    fn call(&mut self) -> Fallible<(bool, u64)>;
    /// Checked path: execute once and return everything that is compared.
    fn answer(&mut self) -> Fallible<Answer>;
}

fn clock(id: libc::clockid_t) -> u64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `t` is a valid, writable timespec for the duration of the call.
    let rc = unsafe { libc::clock_gettime(id, &mut t) };
    assert_eq!(rc, 0, "clock_gettime failed");
    t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64
}

fn block(engine: &mut dyn Engine, want: &Answer, calls: u64, settle: u64, extra: u64) -> Fallible<(u64, u64)> {
    for _ in 0..settle {
        engine.call()?;
    }
    let total = calls + extra;
    let (mut gas, mut ok) = (0u128, true);
    let cpu = clock(libc::CLOCK_THREAD_CPUTIME_ID);
    let wall = clock(libc::CLOCK_MONOTONIC);
    for _ in 0..total {
        let (s, g) = engine.call()?;
        ok &= s == want.success;
        gas += g as u128;
    }
    let wall = clock(libc::CLOCK_MONOTONIC) - wall;
    let cpu = clock(libc::CLOCK_THREAD_CPUTIME_ID) - cpu;
    if !ok || gas != want.gas as u128 * total as u128 {
        return Err("status or gas changed between identical calls".into());
    }
    if engine.answer()? != *want {
        return Err("output changed between identical calls".into());
    }
    Ok((wall, cpu))
}

/// Gives every process a different heap layout by leaking a random number of blocks per size class.
///
/// Without this, anything that changes the first allocations (one longer command-line argument was
/// enough) moves the engine's state to other addresses, identically in every run: the same binary
/// measured 2.7% faster than itself on `weth`, and repetition only made the wrong answer look surer.
fn shuffle_heap() {
    let random = RandomState::new();
    for class in 0..12u32 {
        for step in 4..8usize {
            let size = step << (class + 1);
            let most = (1 << 16) / size;
            let count = random.hash_one((class, step)) as usize % most.clamp(1, 128);
            for _ in 0..count {
                std::mem::forget(std::hint::black_box(Vec::<u8>::with_capacity(size)));
            }
        }
    }
}

/// Runs `f` at a random stack depth, for the same reason.
fn at_random_depth<T>(steps: u64, f: &mut dyn FnMut() -> T) -> T {
    let pad = std::hint::black_box([0u8; 48]);
    let result = if steps == 0 { f() } else { at_random_depth(steps - 1, f) };
    std::hint::black_box(&pad);
    result
}

fn serve(name: &str, load: impl FnOnce(Workload) -> Fallible<Box<dyn Engine>>) -> Fallible<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (path, handicap) = match args.as_slice() {
        [p] => (p, 0),
        [p, flag, n] if flag == "--handicap-permille" => (p, n.parse::<u64>().map_err(|e| e.to_string())?),
        _ => return Err("usage: lane WORKLOAD.json [--handicap-permille N]".into()),
    };
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    let workload = serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))?;
    let mut engine = load(workload)?;
    let want = engine.answer()?;
    let mut out = std::io::stdout().lock();
    let mut say = |line: String| writeln!(out, "{line}").and_then(|_| out.flush()).map_err(|e| e.to_string());
    say(format!(
        r#"{{"ready":true,"engine":"{name}","success":{},"gas":{},"output":"0x{}"}}"#,
        want.success, want.gas, hex::encode(&want.output)
    ))?;
    // The handicap is a positive control with an exact ground truth: this lane really executes
    // N/1000 more calls than it reports. The remainder carries over, so nothing is rounded away.
    let mut owed = 0u64;
    for line in std::io::stdin().lock().lines() {
        let line = line.map_err(|e| e.to_string())?;
        let parts: Vec<&str> = line.split_whitespace().collect();
        match parts.as_slice() {
            ["quit"] => break,
            ["run", calls, settle] => {
                let calls: u64 = calls.parse().map_err(|_| "bad call count".to_string())?;
                let settle: u64 = settle.parse().map_err(|_| "bad settle count".to_string())?;
                if calls == 0 {
                    return Err("a block needs at least one call".into());
                }
                owed += calls * handicap;
                let (wall, cpu) = block(engine.as_mut(), &want, calls, settle, owed / 1000)?;
                owed %= 1000;
                say(format!(r#"{{"calls":{calls},"wall_ns":{wall},"cpu_ns":{cpu}}}"#))?;
            }
            _ => return Err(format!("unknown request {line:?}")),
        }
    }
    Ok(())
}

pub fn main(name: &str, load: impl FnOnce(Workload) -> Fallible<Box<dyn Engine>>) {
    shuffle_heap();
    let mut load = Some(load);
    let depth = RandomState::new().hash_one(0u8) % 64;
    let result = at_random_depth(depth, &mut || serve(name, load.take().expect("called once")));
    if let Err(e) = result {
        println!("{}", serde_json::json!({ "error": e }));
        std::process::exit(1);
    }
}
