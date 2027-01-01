//! Guillotine through `bridge/first_seen.zig`: one engine that stays alive for the
//! whole run, so its dispatch cache behaves as it does in a node or a simulator.
use crate::{
    case::{Case, Fork},
    engine::{Engine, Outcome},
};
use rustc_hash::FxHashMap;
use std::{
    ffi::{CStr, CString, c_void},
    hint::black_box,
    path::Path,
    ptr,
    rc::Rc,
    time::Instant,
};

#[repr(C)]
struct RawAccount {
    address: [u8; 20],
    balance: [u8; 32],
    nonce: u64,
    code: *const u8,
    code_len: usize,
    slots: *const ([u8; 32], [u8; 32]),
    slots_len: usize,
}

#[repr(C)]
struct RawCase {
    number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [u8; 20],
    prevrandao: [u8; 32],
    accounts: *const RawAccount,
    accounts_len: usize,
    from: [u8; 20],
    to: [u8; 20],
    nonce: u64,
    gas_limit: u64,
    gas_price: [u8; 32],
    value: [u8; 32],
    input: *const u8,
    input_len: usize,
}

#[repr(C)]
struct RawOutcome {
    success: u8,
    gas_used: u64,
    output: *const u8,
    output_len: usize,
}

type Handle = *mut c_void;

pub struct Library {
    open: unsafe extern "C" fn(u8, u8) -> Handle,
    load: unsafe extern "C" fn(Handle, *const RawCase) -> i32,
    reset: unsafe extern "C" fn(Handle) -> i32,
    call: unsafe extern "C" fn(Handle, *mut RawOutcome) -> i32,
    close: unsafe extern "C" fn(Handle),
}

impl Library {
    /// Loads the bridge. It stays mapped until the process exits.
    pub fn open(path: &Path) -> Result<Rc<Self>, String> {
        let name = CString::new(path.to_string_lossy().as_bytes()).map_err(|e| e.to_string())?;
        // SAFETY: `name` is a NUL-terminated path; the symbols have the signatures
        // declared in bridge/first_seen.zig.
        unsafe {
            let library = libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if library.is_null() {
                return Err(CStr::from_ptr(libc::dlerror())
                    .to_string_lossy()
                    .into_owned());
            }
            let find = |symbol: &CStr| {
                let found = libc::dlsym(library, symbol.as_ptr());
                if found.is_null() {
                    Err(format!("bridge has no {symbol:?}"))
                } else {
                    Ok(found)
                }
            };
            Ok(Rc::new(Self {
                open: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(u8, u8) -> Handle>(
                    find(c"fs_open")?,
                ),
                load: std::mem::transmute::<
                    *mut c_void,
                    unsafe extern "C" fn(Handle, *const RawCase) -> i32,
                >(find(c"fs_load")?),
                reset: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(Handle) -> i32>(
                    find(c"fs_reset")?,
                ),
                call: std::mem::transmute::<
                    *mut c_void,
                    unsafe extern "C" fn(Handle, *mut RawOutcome) -> i32,
                >(find(c"fs_call")?),
                close: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(Handle)>(find(
                    c"fs_close",
                )?),
            }))
        }
    }
}

#[derive(Clone, Copy)]
pub enum Tiering {
    /// The engine's default: interpret first, build the schedule block by block.
    Adaptive,
    /// Build the whole contract's schedule on first sight (the suite's T1 rows).
    Eager,
}

struct Open {
    library: Rc<Library>,
    handle: Handle,
}

impl Drop for Open {
    fn drop(&mut self) {
        // SAFETY: `handle` came from `fs_open` and is closed once.
        unsafe { (self.library.close)(self.handle) }
    }
}

/// One Zig engine per fork, because the fork is fixed when the engine is compiled.
pub struct Guillotine {
    tiering: Tiering,
    cancun: Open,
    osaka: Open,
    cases: FxHashMap<usize, Case>,
    /// Which contract each of the two engines currently holds.
    active: [Option<usize>; 2],
}

