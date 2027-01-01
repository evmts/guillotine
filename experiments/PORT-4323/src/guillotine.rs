//! Optional third opinion: Guillotine's own settlement code, loaded from the library
//! that `guillotine/fee_bridge.zig` builds.
use crate::reference::Case;
use crate::surface::{FeeState, Reject, Split};
use op_revm::revm::primitives::U256;
use std::ffi::{CStr, CString, c_int, c_void};

#[repr(C)]
#[derive(Default)]
struct Raw([[u8; 32]; 5]);

type Settle =
    unsafe extern "C" fn(*const FeeState, *const u8, usize, u64, u64, u64, u64, *mut Raw) -> c_int;

pub struct Guillotine(Settle);

/// Resolves one symbol from a shared library that stays loaded for the process lifetime.
pub fn symbol(path: &str, name: &CStr) -> Result<*mut c_void, String> {
    let file = CString::new(path).map_err(|e| e.to_string())?;
    // SAFETY: both strings are NUL-terminated; handles are checked before use.
    unsafe {
        let handle = libc::dlopen(file.as_ptr(), libc::RTLD_NOW);
        if handle.is_null() {
            return Err(CStr::from_ptr(libc::dlerror()).to_string_lossy().into());
        }
        let found = libc::dlsym(handle, name.as_ptr());
        if found.is_null() {
            return Err(format!("{path}: missing {name:?}"));
        }
        Ok(found)
    }
}

impl Guillotine {
    /// `Ok(None)` when `GUILLOTINE_FEE_LIB` is unset. A set but broken path is an error.
    pub fn from_env() -> Result<Option<Self>, String> {
        let Ok(path) = std::env::var("GUILLOTINE_FEE_LIB") else {
            return Ok(None);
        };
        let found = symbol(&path, c"gfee_settle")?;
        // SAFETY: the signature matches `gfee_settle` in guillotine/fee_bridge.zig.
        Ok(Some(Self(unsafe {
            std::mem::transmute::<*mut c_void, Settle>(found)
        })))
    }

    pub fn cost(&self, case: &Case, gas_used: u64, state: &FeeState) -> Result<Split, Reject> {
        if case.max_fee < state.base_fee {
            return Err(Reject::BaseFeeAboveCap);
        }
        let mut raw = Raw::default();
        // SAFETY: pointers are valid for the call and `Raw` has the layout of `Split` in Zig.
        let status = unsafe {
            (self.0)(
                state,
                case.envelope.as_ptr(),
                case.envelope.len(),
                case.gas_limit,
                gas_used,
                case.max_fee,
                case.tip,
                &mut raw,
            )
        };
        if status != 0 {
            return Err(Reject::Overflow);
        }
        let [upfront, priority, base, l1, operator] = raw.0.map(U256::from_be_bytes);
        let gas = U256::from(case.gas_limit) * U256::from(case.max_fee);
        if upfront + gas + U256::from(case.value) > U256::from(case.balance) {
            return Err(Reject::Unaffordable);
        }
        let narrow = |n: U256| u128::try_from(n).map_err(|_| Reject::Overflow);
        Ok(Split {
            priority: narrow(priority)?,
            base: narrow(base)?,
            l1: narrow(l1)?,
            operator: narrow(operator)?,
        })
    }
}
