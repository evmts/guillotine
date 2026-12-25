//! The Arbitrum comparator's seven workloads, with only the poster-pricing step swapped.
//!
//! Execution reuses `bench/chains/builtins/arbos_peer.rs` unchanged: its precompiles, prepay
//! and settlement. Unlike the original, pricing runs inside the timer, because a simulator
//! has to price every candidate transaction and the Zig side already pays for it there.
use port_4320::{Price, Sizer, corpus::Tx, oracle, poster_gas};
use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    time::Instant,
};

#[allow(dead_code)]
#[path = "../../../../bench/chains/builtins/arbos_peer.rs"]
mod arbos;

type Db = CacheDB<EmptyDB>;
const SENDER: Address = address!("00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0000000000000000000000000000000000000b0b");
const BENEFICIARY: Address = address!("0000000000000000000000000000000000000fee");
const CONTRACT: Address = address!("000000000000000000000000000000000000c0de");
const TOKENS: [Address; 2] = [
    address!("0000000000000000000000000000000000010001"),
    address!("0000000000000000000000000000000000010002"),
];
const FUNDED: u128 = 1_000_000_000_000_000_000_000;
const PER_UNIT: u128 = 1_000_000_000;
const PAIR: &str = include_str!("../../../../bench/chains/builtins/uniswap_v2_pair.hex");
const WARMUP: usize = 200;
const SAMPLES: usize = 2_001;

struct Workload {
    name: &'static str,
    to: Address,
    value: u128,
    input: Vec<u8>,
    contracts: Vec<(Address, Vec<u8>)>,
    slots: Vec<(Address, U256, U256)>,
}

fn word(n: U256) -> [u8; 32] {
    n.to_be_bytes()
}

fn id(address: Address) -> U256 {
    address.into_word().into()
}

fn balance_slot(owner: Address) -> U256 {
    keccak256([word(id(owner)), word(U256::from(1))].concat()).into()
}

fn call(signature: &str, words: &[U256]) -> Vec<u8> {
    let mut out = keccak256(signature)[..4].to_vec();
    out.extend(words.iter().flat_map(|w| w.to_be_bytes::<32>()));
    out
}

fn workloads() -> Vec<Workload> {
    let n = |v: u128| U256::from(v);
    let pair = hex::decode(PAIR.trim()).unwrap();
    let code = |name, code: &str| Workload {
        name,
        to: CONTRACT,
        value: 0,
        input: vec![],
        contracts: vec![(CONTRACT, hex::decode(code).unwrap())],
        slots: vec![(CONTRACT, n(0), n(0))],
    };
    let precompile = |name, to: u64, signature| Workload {
        name,
        to: Address::from_word(U256::from(to).into()),
        value: 0,
        input: call(signature, &[]),
        contracts: vec![],
        slots: vec![],
    };
    vec![
        Workload {
            name: "eth_transfer",
            to: RECIPIENT,
            value: 1_000_000_000_000_000,
            input: vec![],
            contracts: vec![],
            slots: vec![],
        },
        Workload {
            name: "erc20_transfer",
            to: CONTRACT,
            value: 0,
            input: call("transfer(address,uint256)", &[id(RECIPIENT), n(23)]),
            contracts: vec![(CONTRACT, pair.clone())],
            slots: vec![
                (CONTRACT, balance_slot(SENDER), n(1_000)),
                (CONTRACT, balance_slot(RECIPIENT), n(40)),
            ],
        },
        Workload {
            name: "uniswap_v2_swap",
            to: CONTRACT,
            value: 0,
            input: call(
                "swap(uint256,uint256,address,bytes)",
                &[n(0), n(90), id(RECIPIENT), n(128), n(0)],
            ),
            contracts: [CONTRACT, TOKENS[0], TOKENS[1]].map(|a| (a, pair.clone())).into(),
            slots: vec![
                (CONTRACT, n(6), id(TOKENS[0])),
                (CONTRACT, n(7), id(TOKENS[1])),
                (CONTRACT, n(8), n(1_000 | 1_000 << 112)),
                (CONTRACT, n(9), n(0)),
                (CONTRACT, n(10), n(0)),
                (CONTRACT, n(12), n(1)),
                (TOKENS[0], balance_slot(CONTRACT), n(1_100)),
                (TOKENS[1], balance_slot(CONTRACT), n(1_000)),
                (TOKENS[1], balance_slot(RECIPIENT), n(40)),
            ],
        },
        code(
            "keccak_mapping",
            "600060405b80600052600260205260406000209091189060019003806004575060005500",
        ),
        code("compute_prague", "600060c85b801581019091019060019003806004575060005500"),
        precompile("arbsys_block_number", 0x64, "arbBlockNumber()"),
        precompile("arbgasinfo_poster_fee", 0x6c, "getCurrentTxL1GasFees()"),
    ]
}

