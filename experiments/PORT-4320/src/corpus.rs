//! Deterministic inputs: ABI-shaped transactions, plus shapes chosen to stress the sizer.

/// SplitMix64.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n.max(1) as u64) as usize
    }

    pub fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| self.next() as u8).collect()
    }
}

fn rlp_header(short: u8, len: usize, out: &mut Vec<u8>) {
    if len < 56 {
        out.push(short + len as u8);
    } else {
        let size = len.to_be_bytes();
        let size = &size[size.iter().take_while(|b| **b == 0).count()..];
        out.push(short + 55 + size.len() as u8);
        out.extend_from_slice(size);
    }
}

fn rlp_bytes(data: &[u8], out: &mut Vec<u8>) {
    if data.len() != 1 || data[0] >= 0x80 {
        rlp_header(0x80, data.len(), out);
    }
    out.extend_from_slice(data);
}

fn rlp_int(n: u128, out: &mut Vec<u8>) {
    let bytes = n.to_be_bytes();
    rlp_bytes(&bytes[bytes.iter().take_while(|b| **b == 0).count()..], out);
}

/// An unsigned-hash-free view of an EIP-1559 transaction with an empty access list.
pub struct Tx<'a> {
    pub chain_id: u64,
    pub nonce: u64,
    pub tip: u128,
    pub max_fee: u128,
    pub gas: u64,
    pub to: [u8; 20],
    pub value: u128,
    pub data: &'a [u8],
    pub odd: bool,
    pub r: [u8; 32],
    pub s: [u8; 32],
}

impl Tx<'_> {
    /// `MarshalBinary`: the bytes Nitro compresses.
    pub fn envelope(&self) -> Vec<u8> {
        let mut body = Vec::with_capacity(self.data.len() + 160);
        rlp_int(self.chain_id.into(), &mut body);
        rlp_int(self.nonce.into(), &mut body);
        rlp_int(self.tip, &mut body);
        rlp_int(self.max_fee, &mut body);
        rlp_int(self.gas.into(), &mut body);
        rlp_bytes(&self.to, &mut body);
        rlp_int(self.value, &mut body);
        rlp_bytes(self.data, &mut body);
        body.push(0xc0);
        rlp_int(self.odd.into(), &mut body);
        for word in [&self.r, &self.s] {
            rlp_bytes(&word[word.iter().take_while(|b| **b == 0).count()..], &mut body);
        }
        let mut out = vec![2];
        rlp_header(0xc0, body.len(), &mut out);
        out.extend_from_slice(&body);
        out
    }
}

/// Selector plus `words` ABI words: small integers, addresses, flags, hashes, repeats.
pub fn calldata(rng: &mut Rng, words: usize) -> Vec<u8> {
    let mut data = rng.bytes(4);
    let known: Vec<_> = (0..4).map(|_| rng.bytes(20)).collect();
    for _ in 0..words {
        let mut word = vec![0; 32];
        match rng.below(8) {
            0..3 => {
                let n = rng.below(9);
                word[32 - n..].copy_from_slice(&rng.bytes(n));
            }
            3..5 => word[12..].copy_from_slice(&known[rng.below(4)]),
            5 => word[31] = rng.below(2) as u8,
            6 => word = rng.bytes(32),
            _ => word[30] = rng.below(8) as u8,
        }
        data.extend_from_slice(&word);
    }
    data
}

pub fn transaction(rng: &mut Rng, words: usize) -> Vec<u8> {
    let data = calldata(rng, words);
    Tx {
        chain_id: 42_161,
        nonce: rng.next() >> (24 + rng.below(40)),
        tip: 0,
        max_fee: 10_000_000 + rng.below(1 << 27) as u128,
        gas: 21_000 + rng.below(2_000_000) as u64,
        to: rng.bytes(20).try_into().unwrap(),
        value: if rng.below(4) == 0 { rng.next().into() } else { 0 },
        data: &data,
        odd: rng.below(2) == 1,
        r: rng.bytes(32).try_into().unwrap(),
        s: rng.bytes(32).try_into().unwrap(),
    }
    .envelope()
}

/// Inputs built to reach the rare branches: skewed alphabets, long runs, near-random data.
pub fn adversarial(rng: &mut Rng, len: usize) -> Vec<u8> {
    let mut data = Vec::with_capacity(len + 64);
    let alphabet = 1 + rng.below(256);
    let kind = rng.below(7);
    while data.len() < len {
        match kind {
            0 => data.push(rng.next() as u8),
            1 => data.push(rng.below(alphabet) as u8),
            // Geometric symbol counts force the length limits on both code trees.
            2 => data.push(rng.next().trailing_zeros() as u8),
            3 => {
                let (byte, run) = (rng.next() as u8, 1 + rng.below(3_000));
                data.resize(data.len() + run, byte);
            }
            4 if data.len() > 8 => {
                let from = rng.below(data.len());
                let run = (4 + rng.below(200)).min(data.len() - from);
                data.extend_from_within(from..from + run);
                let fresh = rng.below(12);
                data.extend(rng.bytes(fresh));
            }
            5 if data.len() > 8 && rng.below(30) == 0 => {
                let from = rng.below(data.len());
                let run = (4 + rng.below(40)).min(data.len() - from);
                data.extend_from_within(from..from + run);
            }
            6 => data.extend(calldata(rng, 8)),
            _ => data.push(rng.next() as u8),
        }
    }
    data.truncate(len);
    data
}
