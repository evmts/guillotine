//! Both engines behind one interface: run a scenario, return everything observable.

use crate::scenario::{SEQUENCER_VAULT, Scenario, Tx, compile, hex};
use libc::c_void;
use op_revm::{
    DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction,
    revm::{
        Context, ExecuteCommitEvm,
        bytecode::Bytecode,
        context::{
            BlockEnv, CfgEnv, TxEnv,
            transaction::{AccessList, AccessListItem},
        },
        context_interface::{JournalTr, result::ExecutionResult},
        database::CacheDB,
        database_interface::EmptyDB,
        primitives::{Address, B256, Bytes, KECCAK_EMPTY, TxKind, U256},
        state::AccountInfo,
    },
};
use std::{
    collections::BTreeMap,
    ffi::CString,
    hint::black_box,
    sync::atomic::{AtomicBool, Ordering},
    time::Instant,
};

type Word = [u8; 32];

pub type AcctFacts = (u64, U256, B256);

/// What a verifier can see after one transaction.
#[derive(Clone, Debug, PartialEq)]
pub struct Obs {
    /// 0 success, 1 revert, 2 halt, 3 rejected.
    pub status: u8,
    pub gas: u64,
    /// Return data; the rejection reason when `status` is 3 (never compared).
    pub output: Vec<u8>,
    pub logs: Vec<(Address, Vec<U256>, Vec<u8>)>,
    pub accounts: BTreeMap<Address, AcctFacts>,
    pub slots: BTreeMap<(Address, U256), U256>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Divergence {
    pub tx: usize,
    /// The first differing field; reduction must preserve it.
    pub field: &'static str,
    pub detail: String,
}

pub fn status_name(s: u8) -> &'static str {
    ["success", "revert", "halt", "rejected"][s as usize]
}

/// First difference between Guillotine (`g`) and op-revm (`r`).
pub fn diff(g: &[Obs], r: &[Obs]) -> Option<Divergence> {
    for (tx, (a, b)) in g.iter().zip(r).enumerate() {
        let hit = |field, detail| Some(Divergence { tx, field, detail });
        if a.status != b.status {
            let why = |o: &Obs| if o.status == 3 { format!(" ({})", String::from_utf8_lossy(&o.output)) } else { String::new() };
            return hit("status", format!("guillotine {}{}, op-revm {}{}", status_name(a.status), why(a), status_name(b.status), why(b)));
        }
        if a.gas != b.gas {
            return hit("gas", format!("guillotine {}, op-revm {}", a.gas, b.gas));
        }
        if a.status != 3 && a.output != b.output {
            return hit("output", format!("guillotine {}, op-revm {}", hex(&a.output), hex(&b.output)));
        }
        if a.logs != b.logs {
            return hit("logs", format!("guillotine {:?}, op-revm {:?}", a.logs, b.logs));
        }
        let empty = (0, U256::ZERO, KECCAK_EMPTY);
        for addr in a.accounts.keys().chain(b.accounts.keys()) {
            let (x, y) = (a.accounts.get(addr).unwrap_or(&empty), b.accounts.get(addr).unwrap_or(&empty));
            if x.1 != y.1 {
                return hit("balance", format!("{addr}: guillotine {} wei, op-revm {} wei", x.1, y.1));
            }
            if x.0 != y.0 {
                return hit("nonce", format!("{addr}: guillotine {}, op-revm {}", x.0, y.0));
            }
            if x.2 != y.2 {
                return hit("code", format!("{addr}: guillotine {}, op-revm {}", x.2, y.2));
            }
        }
        for key in a.slots.keys().chain(b.slots.keys()) {
            let (x, y) = (a.slots.get(key).copied().unwrap_or_default(), b.slots.get(key).copied().unwrap_or_default());
            if x != y {
                return hit("storage", format!("{}[{:#x}]: guillotine {x:#x}, op-revm {y:#x}", key.0, key.1));
            }
        }
    }
    (g.len() != r.len()).then(|| Divergence { tx: g.len().min(r.len()), field: "length", detail: "transaction count".into() })
}