/// The gas limit in the original suite, before poster gas is reserved from it.
const GAS_LIMIT: u64 = 350_000;

fn envelope(w: &Workload) -> Vec<u8> {
    Tx {
        chain_id: arbos::CHAIN_ID,
        nonce: 0,
        tip: arbos::TIP.into(),
        max_fee: (arbos::BASE_FEE * 2 + arbos::TIP).into(),
        gas: GAS_LIMIT,
        to: w.to.0.0,
        value: w.value,
        data: &w.input,
        odd: true,
        r: keccak256("benchmark signature r").0,
        s: keccak256("benchmark signature s").0,
    }
    .envelope()
}

fn seed(w: &Workload) -> Db {
    let mut db = Db::default();
    let funded = AccountInfo { balance: U256::from(FUNDED), ..Default::default() };
    db.insert_account_info(SENDER, funded);
    for (at, code) in &w.contracts {
        let code = Bytecode::new_legacy(Bytes::copy_from_slice(code));
        let info = AccountInfo {
            nonce: 1,
            code_hash: code.hash_slow(),
            code: Some(code),
            ..Default::default()
        };
        db.insert_account_info(*at, info);
    }
    for (at, key, value) in &w.slots {
        db.insert_account_storage(*at, *key, *value).unwrap();
    }
    db
}

/// How a configuration turns an envelope into poster gas.
#[derive(Clone, Copy, PartialEq)]
enum Pricer {
    /// Poster gas computed beforehand: execution alone.
    Free,
    /// Today's Rust peer.
    Lz77,
    /// Today's Zig host: Nitro's encoder at the pre-ArbOS-20 level.
    Level0,
    Level1,
    Level1Pooled,
    Sizer,
}

#[derive(Debug, PartialEq)]
struct Outcome {
    poster: u64,
    gas: u64,
    sender: U256,
    l1_pool: U256,
    network: U256,
    output: Bytes,
    logs: usize,
}

struct Scratch {
    out: Vec<u8>,
    sizer: Sizer,
}

fn price(pricer: Pricer, tx: &[u8], known: u64, s: &mut Scratch) -> u64 {
    let len = match pricer {
        Pricer::Free => return known,
        Pricer::Lz77 => return arbos::poster_gas(tx),
        Pricer::Level0 => oracle::compress(tx, 0, false, &mut s.out),
        Pricer::Level1 => oracle::compress(tx, 1, false, &mut s.out),
        Pricer::Level1Pooled => oracle::compress(tx, 1, true, &mut s.out),
        Pricer::Sizer => s.sizer.compressed_len(tx).unwrap(),
    };
    poster_gas(len, Price { per_unit: PER_UNIT, gas: arbos::BASE_FEE.into() })
}

