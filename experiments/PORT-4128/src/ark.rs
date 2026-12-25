//! Current stack, improved: the same arkworks calls as lib/ark, plus the cache.

use crate::{cache::Cache, Check, Invalid, PAIR};
use ark_bn254::{Bn254, Fq, Fq12, Fq2, G1Affine, G2Affine};
use ark_ec::{pairing::Pairing, AffineRepr};
use ark_ff::{BigInteger, One, PrimeField, Zero};
use std::sync::Arc;

type Lines = <Bn254 as Pairing>::G2Prepared;

pub struct Ark {
    pub cache: Cache<Lines>,
}

fn field(bytes: &[u8]) -> Result<Fq, Invalid> {
    if bytes >= Fq::MODULUS.to_bytes_be().as_slice() {
        return Err(Invalid);
    }
    Ok(Fq::from_be_bytes_mod_order(bytes))
}

pub(crate) fn g1(bytes: &[u8]) -> Result<G1Affine, Invalid> {
    let (x, y) = (field(&bytes[..32])?, field(&bytes[32..64])?);
    if x.is_zero() && y.is_zero() {
        return Ok(G1Affine::zero());
    }
    let p = G1Affine::new_unchecked(x, y);
    p.is_on_curve().then_some(p).ok_or(Invalid) // cofactor 1
}

pub(crate) fn g2(bytes: &[u8; 128]) -> Result<G2Affine, Invalid> {
    let x = Fq2::new(field(&bytes[32..64])?, field(&bytes[..32])?);
    let y = Fq2::new(field(&bytes[96..])?, field(&bytes[64..96])?);
    if x.is_zero() && y.is_zero() {
        return Ok(G2Affine::zero());
    }
    let q = G2Affine::new_unchecked(x, y);
    (q.is_on_curve() && q.is_in_correct_subgroup_assuming_on_curve())
        .then_some(q)
        .ok_or(Invalid)
}

impl Ark {
    pub fn new(capacity: usize) -> Self {
        Ark {
            cache: Cache::new(capacity),
        }
    }
}

impl Check for Ark {
    fn check(&self, input: &[u8]) -> Result<bool, Invalid> {
        let pairs = input.len() / PAIR;
        let (mut ps, mut qs) = (Vec::with_capacity(pairs), Vec::with_capacity(pairs));
        for pair in input.chunks_exact(PAIR) {
            let p = g1(&pair[..64])?;
            let key = pair[64..].try_into().map_err(|_| Invalid)?;
            let lines = match self.cache.get(key) {
                Some(lines) => (*lines).clone(),
                None => {
                    let q = g2(key)?;
                    if q.is_zero() {
                        continue;
                    }
                    let lines = Lines::from(q);
                    if self.cache.recurring(key) {
                        self.cache.insert(key, Arc::new(lines.clone()));
                    }
                    lines
                }
            };
            if !p.is_zero() {
                ps.push(p);
                qs.push(lines);
            }
        }
        Ok(Bn254::multi_pairing(ps, qs).0 == Fq12::one())
    }
}