// ---- Guillotine, through gx_bridge.zig ----

#[repr(C)]
struct CSlot {
    slot: Word,
    value: Word,
}
#[repr(C)]
struct CAcct {
    addr: [u8; 20],
    nonce: u64,
    balance: Word,
    code_ptr: *const u8,
    code_len: usize,
    slots_ptr: *const CSlot,
    slots_len: usize,
}
#[repr(C)]
struct CAccess {
    addr: [u8; 20],
    keys_ptr: *const Word,
    keys_len: usize,
}
#[repr(C)]
struct CTx {
    kind: u8,
    is_create: u8,
    sender: [u8; 20],
    to: [u8; 20],
    gas_limit: u64,
    nonce: u64,
    max_fee: u64,
    max_priority_fee: u64,
    value: Word,
    mint: Word,
    input_ptr: *const u8,
    input_len: usize,
    envelope_ptr: *const u8,
    envelope_len: usize,
    access_ptr: *const CAccess,
    access_len: usize,
}
#[repr(C)]
struct CScenario {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    accts_ptr: *const CAcct,
    accts_len: usize,
    txs_ptr: *const CTx,
    txs_len: usize,
}

/// A `CScenario` with everything it points at. Boxed parts never move.
struct Packed {
    raw: CScenario,
    _accts: Vec<CAcct>,
    _txs: Vec<CTx>,
    _slots: Vec<Vec<CSlot>>,
    _bytes: Vec<Vec<u8>>,
    _access: Vec<(Vec<CAccess>, Vec<Vec<Word>>)>,
}

fn pack(sc: &Scenario) -> Packed {
    let w = |v: U256| v.to_be_bytes::<32>();
    let (mut slots, mut blobs, mut lists) = (Vec::new(), Vec::new(), Vec::new());
    let mut accts = Vec::new();
    for a in &sc.accts {
        let code = compile(&a.code);
        let s: Vec<CSlot> = a.slots.iter().map(|(k, v)| CSlot { slot: w(*k), value: w(*v) }).collect();
        accts.push(CAcct {
            addr: a.addr.0.0,
            nonce: a.nonce,
            balance: w(a.balance),
            code_ptr: code.as_ptr(),
            code_len: code.len(),
            slots_ptr: s.as_ptr(),
            slots_len: s.len(),
        });
        blobs.push(code);
        slots.push(s);
    }
    let mut txs = Vec::new();
    for t in &sc.txs {
        let env = t.envelope();
        let keys: Vec<Vec<Word>> = t.access.iter().map(|(_, ks)| ks.iter().map(|k| w(*k)).collect()).collect();
        let list: Vec<CAccess> = t
            .access
            .iter()
            .zip(&keys)
            .map(|((a, _), k)| CAccess { addr: a.0.0, keys_ptr: k.as_ptr(), keys_len: k.len() })
            .collect();
        let input = t.input.clone();
        txs.push(CTx {
            kind: t.kind,
            is_create: u8::from(t.to.is_none()),
            sender: t.from.0.0,
            to: t.to.unwrap_or_default().0.0,
            gas_limit: t.gas,
            nonce: t.nonce,
            max_fee: t.max_fee,
            max_priority_fee: t.tip,
            value: w(t.value),
            mint: w(U256::from(t.mint)),
            input_ptr: input.as_ptr(),
            input_len: input.len(),
            envelope_ptr: env.as_ptr(),
            envelope_len: env.len(),
            access_ptr: list.as_ptr(),
            access_len: list.len(),
        });
        blobs.push(input);
        blobs.push(env);
        lists.push((list, keys));
    }
    let raw = CScenario {
        number: sc.number,
        timestamp: sc.timestamp,
        gas_limit: sc.gas_limit,
        base_fee: sc.base_fee,
        accts_ptr: accts.as_ptr(),
        accts_len: accts.len(),
        txs_ptr: txs.as_ptr(),
        txs_len: txs.len(),
    };
    Packed { raw, _accts: accts, _txs: txs, _slots: slots, _bytes: blobs, _access: lists }
}

