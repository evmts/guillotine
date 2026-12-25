//! C interface of `backend.vibe` for the native target.
//!
//! There is no algorithm here. Keccak-256 is the CRYPTOGAMS assembly in `keccak-asm`,
//! the crate and version that Guillotine uses. Every precompile operation comes from
//! `revm-precompile`, the precompiles of the revm client library, which wraps
//! secp256k1, arkworks, blst, c-kzg, p256 and aurora-engine-modexp. Gas, length rules and padding are decided in VibeLang
//! (`precompiles.vibe`) before a call, so the gas limit passed on is unlimited.
//!
//! The rest is what the command line entry needs from the process.

use revm_precompile::{Precompiles, u64_to_address};
use keccak_asm::Keccak256;
use std::cell::RefCell;
use std::io::Write;
use std::sync::OnceLock;
use std::time::Instant;

/// The slice at `p`, which is empty when `n` is 0 whatever `p` is.
///
/// # Safety
/// `p` must point to `n` readable bytes.
unsafe fn bytes<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if n == 0 { &[] } else { unsafe { std::slice::from_raw_parts(p, n) } }
}

/// # Safety
/// `p` must point to `n` writable bytes that nothing else uses during the call.
unsafe fn bytes_mut<'a>(p: *mut u8, n: usize) -> &'a mut [u8] {
    if n == 0 { &mut [] } else { unsafe { std::slice::from_raw_parts_mut(p, n) } }
}

/// # Safety
/// Both pointers must be valid for their lengths; `out` holds 32 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_keccak(p: *const u8, n: usize, out: *mut u8, out_n: usize) {
    let digest = Keccak256::digest(unsafe { bytes(p, n) });
    let out = unsafe { bytes_mut(out, out_n) };
    out[..32].copy_from_slice(&digest);
}

/// Runs precompile `op` and returns the length of its answer, or -1 when the
/// library refuses the input. An answer that does not fit is a bug and aborts.
///
/// # Safety
/// Both pointers must be valid for their lengths and must not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_library(op: u32, p: *const u8, n: usize, out: *mut u8, out_n: usize) -> i32 {
    // MODEXP of Berlin: Osaka's caps its operands, which VibeLang has done by then.
    let set = if op == 5 { Precompiles::berlin() } else { Precompiles::osaka() };
    let precompile = set.get(&u64_to_address(u64::from(op))).expect("a precompile number");
    let Ok(result) = precompile.execute(unsafe { bytes(p, n) }, u64::MAX, 0) else { return -1 };
    if !result.is_success() {
        // The signature check answers; only the point evaluation refuses a bad proof.
        return -1;
    }
    // The checks answer with one byte or none, not with the precompile's output.
    let answer: &[u8] = match op {
        0x0a => &[1],
        0x100 if result.bytes.is_empty() => &[],
        0x100 => &[1],
        _ => &result.bytes,
    };
    let out = unsafe { bytes_mut(out, out_n) };
    out[..answer.len()].copy_from_slice(answer);
    i32::try_from(answer.len()).expect("an answer below 2 GiB")
}

thread_local! {
    static OPENED: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

/// # Safety
/// `out` must be valid for `out_n` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_argument(i: u32, out: *mut u8, out_n: usize) -> i32 {
    let Some(text) = std::env::args_os().nth(i as usize + 1) else { return -1 };
    let text = text.as_encoded_bytes();
    if text.len() > out_n {
        return -1;
    }
    let out = unsafe { bytes_mut(out, out_n) };
    out[..text.len()].copy_from_slice(text);
    text.len() as i32
}

/// # Safety
/// `p` must be valid for `n` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_open(p: *const u8, n: usize) -> i32 {
    let path = String::from_utf8_lossy(unsafe { bytes(p, n) }).into_owned();
    let data = match std::fs::read(&path) {
        Ok(data) => data,
        Err(e) => {
            eprintln!("{path}: {e}");
            return -1;
        }
    };
    let Ok(size) = i32::try_from(data.len()) else {
        eprintln!("{path}: larger than 2 GiB");
        return -1;
    };
    OPENED.with_borrow_mut(|o| *o = data);
    size
}

/// # Safety
/// `out` must be valid for `out_n` bytes, the size `gv_open` returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_read(out: *mut u8, out_n: usize) {
    OPENED.with_borrow(|o| unsafe { bytes_mut(out, out_n) }.copy_from_slice(o));
}

/// # Safety
/// `p` must be valid for `n` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gv_write(fd: i32, p: *const u8, n: usize) {
    let data = unsafe { bytes(p, n) };
    let result = if fd == 2 {
        std::io::stderr().write_all(data)
    } else {
        let mut o = std::io::stdout();
        o.write_all(data).and_then(|()| o.flush())
    };
    if let Err(e) = result {
        eprintln!("cannot write: {e}");
        std::process::exit(1);
    }
}

/// Nanoseconds since the first call.
#[unsafe(no_mangle)]
pub extern "C" fn gv_clock() -> f64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_nanos() as f64
}

#[unsafe(no_mangle)]
pub extern "C" fn gv_exit(code: i32) {
    std::process::exit(code)
}