/// Median time and the outcome of pricing, executing and settling `w`.
fn run(w: &Workload, pricer: Pricer, scratch: &mut Scratch) -> (Outcome, f64) {
    let raw = envelope(w);
    let base = seed(w);
    let known = price(Pricer::Level1, &raw, 0, scratch);
    let mut cfg = CfgEnv::new_with_spec(SpecId::PRAGUE);
    cfg.chain_id = arbos::CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(22_000_000),
        beneficiary: arbos::BATCH_POSTER,
        timestamp: U256::from(1_750_000_000),
        gas_limit: 1 << 50,
        basefee: arbos::BASE_FEE,
        prevrandao: Some(B256::ZERO),
        ..Default::default()
    };
    // The provider captures the poster fee, so it is built for this pricer's own answer.
    let billed = price(pricer, &raw, known, scratch);
    let mut vm = Context::mainnet()
        .with_db(base.clone())
        .with_cfg(cfg)
        .with_block(block)
        .build_mainnet()
        .with_precompiles(arbos::Provider::new(billed));
    let template = TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(w.to))
        .value(U256::from(w.value))
        .data(Bytes::copy_from_slice(&w.input))
        .gas_price((arbos::BASE_FEE * 2 + arbos::TIP).into())
        .gas_priority_fee(Some(arbos::TIP.into()))
        .chain_id(Some(arbos::CHAIN_ID))
        .nonce(0)
        .build()
        .unwrap();

    let mut times = Vec::with_capacity(SAMPLES);
    let mut first = None;
    for i in 0..WARMUP + SAMPLES {
        let (mut tx, db) = (template.clone(), base.clone());
        let start = Instant::now();
        let poster = price(pricer, std::hint::black_box(&raw), known, scratch);
        tx.gas_limit = GAS_LIMIT - poster;
        vm.ctx.journaled_state.database = db;
        arbos::prepay(&mut vm.ctx.journaled_state.database, poster);
        let res = vm.transact_commit(tx).expect("transaction");
        arbos::settle(&mut vm.ctx.journaled_state.database, poster, res.tx_gas_used());
        let ns = start.elapsed().as_nanos();
        if i >= WARMUP {
            times.push(ns);
        }
        assert!(res.is_success(), "{} failed", w.name);
        let balance = |a| vm.ctx.journaled_state.database.cache.accounts[&a].info.balance;
        let outcome = Outcome {
            poster,
            gas: res.tx_gas_used() + poster,
            sender: balance(SENDER),
            l1_pool: balance(arbos::L1_VAULT),
            network: balance(BENEFICIARY),
            output: res.output().cloned().unwrap_or_default(),
            logs: res.logs().len(),
        };
        let paid = U256::from(FUNDED - w.value) - outcome.sender;
        assert_eq!(paid, outcome.l1_pool + outcome.network, "{}: wei not conserved", w.name);
        assert_eq!(*first.get_or_insert(outcome_copy(&outcome)), outcome, "{} drifted", w.name);
    }
    times.sort_unstable();
    (first.unwrap(), times[SAMPLES / 2] as f64)
}

/// `Result` in bench_builtins.zig.
#[repr(C)]
#[derive(Default)]
struct ZigResult {
    success: u8,
    gas: u64,
    poster_gas: u64,
    nonce: u64,
    fee: [u8; 32],
    sender: [u8; 32],
    recipient: [u8; 32],
    beneficiary: [u8; 32],
    base_vault: [u8; 32],
    l1_vault: [u8; 32],
    operator_vault: [u8; 32],
    storage: [u8; 32],
    output: [u8; 32],
    logs: [u8; 32],
    median_ns: f64,
}