pub struct Guillotine {
    pub handle: *mut c_void,
    pub profiles: Vec<String>,
    observe: unsafe extern "C" fn(usize, *const CScenario, *mut usize) -> *mut u8,
    free: unsafe extern "C" fn(*mut u8, usize),
    open: unsafe extern "C" fn(usize, *const CScenario) -> *mut c_void,
    sample: unsafe extern "C" fn(usize, *mut c_void) -> u64,
    close: unsafe extern "C" fn(usize, *mut c_void),
}

struct Cursor<'a>(&'a [u8]);
impl Cursor<'_> {
    fn take(&mut self, n: usize) -> &[u8] {
        let (a, b) = self.0.split_at(n);
        self.0 = b;
        a
    }
    fn u32(&mut self) -> usize {
        u32::from_be_bytes(self.take(4).try_into().unwrap()) as usize
    }
    fn u64(&mut self) -> u64 {
        u64::from_be_bytes(self.take(8).try_into().unwrap())
    }
    fn word(&mut self) -> U256 {
        U256::from_be_slice(self.take(32))
    }
    fn blob(&mut self) -> Vec<u8> {
        let n = self.u32();
        self.take(n).to_vec()
    }
    fn addr(&mut self) -> Address {
        Address::from_slice(self.take(20))
    }
}

pub fn symbol(handle: *mut c_void, name: &str) -> Result<*mut c_void, String> {
    let c = CString::new(name).expect("no NUL in symbol names");
    let p = unsafe { libc::dlsym(handle, c.as_ptr()) };
    if p.is_null() { Err(format!("the library has no symbol {name}; build it with prepare.py")) } else { Ok(p) }
}

impl Guillotine {
    pub fn load(path: &str) -> Result<Self, String> {
        let c = CString::new(path).map_err(|e| e.to_string())?;
        unsafe {
            let handle = libc::dlopen(c.as_ptr(), libc::RTLD_NOW);
            if handle.is_null() {
                let why = std::ffi::CStr::from_ptr(libc::dlerror()).to_string_lossy();
                return Err(format!("cannot load {path}: {why}"));
            }
            let count: extern "C" fn() -> usize = std::mem::transmute(symbol(handle, "gwc_profile_count")?);
            let slug: extern "C" fn(usize, *mut *const u8) -> usize = std::mem::transmute(symbol(handle, "gwc_profile_slug")?);
            let profiles = (0..count())
                .map(|i| {
                    let mut p = std::ptr::null();
                    let n = slug(i, &mut p);
                    String::from_utf8_lossy(std::slice::from_raw_parts(p, n)).into_owned()
                })
                .collect();
            Ok(Self {
                handle,
                profiles,
                observe: std::mem::transmute(symbol(handle, "gx_observe")?),
                free: std::mem::transmute(symbol(handle, "gx_free")?),
                open: std::mem::transmute(symbol(handle, "gx_open")?),
                sample: std::mem::transmute(symbol(handle, "gx_sample")?),
                close: std::mem::transmute(symbol(handle, "gx_close")?),
            })
        }
    }

    pub fn observe(&self, profile: usize, sc: &Scenario) -> Result<Vec<Obs>, String> {
        let p = pack(sc);
        let mut len = 0;
        let buf = unsafe { (self.observe)(profile, &p.raw, &mut len) };
        if buf.is_null() {
            return Err("Guillotine reported an infrastructure error".into());
        }
        let mut c = Cursor(unsafe { std::slice::from_raw_parts(buf, len) });
        let mut out = Vec::new();
        while !c.0.is_empty() {
            let status = c.take(1)[0];
            let gas = c.u64();
            let output = c.blob();
            let logs = (0..c.u32())
                .map(|_| {
                    let addr = c.addr();
                    let topics = (0..c.take(1)[0]).map(|_| c.word()).collect();
                    (addr, topics, c.blob())
                })
                .collect();
            let mut accounts = BTreeMap::new();
            for _ in 0..c.u32() {
                let addr = c.addr();
                let facts = (c.u64(), c.word(), B256::from_slice(c.take(32)));
                if facts != (0, U256::ZERO, KECCAK_EMPTY) {
                    accounts.insert(addr, facts);
                }
            }
            let slots = (0..c.u32()).map(|_| ((c.addr(), c.word()), c.word())).collect();
            out.push(Obs { status, gas, output, logs, accounts, slots });
        }
        unsafe { (self.free)(buf, len) };
        Ok(out)
    }
}

