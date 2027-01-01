//! Deterministic precompile inputs with answers known by construction.
//! Discrete logs are public here: these are test inputs, not real proofs.

use crate::{Invalid, Verdict, PAIR};
use ark_bn254::{Fq, Fq2, Fr, G1Affine, G2Affine};
use ark_ec::{AffineRepr, CurveGroup};
use ark_ff::{BigInteger, Field, PrimeField};

/// splitmix64; seeds are printed so runs can be repeated.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }

    pub fn fr(&mut self) -> Fr {
        let bytes: Vec<u8> = (0..6).flat_map(|_| self.next().to_le_bytes()).collect();
        Fr::from_le_bytes_mod_order(&bytes)
    }
}

pub type Call = (Vec<u8>, Verdict);

fn put(out: &mut Vec<u8>, x: &Fq) {
    out.extend_from_slice(&x.into_bigint().to_bytes_be());
}

pub fn encode(out: &mut Vec<u8>, p: &G1Affine, q: &G2Affine) {
    match p.xy() {
        Some((x, y)) => [x, y].iter().for_each(|c| put(out, c)),
        None => out.extend_from_slice(&[0; 64]),
    }
    match q.xy() {
        Some((x, y)) => [x.c1, x.c0, y.c1, y.c0].iter().for_each(|c| put(out, c)),
        None => out.extend_from_slice(&[0; 128]),
    }
}

fn pairs(list: &[(Fr, G2Affine)]) -> Vec<u8> {
    let mut out = Vec::with_capacity(list.len() * PAIR);
    for (scalar, q) in list {
        encode(&mut out, &(G1Affine::generator() * scalar).into_affine(), q);
    }
    out
}

fn g2(scalar: Fr) -> G2Affine {
    (G2Affine::generator() * scalar).into_affine()
}

/// Groth16 shape, 4 pairs: one fresh G2 point and three verifier-key points.
/// e(-A, B) e(alpha, beta) e(L, gamma) e(C, delta) == 1. Every eighth is false.
pub fn groth16(rng: &mut Rng, calls: usize, keys: usize) -> Vec<Call> {
    let keys: Vec<_> = (0..keys)
        .map(|_| {
            let (beta, gamma, delta) = (rng.fr(), rng.fr(), rng.fr());
            (rng.fr(), beta, gamma, delta, g2(beta), g2(gamma), g2(delta))
        })
        .collect();
    (0..calls)
        .map(|i| {
            let (alpha, beta, gamma, delta, qb, qg, qd) = &keys[i % keys.len()];
            let (a, b, l) = (rng.fr(), rng.fr(), rng.fr());
            let good = i % 8 != 7;
            let mut c = (a * b - alpha * beta - l * gamma) * delta.inverse().unwrap_or_default();
            if !good {
                c += Fr::from(1u64);
            }
            (
                pairs(&[(-a, g2(b)), (*alpha, *qb), (l, *qg), (c, *qd)]),
                Ok(good),
            )
        })
        .collect()
}

/// KZG/PLONK shape, 2 pairs: both G2 points come from the trusted setup.
/// The last of every `bad` calls is false; 0 means none are.
pub fn plonk(rng: &mut Rng, calls: usize, bad: usize) -> Vec<Call> {
    let tau = rng.fr();
    let (one, setup) = (g2(Fr::from(1u64)), g2(tau));
    (0..calls)
        .map(|i| {
            let w = rng.fr();
            let good = bad == 0 || i % bad != bad - 1;
            let skew = Fr::from(u64::from(!good));
            (pairs(&[(w * tau + skew, one), (-w, setup)]), Ok(good))
        })
        .collect()
}

/// Adverse: every G2 point is new, so the cache can only cost time.
/// `sightings` > 1 repeats each call to defeat the second-sighting filter.
pub fn unique(rng: &mut Rng, calls: usize, pairs_: usize, sightings: usize) -> Vec<Call> {
    let mut out = Vec::with_capacity(calls);
    while out.len() < calls {
        let mut list = Vec::with_capacity(pairs_);
        let mut sum = Fr::from(0u64);
        for _ in 1..pairs_ {
            let (a, b) = (rng.fr(), rng.fr());
            sum += a * b;
            list.push((a, g2(b)));
        }
        let b = rng.fr();
        list.push((-sum * b.inverse().unwrap_or_default(), g2(b)));
        let call = pairs(&list);
        for _ in 0..sightings.min(calls - out.len()) {
            out.push((call.clone(), Ok(true)));
        }
    }
    out
}

/// A point on the G2 curve but outside the order-r subgroup.
pub fn wrong_subgroup() -> Option<G2Affine> {
    (1u64..64).find_map(|n| {
        let q = G2Affine::get_point_from_x_unchecked(Fq2::new(n.into(), 1u64.into()), false)?;
        (!q.is_in_correct_subgroup_assuming_on_curve()).then_some(q)
    })
}

/// Groth16 traffic in which every fourth call is malformed in one of four ways.
pub fn hostile(rng: &mut Rng, calls: usize) -> Vec<Call> {
    let mut out = groth16(rng, calls, 2);
    for (i, (input, verdict)) in out.iter_mut().enumerate().filter(|(i, _)| i % 4 == 3) {
        match (i / 4) % 4 {
            0 => input[31] ^= 1,                         // G1 off curve
            1 => input[PAIR + 64..PAIR + 96].fill(0xff), // not canonical
            2 => input[PAIR * 3 + 191] ^= 1,             // G2 off curve
            _ => {
                let mut bad = Vec::new();
                if let Some(q) = wrong_subgroup() {
                    encode(&mut bad, &G1Affine::generator(), &q);
                }
                input[PAIR..PAIR * 2].copy_from_slice(&bad);
            }
        }
        *verdict = Err(Invalid);
    }
    out
}

/// Number of different inputs in a workload.
pub fn distinct(calls: &[Call]) -> usize {
    calls
        .iter()
        .map(|c| &c.0)
        .collect::<std::collections::HashSet<_>>()
        .len()
}
