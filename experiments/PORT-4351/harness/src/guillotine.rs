//! Guillotine through `bridge/frontier_bridge.zig`.

use crate::engine::{Counters, Engine, Session};
use std::ffi::{CStr, CString, c_void};
use std::sync::Arc;
use std::time::Instant;
use suite_core::{ExecOutput, Workload, parse_bytes, parse_fixed, parse_u64};

#[repr(C)]
struct SlotIn {
    key: [u8; 32],
    value: [u8; 32],
}

#[repr(C)]
struct AccountIn {
    address: [u8; 20],
    balance: [u8; 32],
    nonce: u64,
    code: *const u8,
    code_len: usize,
    slots: *const SlotIn,
    slots_len: usize,
}

#[repr(C)]
struct JobIn {
    number: u64,
    timestamp: u64,
    block_gas: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [u8; 20],
    randao: [u8; 32],
    from: [u8; 20],
    to: [u8; 20],
    nonce: u64,
    gas: u64,
    gas_price: [u8; 32],
    value: [u8; 32],
    input: *const u8,
    input_len: usize,
    accounts: *const AccountIn,
    accounts_len: usize,
}

#[repr(C)]
struct Outcome {
    success: u8,
    gas_used: u64,
    output: *const u8,
    output_len: usize,
}

#[repr(C)]
#[derive(Default)]
struct CountersOut {
    compiles: u64,
    compile_failures: u64,
    native_frames: u64,
    interpreted_frames: u64,
    native_bytes: u64,
}

type Handle = *mut c_void;

pub struct Bridge {
    job: unsafe extern "C" fn(*const JobIn) -> Handle,
    rewind: unsafe extern "C" fn(Handle) -> i32,
    job_free: unsafe extern "C" fn(Handle),
    machine: unsafe extern "C" fn(u8, Handle, u8, u32) -> Handle,
    run: unsafe extern "C" fn(Handle, Handle, *mut Outcome) -> i32,
    threshold: unsafe extern "C" fn(Handle, u32) -> i32,
    counters: unsafe extern "C" fn(Handle, *mut CountersOut),
    machine_free: unsafe extern "C" fn(Handle),
}

impl Bridge {
    /// The library stays loaded until the process exits.
    pub fn load(path: &str) -> Result<Arc<Self>, String> {
        let file = CString::new(path).map_err(|e| e.to_string())?;
        // SAFETY: plain dlopen of a library whose symbols have the types above.
        unsafe {
            let lib = libc::dlopen(file.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if lib.is_null() {
                return Err(CStr::from_ptr(libc::dlerror()).to_string_lossy().into_owned());
            }
            macro_rules! symbol {
                ($name:literal) => {{
                    let at = libc::dlsym(lib, $name.as_ptr());
                    if at.is_null() {
                        return Err(format!("{path} has no {}", $name.to_string_lossy()));
                    }
                    std::mem::transmute(at)
                }};
            }
            Ok(Arc::new(Self {
                job: symbol!(c"jf_job"),
                rewind: symbol!(c"jf_rewind"),
                job_free: symbol!(c"jf_job_free"),
                machine: symbol!(c"jf_machine"),
                run: symbol!(c"jf_run"),
                threshold: symbol!(c"jf_threshold"),
                counters: symbol!(c"jf_counters"),
                machine_free: symbol!(c"jf_machine_free"),
            }))
        }
    }
}

pub struct Job {
    bridge: Arc<Bridge>,
    handle: Handle,
    fork: u8,
}

impl Job {
    pub fn new(bridge: &Arc<Bridge>, w: &Workload) -> Result<Self, String> {
        let fork = match w.hardfork.as_str() {
            "CANCUN" => 0,
            "OSAKA" => 1,
            other => return Err(format!("{}: no engine for {other}", w.name)),
        };
        let owned: Vec<(Vec<u8>, Vec<SlotIn>)> = w
            .accounts
            .iter()
            .map(|a| {
                let slots = a.storage.iter().map(|[k, v]| SlotIn { key: parse_fixed(k), value: parse_fixed(v) });
                (parse_bytes(&a.code), slots.collect())
            })
            .collect();
        let accounts: Vec<AccountIn> = w
            .accounts
            .iter()
            .zip(&owned)
            .map(|(a, (code, slots))| AccountIn {
                address: parse_fixed(&a.address),
                balance: parse_fixed(&a.balance),
                nonce: a.nonce,
                code: if code.is_empty() { std::ptr::null() } else { code.as_ptr() },
                code_len: code.len(),
                slots: slots.as_ptr(),
                slots_len: slots.len(),
            })
            .collect();
        let input = parse_bytes(&w.tx.input);
        let job = JobIn {
            number: parse_u64(&w.block.number),
            timestamp: parse_u64(&w.block.timestamp),
            block_gas: parse_u64(&w.block.gas_limit),
            base_fee: parse_u64(&w.block.basefee),
            chain_id: parse_u64(&w.block.chain_id),
            coinbase: parse_fixed(&w.block.coinbase),
            randao: parse_fixed(&w.block.prevrandao),
            from: parse_fixed(&w.tx.caller),
            to: parse_fixed(&w.tx.to),
            nonce: w.tx.nonce,
            gas: parse_u64(&w.tx.gas_limit),
            gas_price: parse_fixed(&w.tx.gas_price),
            value: parse_fixed(&w.tx.value),
            input: input.as_ptr(),
            input_len: input.len(),
            accounts: accounts.as_ptr(),
            accounts_len: accounts.len(),
        };
        // SAFETY: the bridge copies everything `job` points to before returning.
        let handle = unsafe { (bridge.job)(&job) };
        if handle.is_null() {
            return Err(format!("{}: the bridge refused the transaction", w.name));
        }
        Ok(Self { bridge: Arc::clone(bridge), handle, fork })
    }

