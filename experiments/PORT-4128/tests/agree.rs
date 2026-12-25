//! Every engine must agree with the original, and with answers known in advance.

use prooflane::workload::{self, Rng};
use prooflane::{ark::Ark, kzg, verify, verify_batch, Check, Invalid, Original, PAIR};

fn engines(capacity: usize) -> Vec<(&'static str, Box<dyn Check>)> {
    #[allow(unused_mut)] // only the native lanes push
    let mut list: Vec<(&'static str, Box<dyn Check>)> = vec![
        ("original", Box::new(Original)),
        ("ark", Box::new(Ark::new(capacity))),
    ];
    #[cfg(have_zig)]
    list.push(("zig", Box::new(prooflane::Zig)));
    #[cfg(have_mcl)]
    list.push((
        "mcl",
        Box::new(prooflane::mcl::Mcl::new(capacity).expect("mcl starts")),
    ));
    list
}

/// go-ethereum's public vectors. Set GETH_VECTORS to the directory holding
/// core/vm/testdata/precompiles/bn256Pairing.json.
#[test]
fn geth_vectors() {
    let Ok(dir) = std::env::var("GETH_VECTORS") else {
        eprintln!("SKIPPED: GETH_VECTORS is not set");
        return;
    };
    let text = std::fs::read_to_string(format!("{dir}/bn256Pairing.json")).expect("vector file");
    // The file is a flat list of string fields, so quotes delimit everything.
    let words: Vec<&str> = text.split('"').collect();
    let field = |name: &str| -> Vec<Vec<u8>> {
        let at = words.iter().enumerate().filter(|(_, w)| **w == name);
        at.map(|(i, _)| {
            let hex = words[i + 2].as_bytes().chunks(2);
            hex.map(|h| u8::from_str_radix(std::str::from_utf8(h).unwrap(), 16).unwrap())
                .collect()
        })
        .collect()
    };
    let (inputs, expected) = (field("Input"), field("Expected"));
    assert_eq!((inputs.len(), expected.len()), (14, 14));
    for (name, engine) in engines(64) {
        for pass in 0..3 {
            for (input, want) in inputs.iter().zip(&expected) {
                assert_eq!(
                    verify(engine.as_ref(), input),
                    Ok(want[31] == 1),
                    "{name} pass {pass}"
                );
            }
        }
    }
}

#[test]
fn constructed_answers_cold_warm_and_threaded() {
    let mut rng = Rng(1);
    let mut load = workload::groth16(&mut rng, 24, 2);
    load.extend(workload::plonk(&mut rng, 24, 8));
    load.extend(workload::hostile(&mut rng, 32));
    load.extend(workload::unique(&mut rng, 8, 3, 2));
    let (calls, want): (Vec<_>, Vec<_>) = load.into_iter().unzip();
    for bad in [Ok(false), Err(Invalid)] {
        assert!(want.contains(&bad), "workload lacks negative controls");
    }
    for capacity in [0, 1, 2, 64] {
        for (name, engine) in engines(capacity) {
            for threads in [1, 4] {
                let got = verify_batch(engine.as_ref(), &calls, threads);
                assert_eq!(got, want, "{name} capacity {capacity} threads {threads}");
                let got = kzg::verify_block(engine.as_ref(), &calls, threads);
                assert_eq!(got, want, "{name} block, threads {threads}");
            }
        }
    }
}

/// A cached key must not vouch for a malformed neighbour of itself.
#[test]
fn warm_cache_still_rejects_corrupted_keys() {
    let (input, want) = workload::plonk(&mut Rng(2), 1, 0).remove(0);
    for (name, engine) in engines(64) {
        for _ in 0..3 {
            assert_eq!(verify(engine.as_ref(), &input), want);
        }
        for byte in 0..input.len() {
            let mut bad = input.clone();
            bad[byte] ^= 1;
            assert_eq!(
                verify(engine.as_ref(), &bad),
                Err(Invalid),
                "{name} byte {byte}"
            );
        }
        assert_eq!(verify(engine.as_ref(), &input), want);
    }
}

#[test]
fn infinity_length_and_subgroup_edges() {
    let q = workload::wrong_subgroup().expect("curve point outside the subgroup");
    let g1 = <ark_bn254::G1Affine as ark_ec::AffineRepr>::generator();
    let g2 = <ark_bn254::G2Affine as ark_ec::AffineRepr>::generator();
    let (o1, o2) = (
        ark_bn254::G1Affine::identity(),
        ark_bn254::G2Affine::identity(),
    );
    let one = |p, q| {
        let mut v = Vec::new();
        workload::encode(&mut v, p, q);
        v
    };
    for (name, engine) in engines(64) {
        let e = engine.as_ref();
        for _ in 0..3 {
            assert_eq!(verify(e, &[]), Ok(true), "{name}");
            assert_eq!(verify(e, &[0; PAIR]), Ok(true), "{name}");
            assert_eq!(verify(e, &[0; PAIR - 1]), Err(Invalid), "{name}");
            assert_eq!(verify(e, &one(&o1, &g2)), Ok(true), "{name}");
            assert_eq!(verify(e, &one(&g1, &o2)), Ok(true), "{name}");
            assert_eq!(verify(e, &one(&g1, &g2)), Ok(false), "{name}");
            assert_eq!(verify(e, &one(&g1, &q)), Err(Invalid), "{name}");
            // Infinity in G1 must not skip validation of G2.
            assert_eq!(verify(e, &one(&o1, &q)), Err(Invalid), "{name}");
        }
    }
}

