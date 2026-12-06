// Require at least one Keccak backend so `--no-default-features` cannot silently
// succeed with uninitialized output, and prefer `asm` over `portable` if both
// features are enabled (`--all-features`).
#[cfg(not(any(feature = "asm", feature = "portable")))]
compile_error!("keccak_wrapper requires either feature \"asm\" or feature \"portable\"");

// Use assembly-optimized version for native targets, portable for WASM
#[cfg(feature = "asm")]
use keccak_asm::{Digest, Keccak256};

#[cfg(all(feature = "portable", not(feature = "asm")))]
use tiny_keccak::{Hasher, Keccak};

fn hash_keccak256(input: &[u8]) -> [u8; 32] {
    #[cfg(feature = "asm")]
    {
        let mut hasher = Keccak256::new();
        hasher.update(input);
        let result = hasher.finalize();
        let mut out = [0u8; 32];
        out.copy_from_slice(&result);
        out
    }

    #[cfg(all(feature = "portable", not(feature = "asm")))]
    {
        let mut hasher = Keccak::v256();
        hasher.update(input);
        let mut out = [0u8; 32];
        hasher.finalize(&mut out);
        out
    }
}

/// Result codes for Keccak operations
#[repr(C)]
pub enum KeccakResult {
    Success = 0,
    InvalidInput = 1,
    InvalidOutputSize = 2,
    ComputationFailed = 3,
}

/// Compute Keccak-256 hash of input data
///
/// # Safety
///
/// This function is safe to call from C/Zig as long as:
/// - `input` points to valid memory of at least `input_len` bytes
/// - `output` points to valid memory of at least `output_len` bytes
/// - `output_len` is at least 32 bytes
#[no_mangle]
pub unsafe extern "C" fn keccak256(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_len: usize,
) -> KeccakResult {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        #[cfg(test)]
        INJECT_PANIC.with(|flag| {
            if flag.replace(false) {
                panic!("injected FFI panic");
            }
        });

        if input.is_null() || output.is_null() {
            return KeccakResult::InvalidInput;
        }

        if input_len > isize::MAX as usize {
            return KeccakResult::InvalidInput;
        }

        if output_len < 32 {
            return KeccakResult::InvalidOutputSize;
        }

        // Hash into a stack digest before writing `output` so overlapping or
        // in-place `input`/`output` buffers never create aliasing `&`/`&mut` slices.
        let digest = {
            let input_slice = std::slice::from_raw_parts(input, input_len);
            hash_keccak256(input_slice)
        };
        std::ptr::copy_nonoverlapping(digest.as_ptr(), output, 32);

        KeccakResult::Success
    })) {
        Ok(result) => result,
        Err(payload) => {
            // A user panic payload can itself panic on Drop. Retain it rather
            // than risk a second unwind crossing the C boundary.
            std::mem::forget(payload);
            KeccakResult::ComputationFailed
        }
    }
}

/// Batch compute Keccak-256 for multiple inputs
///
/// # Safety
///
/// This function is safe to call from C/Zig as long as:
/// - `inputs` points to valid array of pointers
/// - `input_lens` points to valid array of lengths
/// - `outputs` points to valid array of output buffers
/// - All arrays have at least `count` elements
/// - Each input/output pointer is valid for its specified length
#[no_mangle]
pub unsafe extern "C" fn keccak256_batch(
    inputs: *const *const u8,
    input_lens: *const usize,
    outputs: *mut *mut u8,
    count: usize,
) -> KeccakResult {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        #[cfg(test)]
        INJECT_PANIC.with(|flag| {
            if flag.replace(false) {
                panic!("injected FFI panic");
            }
        });

        if inputs.is_null() || input_lens.is_null() || outputs.is_null() {
            return KeccakResult::InvalidInput;
        }

        if count > (isize::MAX as usize) / std::mem::size_of::<usize>() {
            return KeccakResult::InvalidInput;
        }

        let inputs_slice = std::slice::from_raw_parts(inputs, count);
        let lens_slice = std::slice::from_raw_parts(input_lens, count);
        let outputs_slice = std::slice::from_raw_parts_mut(outputs, count);

        for i in 0..count {
            if inputs_slice[i].is_null() || outputs_slice[i].is_null() {
                return KeccakResult::InvalidInput;
            }
            if lens_slice[i] > isize::MAX as usize {
                return KeccakResult::InvalidInput;
            }

            let digest = {
                let input = std::slice::from_raw_parts(inputs_slice[i], lens_slice[i]);
                hash_keccak256(input)
            };
            std::ptr::copy_nonoverlapping(digest.as_ptr(), outputs_slice[i], 32);
        }

        KeccakResult::Success
    })) {
        Ok(result) => result,
        Err(payload) => {
            // A user panic payload can itself panic on Drop. Retain it rather
            // than risk a second unwind crossing the C boundary.
            std::mem::forget(payload);
            KeccakResult::ComputationFailed
        }
    }
}

/// Get the output size for Keccak-256 (always 32 bytes)
#[no_mangle]
pub extern "C" fn keccak256_output_size() -> usize {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        #[cfg(test)]
        INJECT_PANIC.with(|flag| {
            if flag.replace(false) {
                panic!("injected FFI panic");
            }
        });

        32
    })) {
        Ok(result) => result,
        Err(payload) => {
            // A user panic payload can itself panic on Drop. Retain it rather
            // than risk a second unwind crossing the C boundary.
            std::mem::forget(payload);
            0
        }
    }
}

#[cfg(test)]
std::thread_local! { static INJECT_PANIC: std::cell::Cell<bool> = const { std::cell::Cell::new(false) }; }

#[cfg(test)]
#[test]
fn every_export_contains_panics() {
    INJECT_PANIC.with(|flag| flag.set(true));
    assert_eq!(
        unsafe { keccak256(std::ptr::null(), 0, std::ptr::null_mut(), 0) } as usize,
        KeccakResult::ComputationFailed as usize
    );
    INJECT_PANIC.with(|flag| flag.set(true));
    assert_eq!(
        unsafe { keccak256_batch(std::ptr::null(), std::ptr::null(), std::ptr::null_mut(), 0) }
            as usize,
        KeccakResult::ComputationFailed as usize
    );
    INJECT_PANIC.with(|flag| flag.set(true));
    assert_eq!(keccak256_output_size() as usize, 0);
}

#[cfg(test)]
#[test]
fn keccak256_handles_overlapping_in_place_buffer() {
    let mut buf = [0u8; 64];
    buf[..5].copy_from_slice(b"hello");
    let mut separate = [0u8; 32];
    let rc_sep = unsafe { keccak256(buf.as_ptr(), 5, separate.as_mut_ptr(), 32) };
    assert_eq!(rc_sep as usize, KeccakResult::Success as usize);
    let rc_inplace = unsafe { keccak256(buf.as_ptr(), 5, buf.as_mut_ptr(), 32) };
    assert_eq!(rc_inplace as usize, KeccakResult::Success as usize);
    assert_eq!(&buf[..32], &separate);
}
