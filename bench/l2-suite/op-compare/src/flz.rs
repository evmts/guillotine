//! Independent FastLZ length reference (same algorithm as op-geth's `FlzCompressLen`).
//! op-revm's public estimate is clamped, so it cannot verify lengths of 170 or less.

/// Returns the FastLZ-compressed length of `input`.
pub fn reference_len(input: &[u8]) -> u32 {
    let u24 = |i: usize| u32::from_le_bytes([input[i], input[i + 1], input[i + 2], 0]);
    let hash = |v: u32| (v.wrapping_mul(2_654_435_769) >> 19) as usize;
    let literals = |n: usize| 33 * (n / 32) + if n % 32 != 0 { n % 32 + 1 } else { 0 };
    let limit = input.len().saturating_sub(13);
    let mut table = [0usize; 8192];
    let (mut size, mut anchor, mut idx) = (0usize, 0usize, 2usize);
    while idx < limit {
        let mut candidate: usize;
        loop {
            let seq = u24(idx);
            candidate = std::mem::replace(&mut table[hash(seq)], idx);
            if idx >= limit || (idx - candidate < 8192 && seq == u24(candidate)) {
                break;
            }
            idx += 1;
        }
        // The reference algorithm also discards a match found at the last searchable index.
        if idx + 1 >= limit {
            break;
        }
        size += literals(idx - anchor);
        let max = limit + 6 - idx;
        let len = (0..max)
            .find(|&l| input[candidate + 3 + l] != input[idx + 3 + l])
            .map_or(max, |l| l + 1);
        size += 3 * ((len - 1) / 262) + if (len - 1) % 262 >= 6 { 3 } else { 2 };
        idx += len;
        for _ in 0..2 {
            table[hash(u24(idx))] = idx;
            idx += 1;
        }
        anchor = idx;
    }
    (size + literals(input.len() - anchor)) as u32
}