/// A block kept loaded in a Guillotine host for repeated timed passes.
pub struct GTimer<'a> {
    g: &'a Guillotine,
    profile: usize,
    handle: *mut c_void,
    _packed: Packed,
}

impl<'a> GTimer<'a> {
    pub fn new(g: &'a Guillotine, profile: usize, sc: &Scenario) -> Result<Self, String> {
        let packed = pack(sc);
        let handle = unsafe { (g.open)(profile, &packed.raw) };
        if handle.is_null() { Err("cannot open a timing session".into()) } else { Ok(Self { g, profile, handle, _packed: packed }) }
    }
    pub fn sample(&self) -> f64 {
        let ns = unsafe { (self.g.sample)(self.profile, self.handle) };
        assert_ne!(ns, u64::MAX, "Guillotine timing pass failed");
        ns as f64
    }
}

impl Drop for GTimer<'_> {
    fn drop(&mut self) {
        unsafe { (self.g.close)(self.profile, self.handle) }
    }
}

// ---- op-revm ----

/// Leave op-revm exactly as it behaves when a caller reuses one EVM after a rejection.
pub static RAW_REFERENCE: AtomicBool = AtomicBool::new(false);

/// revm's own `Handler::catch_error` calls `discard_tx` for a rejected transaction.
/// op-revm 20.0.0 overrides that function without the call, so accounts the rejected
/// transaction loaded stay warm and the next transaction is undercharged (2,600 gas for
/// one address). A rejected transaction must leave no trace, so do it here.
fn discard(journal: &mut impl JournalTr) {
    if !RAW_REFERENCE.load(Ordering::Relaxed) {
        journal.discard_tx();
    }
}

fn build_db(sc: &Scenario) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::<EmptyDB>::default();
    for a in &sc.accts {
        let mut info = AccountInfo { nonce: a.nonce, balance: a.balance, ..AccountInfo::default() };
        if !a.code.is_empty() {
            let code = Bytecode::new_raw(Bytes::from(compile(&a.code)));
            info.code_hash = code.hash_slow();
            info.code = Some(code);
        }
        db.insert_account_info(a.addr, info);
        for (k, v) in &a.slots {
            db.insert_account_storage(a.addr, *k, *v).expect("EmptyDB is infallible");
        }
    }
    db
}

fn op_tx(t: &Tx) -> OpTransaction<TxEnv> {
    let mut b = TxEnv::builder()
        .caller(t.from)
        .kind(t.to.map_or(TxKind::Create, TxKind::Call))
        .value(t.value)
        .data(Bytes::from(t.input.clone()))
        .gas_limit(t.gas)
        .nonce(t.nonce)
        .tx_type(Some(t.kind));
    let env = Bytes::from(t.envelope());
    if t.kind == 0x7E {
        return OpTransaction::builder()
            .base(b.gas_price(0))
            .enveloped_tx(Some(env))
            .source_hash(B256::from([0x11u8; 32]))
            .mint(t.mint)
            .build_fill();
    }
    b = b.gas_price(u128::from(t.max_fee)).chain_id(Some(480));
    if t.kind == 2 {
        b = b.gas_priority_fee(Some(u128::from(t.tip)));
    }
    if t.kind != 0 {
        let items = t.access.iter().map(|(a, ks)| AccessListItem {
            address: *a,
            storage_keys: ks.iter().map(|k| B256::from(k.to_be_bytes::<32>())).collect(),
        });
        b = b.access_list(AccessList(items.collect()));
    }
    let mut tx = OpTransaction::builder().base(b).build_fill();
    tx.enveloped_tx = Some(env);
    tx
}