impl Guillotine {
    pub fn new(library: &Rc<Library>, tiering: Tiering) -> Result<Self, String> {
        let mode = match tiering {
            Tiering::Adaptive => 0,
            Tiering::Eager => 1,
        };
        let open = |fork: u8| {
            // SAFETY: plain values; a null handle is checked below.
            let handle = unsafe { (library.open)(fork, mode) };
            if handle.is_null() {
                Err("fs_open failed".to_string())
            } else {
                Ok(Open {
                    library: Rc::clone(library),
                    handle,
                })
            }
        };
        Ok(Self {
            tiering,
            cancun: open(0)?,
            osaka: open(1)?,
            cases: FxHashMap::default(),
            active: [None; 2],
        })
    }
}

fn install(open: &Open, case: &Case) -> Result<(), String> {
    let accounts: Vec<RawAccount> = case
        .accounts
        .iter()
        .map(|a| RawAccount {
            address: a.address,
            balance: a.balance,
            nonce: a.nonce,
            code: a.code.as_ptr(),
            code_len: a.code.len(),
            slots: a.slots.as_ptr(),
            slots_len: a.slots.len(),
        })
        .collect();
    let mut gas_price = [0u8; 32];
    gas_price[16..].copy_from_slice(&case.gas_price.to_be_bytes());
    let raw = RawCase {
        number: case.number,
        timestamp: case.timestamp,
        block_gas_limit: case.block_gas_limit,
        base_fee: case.base_fee,
        chain_id: case.chain_id,
        coinbase: case.coinbase,
        prevrandao: case.prevrandao,
        accounts: accounts.as_ptr(),
        accounts_len: accounts.len(),
        from: case.from,
        to: case.to,
        nonce: case.nonce,
        gas_limit: case.gas_limit,
        gas_price,
        value: case.value,
        input: case.input.as_ptr(),
        input_len: case.input.len(),
    };
    // SAFETY: every pointer in `raw` outlives the call, and `fs_load` copies them.
    match unsafe { (open.library.load)(open.handle, &raw) } {
        0 => Ok(()),
        code => Err(format!("fs_load returned {code} for {}", case.name)),
    }
}

impl Engine for Guillotine {
    fn name(&self) -> &'static str {
        match self.tiering {
            Tiering::Adaptive => "guillotine-adaptive",
            Tiering::Eager => "guillotine-eager",
        }
    }

    /// Guillotine stores raw bytes and analyses them inside the call, so there is no
    /// separate code object to time here.
    fn load(&mut self, id: usize, case: &Case) -> Result<u64, String> {
        self.cases.insert(id, case.clone());
        for active in &mut self.active {
            if *active == Some(id) {
                *active = None;
            }
        }
        Ok(0)
    }

    fn call(&mut self, id: usize) -> Result<(u64, Outcome), String> {
        let case = self
            .cases
            .get(&id)
            .ok_or_else(|| format!("contract {id} was never loaded"))?;
        let (open, active) = match case.fork {
            Fork::Cancun => (&self.cancun, &mut self.active[0]),
            Fork::Osaka => (&self.osaka, &mut self.active[1]),
        };
        if *active != Some(id) {
            install(open, case)?;
            *active = Some(id);
        }
        // SAFETY: the handle is open and holds a loaded case; `raw` is written by the
        // bridge and its output stays valid until the next reset, load or close.
        unsafe {
            let code = (open.library.reset)(open.handle);
            if code != 0 {
                return Err(format!("fs_reset returned {code}"));
            }
            let mut raw = RawOutcome {
                success: 0,
                gas_used: 0,
                output: ptr::null(),
                output_len: 0,
            };
            let start = Instant::now();
            let code = black_box((open.library.call)(open.handle, &mut raw));
            let spent = start.elapsed().as_nanos() as u64;
            if code != 0 {
                return Err(format!("fs_call returned {code} on {}", case.name));
            }
            let output = if raw.output_len == 0 {
                Vec::new()
            } else {
                std::slice::from_raw_parts(raw.output, raw.output_len).to_vec()
            };
            Ok((
                spent,
                Outcome {
                    success: raw.success != 0,
                    gas: raw.gas_used,
                    output,
                },
            ))
        }
    }

    fn forget(&mut self, id: usize) {
        self.cases.remove(&id);
        for active in &mut self.active {
            if *active == Some(id) {
                *active = None;
            }
        }
    }
}
