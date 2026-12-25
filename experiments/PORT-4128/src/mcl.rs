//! Different engine: herumi/mcl (BSD-3), an established pairing library that
//! emits field code for the host CPU at start-up. Only its public C API is
//! used. Layouts below are include/mcl/bn.h with MCL_FP_BIT=MCL_FR_BIT=256.

use crate::{cache::Cache, Check, Invalid, PAIR};
use ark_ec::AffineRepr;
use ark_ff::{BigInteger, PrimeField};
use std::os::raw::c_int;
use std::sync::{Arc, OnceLock};

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Fp([u64; 4]);
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct G1 {
    x: Fp,
    y: Fp,
    z: Fp,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct G2 {
    x: [Fp; 2],
    y: [Fp; 2],
    z: [Fp; 2],
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Gt([Fp; 12]);

const SNARK1: c_int = 4;
const COMPILED: c_int = 44; // (256 / 64) * 10 + 256 / 64

extern "C" {
    fn mclBn_init(curve: c_int, compiled: c_int) -> c_int;
    fn mclBn_getUint64NumToPrecompute() -> c_int;
    fn mclBnFp_setInt32(x: *mut Fp, v: c_int);
    fn mclBnFp_deserialize(x: *mut Fp, buf: *const u8, len: usize) -> usize;
    fn mclBnG1_isValid(p: *const G1) -> c_int;
    fn mclBnGT_mul(z: *mut Gt, x: *const Gt, y: *const Gt);
    fn mclBnGT_isOne(x: *const Gt) -> c_int;
    fn mclBn_finalExp(y: *mut Gt, x: *const Gt);
    fn mclBn_millerLoopVec(z: *mut Gt, p: *const G1, q: *const G2, n: usize);
    fn mclBn_precomputeG2(lines: *mut u64, q: *const G2);
    fn mclBn_precomputedMillerLoop(f: *mut Gt, p: *const G1, lines: *const u64);
    fn mclBn_precomputedMillerLoop2(
        f: *mut Gt,
        p1: *const G1,
        lines1: *const u64,
        p2: *const G1,
        lines2: *const u64,
    );
    fn mclBn_precomputedMillerLoop2mixed(
        f: *mut Gt,
        p1: *const G1,
        q1: *const G2,
        p2: *const G1,
        lines2: *const u64,
    );
}

pub struct Mcl {
    pub cache: Cache<Vec<u64>>,
    words: usize,
    one: Fp,
    modulus: Vec<u8>,
}

impl Mcl {
    /// `None` when the linked archive has another field size or cannot start.
    pub fn new(capacity: usize) -> Option<Self> {
        static READY: OnceLock<bool> = OnceLock::new();
        // SAFETY: mclBn_init takes plain integers and runs once.
        if !READY.get_or_init(|| unsafe { mclBn_init(SNARK1, COMPILED) == 0 }) {
            return None;
        }
        let mut one = Fp::default();
        // SAFETY: the library is initialized and `one` is a writable Fp.
        let words = unsafe {
            mclBnFp_setInt32(&mut one, 1);
            mclBn_getUint64NumToPrecompute()
        };
        Some(Mcl {
            cache: Cache::new(capacity),
            words: usize::try_from(words).ok()?,
            one,
            modulus: ark_bn254::Fq::MODULUS.to_bytes_be(),
        })
    }

    pub fn line_bytes(&self) -> usize {
        self.words * 8
    }

    fn field(&self, bytes: &[u8]) -> Result<Fp, Invalid> {
        if bytes >= self.modulus.as_slice() {
            return Err(Invalid);
        }
        let mut le = [0u8; 32];
        le.copy_from_slice(bytes);
        le.reverse();
        let mut x = Fp::default();
        // SAFETY: both buffers are 32 bytes, the serialized size of this Fp.
        let read = unsafe { mclBnFp_deserialize(&mut x, le.as_ptr(), 32) };
        (read == 32).then_some(x).ok_or(Invalid)
    }

    /// `Ok(None)` is the point at infinity.
    fn g1(&self, bytes: &[u8]) -> Result<Option<G1>, Invalid> {
        let (x, y) = (self.field(&bytes[..32])?, self.field(&bytes[32..64])?);
        if bytes[..64].iter().all(|b| *b == 0) {
            return Ok(None);
        }
        let p = G1 { x, y, z: self.one };
        // SAFETY: `p` is an initialized G1 with canonical coordinates.
        let valid = unsafe { mclBnG1_isValid(&p) } == 1;
        valid.then_some(Some(p)).ok_or(Invalid)
    }

    /// Curve and subgroup membership go through arkworks: its check for this
    /// curve is faster than mclBnG2_isValidOrder.
    fn g2(&self, bytes: &[u8; 128]) -> Result<Option<G2>, Invalid> {
        if crate::ark::g2(bytes)?.is_zero() {
            return Ok(None);
        }
        let x = [self.field(&bytes[32..64])?, self.field(&bytes[..32])?];
        let y = [self.field(&bytes[96..])?, self.field(&bytes[64..96])?];
        Ok(Some(G2 {
            x,
            y,
            z: [self.one, Fp::default()],
        }))
    }

    fn prepare(&self, q: &G2) -> Vec<u64> {
        let mut lines = vec![0u64; self.words];
        // SAFETY: `lines` has the length the library asked for.
        unsafe { mclBn_precomputeG2(lines.as_mut_ptr(), q) };
        lines
    }
}

/// Running product of Miller loops.
#[derive(Default)]
struct Product(Option<Gt>);

impl Product {
    fn times(&mut self, loop_: impl FnOnce(*mut Gt)) {
        let mut f = Gt::default();
        loop_(&mut f);
        self.0 = Some(match self.0 {
            None => f,
            Some(acc) => {
                let mut z = Gt::default();
                // SAFETY: all three are initialized, distinct GT values.
                unsafe { mclBnGT_mul(&mut z, &acc, &f) };
                z
            }
        });
    }
}

impl Check for Mcl {
    fn check(&self, input: &[u8]) -> Result<bool, Invalid> {
        let mut fixed: Vec<(G1, Arc<Vec<u64>>)> = Vec::new();
        let (mut ps, mut qs) = (Vec::new(), Vec::new());
        for pair in input.chunks_exact(PAIR) {
            let p = self.g1(&pair[..64])?;
            let key = pair[64..].try_into().map_err(|_| Invalid)?;
            if let Some(lines) = self.cache.get(key) {
                fixed.extend(p.map(|p| (p, lines)));
                continue;
            }
            let Some(q) = self.g2(key)? else { continue };
            if self.cache.recurring(key) {
                let lines = Arc::new(self.prepare(&q));
                self.cache.insert(key, lines.clone());
                fixed.extend(p.map(|p| (p, lines)));
                continue;
            }
            if let Some(p) = p {
                ps.push(p);
                qs.push(q);
            }
        }

        // Every loop squares its accumulator per bit, so share loops two at a
        // time where the API allows it.
        let mut product = Product::default();
        if fixed.len() % 2 == 1 {
            if let Some((p, lines)) = fixed.pop() {
                // SAFETY: points are valid and affine; lines come from prepare().
                product.times(|f| match (ps.pop(), qs.pop()) {
                    (Some(p1), Some(q1)) => unsafe {
                        mclBn_precomputedMillerLoop2mixed(f, &p1, &q1, &p, lines.as_ptr())
                    },
                    _ => unsafe { mclBn_precomputedMillerLoop(f, &p, lines.as_ptr()) },
                });
            }
        }
        for two in fixed.chunks_exact(2) {
            let ((p1, l1), (p2, l2)) = (&two[0], &two[1]);
            // SAFETY: as above.
            product.times(|f| unsafe {
                mclBn_precomputedMillerLoop2(f, p1, l1.as_ptr(), p2, l2.as_ptr())
            });
        }
        if !ps.is_empty() {
            // SAFETY: ps and qs are pushed and popped together, so lengths match.
            product
                .times(|f| unsafe { mclBn_millerLoopVec(f, ps.as_ptr(), qs.as_ptr(), ps.len()) });
        }
        let Some(f) = product.0 else { return Ok(true) };
        let mut e = Gt::default();
        // SAFETY: `f` and `e` are initialized GT values.
        Ok(unsafe {
            mclBn_finalExp(&mut e, &f);
            mclBnGT_isOne(&e) == 1
        })
    }
}