macro_rules! op_evm {
    ($sc:expr, $db:expr) => {{
        let mut cfg = CfgEnv::new_with_spec(OpSpecId::JOVIAN);
        cfg.chain_id = 480;
        let block = BlockEnv {
            number: U256::from($sc.number),
            beneficiary: SEQUENCER_VAULT,
            timestamp: U256::from($sc.timestamp),
            gas_limit: $sc.gas_limit,
            basefee: $sc.base_fee,
            difficulty: U256::ZERO,
            prevrandao: Some(B256::ZERO),
            ..BlockEnv::default()
        };
        Context::op().with_db($db).with_cfg(cfg).with_block(block).with_chain(L1BlockInfo::default()).build_op()
    }};
}

/// L1 data fee plus operator fee charged up front, from op-revm itself.
pub fn upfront_extra(sc: &Scenario, tx: &Tx) -> U256 {
    let mut db = build_db(sc);
    let mut info = L1BlockInfo::try_fetch(&mut db, U256::from(sc.number), OpSpecId::JOVIAN).expect("EmptyDB is infallible");
    info.tx_cost(&tx.envelope(), U256::from(tx.gas), OpSpecId::JOVIAN)
}

pub fn op_observe(sc: &Scenario) -> Vec<Obs> {
    let mut evm = op_evm!(sc, build_db(sc));
    let mut out = Vec::new();
    for t in &sc.txs {
        let (status, gas, output, logs) = match evm.transact_commit(op_tx(t)) {
            Ok(ExecutionResult::Success { gas, logs, output, .. }) => (0, gas.tx_gas_used(), output.into_data().to_vec(), logs),
            Ok(ExecutionResult::Revert { gas, output, .. }) => (1, gas.tx_gas_used(), output.to_vec(), vec![]),
            Ok(ExecutionResult::Halt { gas, .. }) => (2, gas.tx_gas_used(), vec![], vec![]),
            Err(e) => {
                discard(&mut evm.0.ctx.journaled_state);
                (3, 0, format!("{e:?}").into_bytes(), vec![])
            }
        };
        let logs = logs
            .iter()
            .map(|l| (l.address, l.topics().iter().map(|t| U256::from_be_bytes(t.0)).collect(), l.data.data.to_vec()))
            .collect();
        let (mut accounts, mut slots) = (BTreeMap::new(), BTreeMap::new());
        for (addr, a) in &evm.0.ctx.journaled_state.database.cache.accounts {
            let facts = (a.info.nonce, a.info.balance, a.info.code_hash);
            if facts != (0, U256::ZERO, KECCAK_EMPTY) {
                accounts.insert(*addr, facts);
            }
            slots.extend(a.storage.iter().filter(|(_, v)| !v.is_zero()).map(|(k, v)| ((*addr, *k), *v)));
        }
        out.push(Obs { status, gas, output, logs, accounts, slots });
    }
    out
}

/// The same block for op-revm: state analyzed once, cloned outside the timer.
pub struct RTimer {
    sc: Scenario,
    db: CacheDB<EmptyDB>,
    txs: Vec<OpTransaction<TxEnv>>,
}

impl RTimer {
    pub fn new(sc: &Scenario) -> Self {
        Self { sc: sc.clone(), db: build_db(sc), txs: sc.txs.iter().map(op_tx).collect() }
    }
    pub fn sample(&self) -> f64 {
        let mut evm = op_evm!(self.sc, self.db.clone());
        let txs = self.txs.clone();
        let t0 = Instant::now();
        for tx in txs {
            if black_box(evm.transact_commit(tx)).is_err() {
                discard(&mut evm.0.ctx.journaled_state);
            }
        }
        t0.elapsed().as_nanos() as f64
    }
}