unsafe extern "C" {
    fn dlopen(path: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
}

type EnvelopeFn = unsafe extern "C" fn(usize, *mut u8, usize) -> usize;
type BenchFn = unsafe extern "C" fn(usize, u8, *mut ZigResult) -> i32;

/// Guillotine itself, through the bridge the original comparator loads.
struct Guillotine {
    envelope: EnvelopeFn,
    bench: BenchFn,
}

impl Guillotine {
    fn load() -> Option<Self> {
        let path = CString::new(std::env::var("GUILLOTINE_BENCH_LIB").ok()?).unwrap();
        // SAFETY: the library is the repository's own bridge, whose exports have these types.
        unsafe {
            let handle = dlopen(path.as_ptr(), 2);
            assert!(!handle.is_null(), "cannot load {path:?}");
            let symbol = |name: &CStr| {
                let at = dlsym(handle, name.as_ptr());
                assert!(!at.is_null(), "missing {name:?}");
                at
            };
            Some(Self {
                envelope: std::mem::transmute::<*mut c_void, EnvelopeFn>(symbol(c"gbuiltin_envelope")),
                bench: std::mem::transmute::<*mut c_void, BenchFn>(symbol(c"gbuiltin_bench")),
            })
        }
    }

    /// Check identical input and identical bills at level 0, then return the median time of
    /// the `optimized` profile. Its timer also covers poster pricing.
    fn check(&self, index: usize, w: &Workload, level0: &Outcome) -> f64 {
        let mut raw = [0; 1024];
        // SAFETY: the buffer length is passed along.
        let len = unsafe { (self.envelope)(index, raw.as_mut_ptr(), raw.len()) };
        assert_eq!(raw[..len], envelope(w), "{}: different transaction", w.name);
        let mut r = ZigResult::default();
        // SAFETY: `r` has the bridge's layout.
        assert_eq!(unsafe { (self.bench)(index, 1, &mut r) }, 0, "{}: bridge failed", w.name);
        assert_eq!((r.success, r.poster_gas, r.gas), (1, level0.poster, level0.gas), "{}", w.name);
        let wei = [r.sender, r.l1_vault, r.base_vault].map(U256::from_be_bytes);
        assert_eq!(wei, [level0.sender, level0.l1_pool, level0.network], "{}", w.name);
        assert_eq!(r.output, keccak256(&level0.output).0, "{}", w.name);
        r.median_ns
    }
}

fn outcome_copy(o: &Outcome) -> Outcome {
    Outcome { output: o.output.clone(), ..*o }
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("envelopes") {
        for w in workloads() {
            println!("{} {}", w.name, hex::encode(envelope(&w)));
        }
        return;
    }
    let mut scratch = Scratch { out: Vec::new(), sizer: Sizer::new() };
    let mut accuracy = Vec::new();
    let mut speed = Vec::new();
    let guillotine = Guillotine::load();
    for (i, w) in workloads().into_iter().enumerate() {
        let mut go = |pricer| run(&w, pricer, &mut scratch);
        let (truth, level1) = go(Pricer::Level1);
        let (stale, _) = go(Pricer::Lz77);
        let (zig, level0) = go(Pricer::Level0);
        let (pooled_outcome, pooled) = go(Pricer::Level1Pooled);
        let (sized_outcome, sized) = go(Pricer::Sizer);
        let (_, evm) = go(Pricer::Free);
        assert_eq!(truth, pooled_outcome, "{}", w.name);
        assert_eq!(truth, sized_outcome, "{}: the sizer changed the bill", w.name);
        let native = guillotine.as_ref().map(|g| g.check(i, &w, &zig));
        let native = native.map_or("not run".into(), |ns| format!("{ns:.0}"));
        let off = |p: u64| 100.0 * (p as f64 / truth.poster as f64 - 1.0);
        accuracy.push(format!(
            "| `{}` | {} | {} | {} ({:+.1}%) | {} ({:+.1}%) | {} |",
            w.name, truth.gas, truth.poster, stale.poster, off(stale.poster),
            zig.poster, off(zig.poster), sized_outcome.poster
        ));
        speed.push(format!(
            "| `{}` | {evm:.0} | {level0:.0} | {level1:.0} | {pooled:.0} | {sized:.0} | {:.2}x | {:.2}x | {native} |",
            w.name, level1 / sized, pooled / sized
        ));
    }
    println!("## Poster gas\n");
    println!("| Workload | Total gas (level 1) | Nitro level 1 | Rust peer today, LZ77 | Zig host today, level 0 | Sizer |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: |");
    accuracy.iter().for_each(|row| println!("{row}"));
    println!("\n## Price + execute + settle, median ns on reused revm\n");
    println!("| Workload | Execution only | C level 0 | C level 1 | C level 1, pooled | Sizer | vs C level 1 | vs pooled | Guillotine today, level 0 |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");
    speed.iter().for_each(|row| println!("{row}"));
}
