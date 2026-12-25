//! Block-level settlement of two-pair checks, the last step of KZG-based
//! verifiers (PLONK family): e(P1, Q1) * e(P2, Q2) == 1 with Q1, Q2 fixed.
//!
//! That equation is exactly a KZG opening check at point 0 with value 0, for
//! commitment P1, proof -P2 and verifier key (Q1, Q2). So a block's calls that
//! share (Q1, Q2) go to ark-poly-commit's published `KZG10::batch_check`,
//! which costs two pairings for the whole group instead of two per call.
//!
//! Guarantee: a batch that contains a false call is accepted with probability
//! about 2^-128 over fresh OS randomness. `false` and `Err` verdicts always
//! come from the exact engine; only `true` can come from a batch. That makes
//! this suitable for replay and indexing experiments, not for consensus.

use crate::{ark, parallel, verify, Check, Invalid, Verdict, PAIR};
use ark_bn254::{Bn254, Fr, G1Affine};
use ark_ec::{pairing::Pairing, AffineRepr};
use ark_ff::Zero;
use ark_poly::univariate::DensePolynomial;
use ark_poly_commit::kzg10::{Commitment, Proof, VerifierKey, KZG10};
use ark_std::rand::rngs::OsRng;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

type Kzg = KZG10<Bn254, DensePolynomial<Fr>>;
type Pair = [u8; 256];

/// Groups smaller than this go straight to the exact engine.
pub const MIN: usize = 4;
/// Largest batch. Bounds the work a single false call can waste.
pub const MAX: usize = 64;

struct Item {
    index: usize,
    commitment: Commitment<Bn254>,
    proof: Proof<Bn254>,
}

struct Group {
    key: VerifierKey<Bn254>,
    items: Vec<Item>,
    dense: AtomicBool,
}

fn pair_key(call: &[u8]) -> Option<Pair> {
    if call.len() != 2 * PAIR {
        return None;
    }
    let mut key = [0u8; 256];
    key[..128].copy_from_slice(&call[64..PAIR]);
    key[128..].copy_from_slice(&call[PAIR + 64..]);
    Some(key)
}

fn verifier_key(call: &[u8]) -> Result<VerifierKey<Bn254>, Invalid> {
    let h = ark::g2(call[64..PAIR].try_into().map_err(|_| Invalid)?)?;
    let beta_h = ark::g2(call[PAIR + 64..].try_into().map_err(|_| Invalid)?)?;
    if h.is_zero() || beta_h.is_zero() {
        return Err(Invalid); // degenerate key: leave it to the exact engine
    }
    Ok(VerifierKey {
        // Multiplied only by the opened value, which is always 0 here.
        g: G1Affine::generator(),
        gamma_g: G1Affine::generator(),
        h,
        beta_h,
        prepared_h: <Bn254 as Pairing>::G2Prepared::from(h),
        prepared_beta_h: <Bn254 as Pairing>::G2Prepared::from(beta_h),
    })
}

fn item(index: usize, call: &[u8]) -> Result<Item, Invalid> {
    let (p1, p2) = (ark::g1(&call[..64])?, ark::g1(&call[PAIR..PAIR + 64])?);
    Ok(Item {
        index,
        commitment: Commitment(p1),
        proof: Proof {
            w: -p2,
            random_v: None,
        },
    })
}

fn accepts(key: &VerifierKey<Bn254>, items: &[Item]) -> bool {
    let commitments: Vec<_> = items.iter().map(|i| i.commitment).collect();
    let proofs: Vec<_> = items.iter().map(|i| i.proof).collect();
    let zeros = vec![Fr::zero(); items.len()];
    Kzg::batch_check(key, &commitments, &zeros, &zeros, &proofs, &mut OsRng).unwrap_or(false)
}

/// Settles `items`, sending whatever a batch does not vouch for to `exact`.
/// `dense` is shared by the group: once false calls prove frequent, the rest of
/// the group skips batching, which bounds the work they can waste.
fn settle(group: &Group, items: &[Item]) -> (Vec<usize>, Vec<usize>) {
    let index = |items: &[Item]| items.iter().map(|i| i.index).collect::<Vec<_>>();
    if items.len() < MIN || group.dense.load(Relaxed) {
        return (index(items), Vec::new());
    }
    if accepts(&group.key, items) {
        return (Vec::new(), index(items));
    }
    // One more level finds a lone bad call; a second bad part ends batching.
    let (mut exact, mut sure, mut failed) = (Vec::new(), Vec::new(), 0);
    for part in items.chunks(items.len().div_ceil(8).max(MIN)) {
        let tried = failed < 2 && part.len() >= MIN && part.len() < items.len();
        if tried && accepts(&group.key, part) {
            sure.extend(index(part));
        } else {
            failed += usize::from(tried);
            exact.extend(index(part));
        }
    }
    if failed == 2 {
        group.dense.store(true, Relaxed);
    }
    (exact, sure)
}

/// Builds a group, or lists every call when its key is not usable. Malformed
/// calls are listed on their own.
fn group(indices: &[usize], calls: &[Vec<u8>]) -> (Vec<usize>, Option<Group>) {
    if indices.len() < MIN {
        return (indices.to_vec(), None);
    }
    let Ok(key) = verifier_key(&calls[indices[0]]) else {
        return (indices.to_vec(), None);
    };
    let (mut exact, mut items) = (Vec::new(), Vec::new());
    for &index in indices {
        match item(index, &calls[index]) {
            Ok(item) => items.push(item),
            Err(Invalid) => exact.push(index),
        }
    }
    (
        exact,
        Some(Group {
            key,
            items,
            dense: AtomicBool::new(false),
        }),
    )
}

/// Verdicts for every pairing call of a block or range, in input order.
pub fn verify_block(engine: &dyn Check, calls: &[Vec<u8>], threads: usize) -> Vec<Verdict> {
    let mut by_key: HashMap<Pair, Vec<usize>> = HashMap::new();
    let mut exact = Vec::new();
    for (index, call) in calls.iter().enumerate() {
        match pair_key(call) {
            Some(key) => by_key.entry(key).or_default().push(index),
            None => exact.push(index),
        }
    }
    // Small groups never pay for a verifier key.
    let (large, small): (Vec<_>, Vec<_>) = by_key.into_values().partition(|g| g.len() >= MIN);
    exact.extend(small.into_iter().flatten());

    let mut groups = Vec::new();
    for (more, ready) in parallel(large.len(), threads, |i| group(&large[i], calls)) {
        exact.extend(more);
        groups.extend(ready);
    }
    let batches: Vec<_> = groups
        .iter()
        .flat_map(|g| g.items.chunks(MAX).map(move |items| (g, items)))
        .collect();
    let mut out = vec![Err(Invalid); calls.len()];
    for (more, sure) in parallel(batches.len(), threads, |i| {
        settle(batches[i].0, batches[i].1)
    }) {
        exact.extend(more);
        sure.into_iter().for_each(|i| out[i] = Ok(true));
    }
    for (i, verdict) in parallel(exact.len(), threads, |i| {
        (exact[i], verify(engine, &calls[exact[i]]))
    }) {
        out[i] = verdict;
    }
    out
}
