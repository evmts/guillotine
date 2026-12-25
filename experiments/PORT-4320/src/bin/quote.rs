//! Price raw Arbitrum transactions, or benchmark the pricing step on its own.
//!
//!     quote <raw-tx-hex> <wei-per-unit> <gas-price-wei>
//!     quote bench
use port_4320::{LEVEL, Price, Sizer, corpus, corpus::Rng, oracle, poster_gas};
use std::{hint::black_box, time::Instant};

const ROUNDS: usize = 41;

fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["bench"] => bench(),
        [raw, per_unit, gas] => {
            let tx = hex::decode(raw.trim_start_matches("0x")).expect("raw transaction hex");
            let price = Price {
                per_unit: per_unit.parse().expect("wei per unit"),
                gas: gas.parse().expect("gas price in wei"),
            };
            let len = Sizer::new().compressed_len(&tx).expect("transaction too large");
            let gas = poster_gas(len, price);
            println!("bytes {} compressed {len} units {} l1_gas {gas}", tx.len(), 16 * len);
        }
        _ => {
            eprintln!("usage: quote <raw-tx-hex> <wei-per-unit> <gas-price-wei> | quote bench");
            std::process::exit(2);
        }
    }
}

/// Median nanoseconds per input over `ROUNDS` interleaved passes of every method.
fn bench() {
    let mut rng = Rng(42_161);
    let mut sets: Vec<(String, Vec<Vec<u8>>)> = [0, 2, 5, 12, 40, 160, 1_000, 3_800]
        .map(|words| {
            let count = (2_000 / (words + 4)).max(4);
            let txs: Vec<_> = (0..count).map(|_| corpus::transaction(&mut rng, words)).collect();
            (format!("ABI call, {words} words"), txs)
        })
        .into();
    let noise = |rng: &mut Rng, n, count| (0..count).map(|_| rng.bytes(n)).collect();
    sets.push(("random 1 KB".into(), noise(&mut rng, 1_000, 100)));
    sets.push(("random 100 KB".into(), noise(&mut rng, 100_000, 4)));
    sets.push(("zeros 100 KB".into(), vec![vec![0; 100_000]; 4]));

    println!("| Input | Mean bytes | C encoder (ns) | C, pooled memory (ns) | Sizer (ns) | vs C | vs pooled |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |");
    let (mut out, mut sizer) = (Vec::new(), Sizer::new());
    for (name, txs) in &sets {
        let mut times = [[0.0; ROUNDS]; 3];
        let mut totals = [0; 3];
        for round in 0..ROUNDS {
            for method in 0..3 {
                let start = Instant::now();
                let total: usize = txs
                    .iter()
                    .map(|tx| match method {
                        0 => oracle::compress(black_box(tx), LEVEL, false, &mut out),
                        1 => oracle::compress(black_box(tx), LEVEL, true, &mut out),
                        _ => sizer.compressed_len(black_box(tx)).unwrap(),
                    })
                    .sum();
                times[method][round] = start.elapsed().as_nanos() as f64 / txs.len() as f64;
                totals[method] = total;
            }
        }
        assert!(totals.iter().all(|t| *t == totals[0]), "{name}: lengths differ");
        let [c, pooled, sized] = times.map(|mut t| {
            t.sort_unstable_by(f64::total_cmp);
            t[ROUNDS / 2]
        });
        let mean = txs.iter().map(Vec::len).sum::<usize>() / txs.len();
        println!(
            "| {name} | {mean} | {c:.0} | {pooled:.0} | {sized:.0} | {:.1}x | {:.1}x |",
            c / sized,
            pooled / sized
        );
    }
}