    pub fn fork(&self) -> u8 {
        self.fork
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        // SAFETY: `handle` is live and used by nobody else.
        unsafe { (self.bridge.job_free)(self.handle) }
    }
}

#[derive(Clone, Copy)]
pub enum Admission {
    Interpreter,
    /// Compile a contract on its `n`th call.
    Calls(u32),
    EngineDefault,
}

pub struct Machine {
    bridge: Arc<Bridge>,
    handle: Handle,
}

impl Machine {
    pub fn new(job: &Job, admission: Admission) -> Result<Self, String> {
        let (kind, threshold) = match admission {
            Admission::Interpreter => (0, 0),
            Admission::Calls(n) => (1, n),
            Admission::EngineDefault => (2, 0),
        };
        // SAFETY: `job` is live for the call; the machine keeps no reference to it.
        let handle = unsafe { (job.bridge.machine)(job.fork, job.handle, kind, threshold) };
        if handle.is_null() {
            return Err("the bridge could not start an engine".into());
        }
        Ok(Self { bridge: Arc::clone(&job.bridge), handle })
    }

    /// Restores the job's state, then times the transaction alone.
    pub fn run(&mut self, job: &Job) -> Result<(u64, ExecOutput), String> {
        let mut out = Outcome { success: 0, gas_used: 0, output: std::ptr::null(), output_len: 0 };
        // SAFETY: both handles are live; `out.output` points into the job until its next rewind.
        unsafe {
            if (self.bridge.rewind)(job.handle) != 0 {
                return Err("could not restore the state".into());
            }
            let start = Instant::now();
            let failed = std::hint::black_box((self.bridge.run)(self.handle, job.handle, &mut out));
            let ns = start.elapsed().as_nanos() as u64;
            if failed != 0 {
                return Err("the engine failed to run the transaction".into());
            }
            let output = if out.output_len == 0 { vec![] } else { std::slice::from_raw_parts(out.output, out.output_len).to_vec() };
            Ok((ns, ExecOutput::new(out.success != 0, out.gas_used, output, 0, 0)))
        }
    }

    pub fn set_threshold(&mut self, calls: u32) -> Result<(), String> {
        // SAFETY: live handle.
        let failed = unsafe { (self.bridge.threshold)(self.handle, calls) };
        if failed == 0 { Ok(()) } else { Err("this engine does not count calls".into()) }
    }

    pub fn counters(&self) -> Counters {
        let mut out = CountersOut::default();
        // SAFETY: live handle.
        unsafe { (self.bridge.counters)(self.handle, &mut out) };
        Counters {
            compiles: out.compiles,
            failures: out.compile_failures,
            native: out.native_frames,
            interpreted: out.interpreted_frames,
        }
    }
}

impl Drop for Machine {
    fn drop(&mut self) {
        // SAFETY: `handle` is live and used by nobody else.
        unsafe { (self.bridge.machine_free)(self.handle) }
    }
}

#[derive(Clone)]
pub struct Guillotine {
    pub name: &'static str,
    pub bridge: Arc<Bridge>,
    pub admission: Admission,
}

struct GuillotineSession {
    machine: Machine,
    job: Job,
}

impl Engine for Guillotine {
    fn name(&self) -> &'static str {
        self.name
    }

    fn open(&self, w: &Workload) -> Result<(u64, Box<dyn Session>), String> {
        let job = Job::new(&self.bridge, w)?;
        let start = Instant::now();
        let machine = Machine::new(&job, self.admission)?;
        Ok((start.elapsed().as_nanos() as u64, Box::new(GuillotineSession { machine, job })))
    }
}

impl Session for GuillotineSession {
    fn run(&mut self) -> Result<(u64, ExecOutput), String> {
        self.machine.run(&self.job)
    }

    fn counters(&self) -> Counters {
        self.machine.counters()
    }
}
