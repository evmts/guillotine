// Shared in-process parity and timing harness, following the Polygon and Arc suites.
#[cfg(feature = "base")]
use op_revm::revm;
use revm::{
    Context, ExecuteCommitEvm,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, Log, TxKind, U256, address, keccak256},
    state::AccountInfo,
};
use std::{env, ffi::CStr, path::PathBuf, time::Instant};

const SENDER: Address = address!("00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0000000000000000000000000000000000000b0b");
const BENEFICIARY: Address = address!("0000000000000000000000000000000000000fee");
const FUNDED: u128 = 1_000_000_000_000_000_000_000;
const WARMUP: usize = 24;
const SAMPLES: usize = 80;
const PROFILES: [(u8, &str); 4] = [
    (0, "Guillotine portable"),
    (1, "Guillotine optimized"),
    (2, "Guillotine keccak-cached"),
    (3, "Guillotine jit-aggressive"),
];

#[repr(C)]
struct Slot {
    address: [u8; 20],
    key: [u8; 32],
    initial: [u8; 32],
}

#[repr(C)]
struct Contract {
    address: [u8; 20],
    code: *const u8,
    code_len: usize,
}

#[repr(C)]
struct Fixture {
    name: *const libc::c_char,
    to: [u8; 20],
    gas_limit: u64,
    value: u64,
    input: *const u8,
    input_len: usize,
    contracts: *const Contract,
    contracts_len: usize,
    slots: *const Slot,
    slots_len: usize,
}

impl Fixture {
    fn name(&self) -> &str {
        unsafe { CStr::from_ptr(self.name) }.to_str().unwrap()
    }

    fn data(&self) -> Bytes {
        Bytes::copy_from_slice(unsafe { from_bridge(self.input, self.input_len) })
    }

    fn slots(&self) -> &[Slot] {
        unsafe { from_bridge(self.slots, self.slots_len) }
    }

    fn contracts(&self) -> &[Contract] {
        unsafe { from_bridge(self.contracts, self.contracts_len) }
    }
}

// The loaded Zig library owns these immutable, process-lifetime descriptors.
unsafe fn from_bridge<T>(ptr: *const T, len: usize) -> &'static [T] {
    if len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

#[repr(C)]
#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
struct Digest {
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
}

#[repr(C)]
#[derive(Default)]
struct Measurement {
    digest: Digest,
    median_ns: f64,
}

struct Bridge {
    fixture: unsafe extern "C" fn(usize) -> *const Fixture,
    envelope: unsafe extern "C" fn(usize, *mut u8, usize) -> usize,
    bench: unsafe extern "C" fn(usize, u8, *mut Measurement) -> i32,
}

fn load_bridge() -> Bridge {
    let slug = peer::SLUG;
    let ext = if cfg!(target_os = "macos") {
        "dylib"
    } else {
        "so"
    };
    let path = env::var_os("GUILLOTINE_BENCH_LIB")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../..");
            root.join(format!("zig-out/lib/libguillotine_{slug}_bench.{ext}"))
        });
    let c_path = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(
            !handle.is_null(),
            "dlopen {} failed: {}",
            path.display(),
            CStr::from_ptr(libc::dlerror()).to_string_lossy()
        );
        let symbol = |name: &CStr| {
            let ptr = libc::dlsym(handle, name.as_ptr());
            assert!(!ptr.is_null(), "missing bridge symbol {name:?}");
            ptr
        };
        Bridge {
            fixture: std::mem::transmute::<*mut libc::c_void, _>(symbol(c"gbuiltin_fixture")),
            envelope: std::mem::transmute::<*mut libc::c_void, _>(symbol(c"gbuiltin_envelope")),
            bench: std::mem::transmute::<*mut libc::c_void, _>(symbol(c"gbuiltin_bench")),
        }
    }
}

type Db = CacheDB<EmptyDB>;

fn seed(fixture: &Fixture, tuned: bool) -> Db {
    let mut db = Db::default();
    db.insert_account_info(
        SENDER,
        AccountInfo {
            balance: U256::from(FUNDED),
            ..Default::default()
        },
    );
    for contract in fixture.contracts() {
        let raw = Bytes::copy_from_slice(unsafe { from_bridge(contract.code, contract.code_len) });
        // The tuned VM reuses analyzed bytecode and its allocated execution context.
        let code = if tuned {
            Bytecode::new_legacy(raw)
        } else {
            Bytecode::new_raw(raw)
        };
        db.insert_account_info(
            Address::from(contract.address),
            AccountInfo {
                nonce: 1,
                code_hash: code.hash_slow(),
                code: Some(code),
                ..Default::default()
            },
        );
    }
    for slot in fixture.slots() {
        db.insert_account_storage(
            Address::from(slot.address),
            U256::from_be_bytes(slot.key),
            U256::from_be_bytes(slot.initial),
        )
        .unwrap();
    }
    db
}

fn tx(fixture: &Fixture, poster_gas: u64) -> TxEnv {
    TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(Address::from(fixture.to)))
        .value(U256::from(fixture.value))
        .data(fixture.data())
        .gas_limit(fixture.gas_limit - poster_gas)
        .gas_price((peer::BASE_FEE * 2 + peer::TIP).into())
        .gas_priority_fee(Some(peer::TIP.into()))
        .chain_id(Some(peer::CHAIN_ID))
        .nonce(0)
        .build()
        .unwrap()
}

fn balance(db: &Db, address: Address) -> U256 {
    db.cache
        .accounts
        .get(&address)
        .map(|acc| acc.info.balance)
        .unwrap_or_default()
}