/// Seeded mutations; the original is the oracle. PROOFLANE_CASES overrides 400.
#[test]
fn mutations_agree_with_original() {
    let cases = std::env::var("PROOFLANE_CASES")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(400);
    let mut rng = Rng(4128);
    let mut pool: Vec<Vec<u8>> = workload::groth16(&mut rng, 8, 2)
        .into_iter()
        .map(|c| c.0)
        .collect();
    pool.extend(workload::plonk(&mut rng, 8, 8).into_iter().map(|c| c.0));
    let engines = engines(8);
    let mut tally = [0usize; 3];
    for case in 0..cases {
        let mut input = pool[rng.below(pool.len())].clone();
        let other = pool[rng.below(pool.len())].clone();
        let n = input.len() / PAIR;
        let (i, j) = (rng.below(n) * PAIR, rng.below(other.len() / PAIR) * PAIR);
        match rng.below(8) {
            0 => {}
            1 => {
                let at = rng.below(input.len());
                input[at] ^= 1 << rng.below(8);
            }
            2 => input[i..i + 64].copy_from_slice(&other[j..j + 64]),
            3 => input[i + 64..i + PAIR].copy_from_slice(&other[j + 64..j + PAIR]),
            4 => input[i..i + 64].fill(0),
            5 => input[i + 64..i + PAIR].fill(0),
            6 => input.extend_from_slice(&other),
            _ => input.truncate(rng.below(input.len() + 1)),
        }
        let want = verify(&Original, &input);
        tally[match want {
            Ok(true) => 0,
            Ok(false) => 1,
            Err(_) => 2,
        }] += 1;
        for (name, engine) in &engines {
            assert_eq!(verify(engine.as_ref(), &input), want, "{name} case {case}");
        }
    }
    println!("cases={cases} true/false/invalid={tally:?}");
    assert!(
        tally.iter().all(|n| *n > cases / 50),
        "unbalanced mutations {tally:?}"
    );
}

/// Block settlement must give each call its own verdict wherever bad calls sit,
/// and must not let errors in different calls cancel out.
#[test]
fn block_settlement_isolates_bad_calls() {
    let mut rng = Rng(3);
    let (good, _): (Vec<_>, Vec<_>) = workload::plonk(&mut rng, 130, 0).into_iter().unzip();
    let (other, _): (Vec<_>, Vec<_>) = workload::plonk(&mut rng, 5, 0).into_iter().unzip();
    let mut calls = good.clone();
    calls.extend(other);
    let engine = Ark::new(64);
    assert!(kzg::verify_block(&engine, &calls, 2)
        .iter()
        .all(|v| *v == Ok(true)));

    // Swapping P1 between two calls leaves the plain product equal to 1.
    let mut swapped = calls.clone();
    swapped[5][..64].copy_from_slice(&good[90][..64]);
    swapped[90][..64].copy_from_slice(&good[5][..64]);
    let got = kzg::verify_block(&engine, &swapped, 2);
    for (i, v) in got.iter().enumerate() {
        assert_eq!(*v, Ok(i != 5 && i != 90), "call {i}");
    }
    // Same, with both calls inside one batch.
    let mut near = calls.clone();
    near[5][..64].copy_from_slice(&good[6][..64]);
    near[6][..64].copy_from_slice(&good[5][..64]);
    for (i, v) in kzg::verify_block(&engine, &near, 1).iter().enumerate() {
        assert_eq!(*v, Ok(i != 5 && i != 6), "call {i}");
    }

    for case in 0..40 {
        let mut mixed = calls.clone();
        for _ in 0..rng.below(12) {
            let i = rng.below(mixed.len());
            if mixed[i].len() < 2 * PAIR {
                continue; // already truncated
            }
            match rng.below(4) {
                0 => mixed[i][rng.below(384)] ^= 1,
                1 => mixed[i][..64].fill(0),
                2 => mixed[i][PAIR..PAIR + 64].copy_from_slice(&good[0][PAIR..PAIR + 64]),
                _ => mixed[i].truncate(PAIR),
            }
        }
        let want: Vec<_> = mixed.iter().map(|c| verify(&Original, c)).collect();
        assert_eq!(
            kzg::verify_block(&engine, &mixed, 1 + case % 4),
            want,
            "case {case}"
        );
    }
}
