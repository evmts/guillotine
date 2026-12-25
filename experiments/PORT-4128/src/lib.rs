//! Exact EIP-197 pairing checks for workloads that verify many proofs against
//! the same verifier keys. The engines share one wire format: `Original` (lib/ark
//! unchanged), `Zig` (what EVM execution calls), `Ark` (arkworks + line cache)
//! and `Mcl` (mcl + line cache). `kzg::verify_block` is a different shape: it
//! settles many two-pair checks at once. See README.md for scope and results.

pub mod ark;
pub mod cache;
pub mod kzg;
#[cfg(have_mcl)]
pub mod mcl;
pub mod workload;

use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

/// Bytes per (G1, G2) pair.
pub const PAIR: usize = 192;

/// The precompile must fail: bad length, non-canonical field element, point off
/// the curve, or G2 point outside the subgroup.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Invalid;

pub type Verdict = Result<bool, Invalid>;

pub trait Check: Sync {
    /// `input.len()` is a multiple of `PAIR`; `verify` enforces it.
    fn check(&self, input: &[u8]) -> Verdict;
}

pub fn verify(engine: &dyn Check, input: &[u8]) -> Verdict {
    if input.len() % PAIR != 0 {
        return Err(Invalid);
    }
    if input.is_empty() {
        return Ok(true);
    }
    engine.check(input)
}

/// Checks independent calls on `threads` threads. Verdicts keep input order and
/// each call gets its own exact answer: nothing is aggregated.
pub fn verify_batch(engine: &dyn Check, calls: &[Vec<u8>], threads: usize) -> Vec<Verdict> {
    let mut out = vec![Err(Invalid); calls.len()];
    for (i, verdict) in parallel(calls.len(), threads, |i| (i, verify(engine, &calls[i]))) {
        out[i] = verdict;
    }
    out
}

/// Runs `job(0..count)` on `threads` threads; results come back in any order.
fn parallel<T: Send>(count: usize, threads: usize, job: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let next = AtomicUsize::new(0);
    let work = || {
        let mut done = Vec::new();
        loop {
            let i = next.fetch_add(1, Relaxed);
            if i >= count {
                return done;
            }
            done.push(job(i));
        }
    };
    std::thread::scope(|scope| {
        let handles: Vec<_> = (1..threads).map(|_| scope.spawn(work)).collect();
        let mut out = work();
        for handle in handles {
            match handle.join() {
                Ok(part) => out.extend(part),
                Err(panic) => std::panic::resume_unwind(panic),
            }
        }
        out
    })
}

/// lib/ark's exported `bn254_ecpairing`, unchanged.
pub struct Original;

impl Check for Original {
    fn check(&self, input: &[u8]) -> Verdict {
        let mut out = [0u8; 32];
        let len = u32::try_from(input.len()).map_err(|_| Invalid)?;
        // SAFETY: pointers and lengths describe live, non-overlapping buffers.
        let code =
            unsafe { bn254_wrapper::bn254_ecpairing(input.as_ptr(), len, out.as_mut_ptr(), 32) };
        if code == 0 {
            Ok(out[31] == 1)
        } else {
            Err(Invalid)
        }
    }
}

/// The pure-Zig check the EVM's 0x08 precompile calls today.
#[cfg(have_zig)]
pub struct Zig;

#[cfg(have_zig)]
impl Check for Zig {
    fn check(&self, input: &[u8]) -> Verdict {
        extern "C" {
            fn zig_bn254_ecpairing(input: *const u8, len: usize) -> std::os::raw::c_int;
        }
        // SAFETY: pointer and length describe a live buffer that is only read.
        match unsafe { zig_bn254_ecpairing(input.as_ptr(), input.len()) } {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(Invalid),
        }
    }
}