fn hash_logs(logs: &[Log]) -> [u8; 32] {
    let mut bytes = Vec::new();
    for log in logs {
        bytes.extend_from_slice(log.address.as_slice());
        bytes.push(log.data.topics().len().try_into().unwrap());
        for topic in log.data.topics() {
            bytes.extend_from_slice(topic.as_slice());
        }
        bytes.extend_from_slice(&u32::try_from(log.data.data.len()).unwrap().to_be_bytes());
        bytes.extend_from_slice(&log.data.data);
    }
    keccak256(bytes).0
}

fn digest<H>(
    fixture: &Fixture,
    db: &Db,
    res: &revm::context_interface::result::ExecutionResult<H>,
    poster_gas: u64,
) -> Digest {
    let mut storage = Vec::new();
    for slot in fixture.slots() {
        let value = db
            .cache
            .accounts
            .get(&Address::from(slot.address))
            .and_then(|acc| acc.storage.get(&U256::from_be_bytes(slot.key)))
            .copied()
            .unwrap_or_default();
        storage.extend_from_slice(&value.to_be_bytes::<32>());
    }
    let sender = balance(db, SENDER);
    Digest {
        success: res.is_success().into(),
        gas: res.tx_gas_used() + poster_gas,
        poster_gas,
        nonce: db.cache.accounts[&SENDER].info.nonce,
        fee: (U256::from(FUNDED - u128::from(fixture.value)) - sender).to_be_bytes(),
        sender: sender.to_be_bytes(),
        recipient: balance(db, RECIPIENT).to_be_bytes(),
        beneficiary: balance(db, BENEFICIARY).to_be_bytes(),
        base_vault: balance(db, peer::BASE_VAULT).to_be_bytes(),
        l1_vault: balance(db, peer::L1_VAULT).to_be_bytes(),
        operator_vault: balance(db, peer::OPERATOR_VAULT).to_be_bytes(),
        storage: keccak256(storage).0,
        output: keccak256(res.output().map(|out| out.as_ref()).unwrap_or_default()).0,
        logs: hash_logs(res.logs()),
    }
}

fn measure(
    fixture: &Fixture,
    seed: Db,
    mut sample: impl FnMut(Db) -> (Digest, u128),
) -> Measurement {
    let mut elapsed = [0; SAMPLES];
    let mut reference = None;
    for i in 0..WARMUP + SAMPLES {
        let (digest, ns) = sample(seed.clone());
        if let Some(reference) = reference {
            assert_eq!(
                reference,
                digest,
                "{}: peer changed across samples",
                fixture.name()
            );
        } else {
            reference = Some(digest);
        }
        if i >= WARMUP {
            elapsed[i - WARMUP] = ns;
        }
    }
    elapsed.sort_unstable();
    Measurement {
        digest: reference.unwrap(),
        median_ns: (elapsed[SAMPLES / 2 - 1] + elapsed[SAMPLES / 2]) as f64 / 2.0,
    }
}

#[cfg(feature = "base")]
#[path = "op_peer.rs"]
mod peer;
#[cfg(not(feature = "base"))]
#[path = "revm_peer.rs"]
mod peer;

fn main() {
    let bridge = load_bridge();
    let mut rows = Vec::new();
    for i in 0.. {
        let Some(fixture) = (unsafe { (bridge.fixture)(i).as_ref() }) else {
            break;
        };
        let mut envelope = [0; 1024];
        let len = unsafe { (bridge.envelope)(i, envelope.as_mut_ptr(), envelope.len()) };
        assert!(len > 0, "{}: missing fee envelope", fixture.name());

        let guillotine: Vec<_> = PROFILES
            .iter()
            .map(|&(id, name)| {
                let mut result = Measurement::default();
                let rc = unsafe { (bridge.bench)(i, id, &mut result) };
                assert_eq!(rc, 0, "{} / {name}: bridge failed", fixture.name());
                result
            })
            .collect();
        let default_peer = peer::bench(fixture, &envelope[..len], false);
        let tuned_peer = peer::bench(fixture, &envelope[..len], true);
        let reference = guillotine[0].digest;
        for (result, name) in guillotine
            .iter()
            .zip(PROFILES.iter().map(|(_, name)| *name))
            .chain([(&default_peer, peer::DEFAULT), (&tuned_peer, peer::TUNED)])
        {
            assert_eq!(
                reference,
                result.digest,
                "{} / {name}: 0-tolerance parity mismatch",
                fixture.name()
            );
        }
        rows.push((fixture, guillotine, default_peer, tuned_peer));
    }
    assert!(!rows.is_empty(), "bridge exported no workloads");

    println!("# {} Cross-EVM Benchmark\n", peer::TITLE);
    println!(
        "**0-tolerance parity:** {0}/{0} workloads × 6/6 configurations (gas, wei, nonce, storage, output, logs)\n",
        rows.len()
    );
    print!("| Workload | Gas | Poster gas |");
    for (_, name) in PROFILES {
        print!(" {name} (ns) |");
    }
    println!(" {} (ns) | {} (ns) | Parity |", peer::DEFAULT, peer::TUNED);
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |");
    for (fixture, guillotine, default_peer, tuned_peer) in rows {
        print!(
            "| `{}` | {} | {} |",
            fixture.name(),
            default_peer.digest.gas,
            default_peer.digest.poster_gas
        );
        for result in guillotine {
            print!(" {:.0} |", result.median_ns);
        }
        println!(
            " {:.0} | {:.0} | exact |",
            default_peer.median_ns, tuned_peer.median_ns
        );
    }
}
