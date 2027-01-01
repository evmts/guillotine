//! Side-by-side timing. Every verdict is compared with the constructed answer;
//! a wrong one aborts the run. Usage: bench [seed] [calls] [rounds]

use prooflane::{ark::Ark, kzg, verify_batch, workload, Check, Original};
use std::time::Instant;

fn median(mut v: Vec<f64>) -> f64 {
    v.sort_by(f64::total_cmp);
    v[v.len() / 2]
}

type Make = Box<dyn Fn() -> Box<dyn Check>>;
type Lane = (&'static str, Make, bool);

/// Name, constructor, and whether `kzg::verify_block` drives the engine.
fn engines() -> Vec<Lane> {
    let mut list: Vec<Lane> = vec![("original(lib/ark)", Box::new(|| Box::new(Original)), false)];
    #[cfg(have_zig)]
    list.push((
        "production(zig)",
        Box::new(|| Box::new(prooflane::Zig)),
        false,
    ));
    list.push(("ark+cache", Box::new(|| Box::new(Ark::new(64))), false));
    #[cfg(have_mcl)]
    {
        use prooflane::mcl::Mcl;
        assert!(
            Mcl::new(0).is_some(),
            "mcl archive must be built with MCL_FP_BIT=256"
        );
        list.push((
            "mcl",
            Box::new(|| Box::new(Mcl::new(0).expect("checked above"))),
            false,
        ));
        list.push((
            "mcl+cache",
            Box::new(|| Box::new(Mcl::new(64).expect("checked above"))),
            false,
        ));
    }
    #[cfg(have_zig)]
    list.push((
        "block(kzg)+zig",
        Box::new(|| Box::new(prooflane::Zig)),
        true,
    ));
    #[cfg(not(have_zig))]
    list.push(("block(kzg)+ark", Box::new(|| Box::new(Ark::new(64))), true));
    list
}

/// Seconds to check all calls with a fresh engine (cold cache included).
fn run(
    (_, make, block): &Lane,
    calls: &[Vec<u8>],
    want: &[prooflane::Verdict],
    threads: usize,
) -> f64 {
    let engine = make();
    let start = Instant::now();
    let got = if *block {
        kzg::verify_block(engine.as_ref(), calls, threads)
    } else {
        verify_batch(engine.as_ref(), calls, threads)
    };
    let took = start.elapsed().as_secs_f64();
    assert!(got == want, "wrong verdict");
    took
}

fn main() {
    let arg = |i: usize, d: u64| {
        std::env::args()
            .nth(i)
            .and_then(|a| a.parse().ok())
            .unwrap_or(d)
    };
    let (seed, calls, rounds) = (arg(1, 4128), arg(2, 256) as usize, arg(3, 7) as usize);
    let cores = std::thread::available_parallelism().map_or(1, usize::from);
    println!(
        "seed={seed} calls={calls} rounds={rounds} cores={cores} ark_asm={}",
        cfg!(feature = "ark-asm")
    );

    let started = Instant::now();
    let list = engines();
    println!(
        "engine start-up: {:.2} ms",
        started.elapsed().as_secs_f64() * 1e3
    );
    #[cfg(have_mcl)]
    if let Some(m) = prooflane::mcl::Mcl::new(0) {
        println!("mcl lines per cached G2: {} bytes", m.line_bytes());
    }

    let mut rng = workload::Rng(seed);
    let loads = [
        ("groth16, 4 keys", workload::groth16(&mut rng, calls, 4)),
        ("plonk/kzg, all true", workload::plonk(&mut rng, calls, 0)),
        (
            "plonk/kzg, 1 in 128 false",
            workload::plonk(&mut rng, calls, 128),
        ),
        (
            "plonk/kzg, 1 in 8 false",
            workload::plonk(&mut rng, calls, 8),
        ),
        ("plonk/kzg, 4 calls", workload::plonk(&mut rng, 4, 0)),
        ("groth16, 25% malformed", workload::hostile(&mut rng, calls)),
        (
            "all-new G2, 2 pairs",
            workload::unique(&mut rng, calls, 2, 1),
        ),
        (
            "all-new G2 seen twice",
            workload::unique(&mut rng, calls, 2, 2),
        ),
        (
            "groth16, 100 keys (thrash)",
            workload::groth16(&mut rng, calls, 100),
        ),
        (
            "586 new pairs (Granite cap)",
            workload::unique(&mut rng, 2, 586, 1),
        ),
        ("one cold groth16 call", workload::groth16(&mut rng, 1, 1)),
    ];
    for (name, load) in loads {
        let (input, want): (Vec<_>, Vec<_>) = load.into_iter().unzip();
        println!("\n{name}: {} calls", input.len());
        let mut counts = vec![1];
        if input.len() > 2 && cores > 1 {
            counts.push(cores);
        }
        for threads in counts {
            // Rounds interleave engines so machine noise hits all of them.
            let mut took = vec![Vec::new(); list.len()];
            for _ in 0..rounds {
                for (i, lane) in list.iter().enumerate() {
                    took[i].push(run(lane, &input, &want, threads));
                }
            }
            let took: Vec<f64> = took.into_iter().map(median).collect();
            for ((engine, _, _), t) in list.iter().zip(&took) {
                let n = input.len() as f64;
                println!(
                    "  {threads}T {engine:<18} {:>10.1} us/call {:>9.0} calls/s {:>6.2}x",
                    t * 1e6 / n,
                    n / t,
                    took[0] / t
                );
            }
        }
    }
}
