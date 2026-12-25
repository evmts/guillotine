//! The sizer against the C encoder Nitro pins, and against real Nitro receipts.
use port_4320::{LEVEL, MAX_INPUT, Price, Sizer, corpus, corpus::Rng, nitro, oracle, poster_gas};

fn check(sizer: &mut Sizer, input: &[u8], out: &mut Vec<u8>, what: &str) {
    let expected = oracle::compress(input, LEVEL, false, out);
    assert_eq!(oracle::compress(input, LEVEL, true, out), expected);
    assert_eq!(sizer.compressed_len(input), Some(expected), "{what}, {} bytes", input.len());
}

fn cases(default: usize) -> usize {
    std::env::var("CASES").map_or(default, |n| n.parse().unwrap())
}

#[test]
fn transactions_match() {
    let (mut sizer, mut out, mut rng) = (Sizer::new(), Vec::new(), Rng(4320));
    for i in 0..cases(20_000) {
        let words = rng.below(if i % 50 == 0 { 2_000 } else { 60 });
        let tx = corpus::transaction(&mut rng, words);
        check(&mut sizer, &tx, &mut out, &format!("transaction {i}"));
    }
}

#[test]
fn adversarial_inputs_match() {
    let (mut sizer, mut out, mut rng) = (Sizer::new(), Vec::new(), Rng(1));
    for i in 0..cases(20_000) {
        let len = match i % 100 {
            0 => rng.below(400_000),
            1..10 => rng.below(40_000),
            10..40 => rng.below(4_000),
            _ => rng.below(300),
        };
        let data = corpus::adversarial(&mut rng, len);
        check(&mut sizer, &data, &mut out, &format!("adversarial {i}"));
    }
}

#[test]
fn boundaries_match() {
    let (mut sizer, mut out, mut rng) = (Sizer::new(), Vec::new(), Rng(2));
    let edges = [256, 1 << 15, 1 << 16, 1 << 17, 1 << 18, 1 << 20, MAX_INPUT];
    let lengths = (0..80).chain(edges.iter().flat_map(|&n| [n - 1, n, n + 1]));
    for len in lengths.filter(|&n| n <= MAX_INPUT) {
        for _ in 0..if len < 1000 { 40 } else { 4 } {
            let data = corpus::adversarial(&mut rng, len);
            check(&mut sizer, &data, &mut out, "boundary");
        }
    }
    assert_eq!(sizer.compressed_len(&vec![0; MAX_INPUT + 1]), None);
}

/// Reuse must not leak matches from one input into the next, including at epoch reset.
#[test]
fn history_does_not_leak() {
    let mut out = Vec::new();
    let big = vec![7u8; MAX_INPUT];
    let small = corpus::transaction(&mut Rng(3), 12);
    let mut sizer = Sizer::new();
    for _ in 0..1_100 {
        sizer.compressed_len(&big[..MAX_INPUT]).unwrap();
        check(&mut sizer, &small, &mut out, "after reuse");
    }
}

/// Four captures from real Nitro nodes on ArbOS 61. Level 0, which Guillotine assumes for
/// Arbitrum One, is the negative control.
#[test]
fn real_nitro_bills_match() {
    let (mut sizer, mut out, mut level0_wrong) = (Sizer::new(), Vec::new(), 0);
    for name in nitro::CAPTURES {
        let capture = nitro::load(name);
        assert_eq!(capture.level, LEVEL, "{name}");
        let len = sizer.compressed_len(&capture.envelope).unwrap();
        assert_eq!(nitro::units(len, capture.estimate), capture.units, "{name}");
        if let Some((billed, gas)) = capture.receipt {
            let price = Price { per_unit: capture.per_unit, gas };
            assert_eq!(poster_gas(len, price), billed, "{name}");
        }
        let level0 = oracle::compress(&capture.envelope, 0, false, &mut out);
        level0_wrong += u32::from(nitro::units(level0, capture.estimate) != capture.units);
    }
    assert!(level0_wrong > 0, "level 0 also fits, so this test proves nothing");
}

/// A truncated envelope must miss the recorded bill, and flipping any byte must move both
/// encoders together.
#[test]
fn wrong_envelopes_are_not_accepted() {
    let (mut sizer, mut out) = (Sizer::new(), Vec::new());
    let capture = nitro::load("native-transfer");
    let cut = &capture.envelope[..capture.envelope.len() - 32];
    assert_ne!(nitro::units(sizer.compressed_len(cut).unwrap(), false), capture.units);
    let mut flipped = capture.envelope.clone();
    for i in 0..flipped.len() {
        flipped[i] ^= 0x5a;
        check(&mut sizer, &flipped, &mut out, "flipped");
        flipped[i] ^= 0x5a;
    }
}
