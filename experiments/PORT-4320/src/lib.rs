//! Exact length of Nitro's level-1 Brotli output, without producing the output.
//!
//! Arbitrum bills L1 data by `16 * len(brotli(tx))`; the bytes themselves are thrown away.
//! At level 1 the length is a function of three histograms (literals, commands, distances),
//! so [`Sizer`] keeps the encoder's match decisions and prefix-code lengths and drops the
//! command buffer, the code words, the bit writer and every allocation.
//!
//! The match heuristics below must equal Google Brotli's two-pass fragment compressor
//! decision for decision, including its quirks: one byte of difference is a wrong bill.
//! `tests/oracle.rs` checks that against the C encoder Nitro pins.

/// Level from which ArbOS 20 and later price data (`SetBrotliCompressionLevel(1)`).
pub const LEVEL: u32 = 1;
/// Largest input accepted; one Brotli window. Nitro rejects transactions far below this.
pub const MAX_INPUT: usize = 1 << 22;

const BLOCK: usize = 1 << 17;
const MARGIN: usize = 16;
const MAX_DISTANCE: usize = (1 << 18) - 16;
const MUL: u64 = 0x1E35_A7BD;

/// Extra bits carried by each of the 64 command and 64 distance codes.
const EXTRA: [u8; 128] = extra_bits();
/// The 64 command codes ordered by their symbol in Brotli's 704-symbol alphabet.
const ALPHABET: [(u16, u8); 63] = alphabet();

const fn extra_bits() -> [u8; 128] {
    let long: [u8; 24] = [
        0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24,
    ];
    let mut out = [0; 128];
    let mut i = 0;
    while i < 24 {
        out[i] = long[i];
        // Copy codes shift the insert ladder by two and end at 10 and 24 bits.
        out[40 + i] = if i < 8 {
            0
        } else if i == 23 {
            24
        } else {
            long[i - 2]
        };
        i += 1;
    }
    i = 0;
    while i < 8 {
        out[32 + i] = (i / 2 + 1) as u8;
        i += 1;
    }
    i = 0;
    while i < 48 {
        out[80 + i] = (i / 2 + 1) as u8;
        i += 1;
    }
    out
}

const fn alphabet() -> [(u16, u8); 63] {
    let mut at = [u16::MAX; 64];
    let mut i = 0;
    while i < 8 {
        at[24 + i] = i as u16;
        at[32 + i] = 64 + i as u16;
        at[40 + i] = 128 + i as u16;
        at[48 + i] = 192 + i as u16;
        at[56 + i] = 384 + i as u16;
        at[i] = 128 + 8 * i as u16;
        at[8 + i] = 256 + 8 * i as u16;
        at[16 + i] = 448 + 8 * i as u16;
        i += 1;
    }
    // Code 40 (copy length 2) shares symbol 128 with code 0 and is never emitted.
    let mut out = [(0, 0); 63];
    let mut n = 0;
    let mut symbol = 0;
    while symbol < 704 {
        let mut code = 0;
        while code < 64 {
            if code != 40 && at[code] == symbol {
                out[n] = (symbol, code as u8);
                n += 1;
            }
            code += 1;
        }
        symbol += 1;
    }
    out
}

/// Reusable scratch space. One per thread; about 512 KiB, touched only as inputs need it.
pub struct Sizer {
    /// Position + `epoch`; anything below `epoch` is from an earlier call and reads as 0.
    table: Box<[u32]>,
    epoch: u32,
    /// Length of the previous input, so the next epoch clears every stored position.
    used: u32,
    literals: [u32; 256],
    codes: [u32; 128],
}

impl Default for Sizer {
    fn default() -> Self {
        Self::new()
    }
}

impl Sizer {
    pub fn new() -> Self {
        Self {
            table: vec![0; 1 << 17].into_boxed_slice(),
            epoch: 0,
            used: 0,
            literals: [0; 256],
            codes: [0; 128],
        }
    }

    /// `len(brotli(input, level = 1, window = 22))`, or `None` above [`MAX_INPUT`].
    pub fn compressed_len(&mut self, input: &[u8]) -> Option<usize> {
        if input.len() > MAX_INPUT {
            return None;
        }
        self.epoch += self.used;
        if self.epoch > u32::MAX - 2 * MAX_INPUT as u32 {
            self.table.fill(0);
            self.epoch = 0;
        }
        self.used = input.len() as u32;
        let bits = input.len().clamp(256, 1 << 17).next_power_of_two().ilog2();
        const WINDOW_BITS: usize = 4;
        let mut at = WINDOW_BITS;
        let mut start = 0;
        while start < input.len() {
            let end = input.len().min(start + BLOCK);
            if bits <= 15 {
                self.scan::<4>(input, start, end, bits);
            } else {
                self.scan::<6>(input, start, end, bits);
            }
            let size = end - start;
            if self.worth_compressing(&input[start..end]) {
                at += block_header(size) + 13;
                at += literal_bits(&self.literals) + command_bits(&mut self.codes);
            } else {
                at = raw_block(at, size);
            }
            start = end;
        }
        if at - WINDOW_BITS > 31 + 8 * input.len() {
            at = raw_block(WINDOW_BITS, input.len());
        }
        // An empty last block (two bits), then padding to a byte.
        Some((at + 2).div_ceil(8))
    }

    /// Run the match finder over one block, leaving only histograms behind.
    fn scan<const MIN: usize>(&mut self, data: &[u8], start: usize, end: usize, bits: u32) {
        self.literals = [0; 256];
        self.codes = [0; 128];
        let Self {
            table,
            epoch,
            literals,
            codes,
            ..
        } = self;
        let epoch = *epoch;
        let shift = 64 - bits;
        // Never truncates: the caller sizes `bits` to at most the table's 17.
        let table: &mut [u32; 1 << 17] = (&mut table[..]).try_into().expect("fixed table size");
        let slot = |word: u64| ((word << (64 - 8 * MIN)).wrapping_mul(MUL) >> shift) as usize & 0x1FFFF;
        let same = |a: usize, b: usize| (load(data, a) ^ load(data, b)) << (64 - 8 * MIN) == 0;
        let mut emitted = start;

        if end - start >= MARGIN {
            let limit = start + (end - start - MIN).min(data.len() - start - MARGIN);
            let mut last = 0; // last copy distance; 0 before the first copy
            let mut pos = start + 1;
            'search: loop {
                let mut skip = 32;
                let mut next = pos;
                let mut hash = slot(load(data, pos));
                let mut found;
                loop {
                    let here = hash;
                    pos = next;
                    next = pos + (skip >> 5);
                    skip += 1;
                    if next > limit {
                        break 'search;
                    }
                    hash = slot(load(data, next));
                    let previous = table[here].saturating_sub(epoch) as usize;
                    table[here] = pos as u32 + epoch;
                    found = if last != 0 && same(pos, pos - last) {
                        pos - last
                    } else {
                        previous
                    };
                    if same(pos, found) && pos - found <= MAX_DISTANCE {
                        break;
                    }
                }

                let copied = MIN + matching(data, found + MIN, pos + MIN, end);
                codes[insert_code(pos - emitted)] += 1;
                for &byte in &data[emitted..pos] {
                    literals[byte as usize] += 1;
                }
                let distance = pos - found;
                codes[if distance == last { 64 } else { distance_code(distance) }] += 1;
                last = distance;
                let (code, repeat) = repeat_copy_code(copied);
                codes[code] += 1;
                codes[64] += repeat as u32;
                pos += copied;
                emitted = pos;
                let mut after_literals = true;

                loop {
                    if pos >= limit {
                        break 'search;
                    }
                    // Index a few positions inside the copy, then probe right after it.
                    let mut put = |word: u64, at: usize| table[slot(word)] = at as u32 + epoch;
                    if MIN == 4 {
                        let word = load(data, pos - 3);
                        put(word, pos - 3);
                        put(word >> 8, pos - 2);
                        // The C encoder hashes offset 0 a second time after an insert+copy.
                        put(if after_literals { word } else { word >> 16 }, pos - 1);
                    } else {
                        let word = load(data, pos - 5);
                        put(word, pos - 5);
                        put(word >> 8, pos - 4);
                        put(word >> 16, pos - 3);
                        let word = load(data, pos - 2);
                        put(word, pos - 2);
                        put(word >> 8, pos - 1);
                    }
                    let here = slot(load(data, pos));
                    let found = table[here].saturating_sub(epoch) as usize;
                    table[here] = pos as u32 + epoch;
                    if pos - found > MAX_DISTANCE || !same(pos, found) {
                        break;
                    }
                    let copied = MIN + matching(data, found + MIN, pos + MIN, end);
                    last = pos - found;
                    codes[copy_code(copied)] += 1;
                    codes[distance_code(last)] += 1;
                    pos += copied;
                    emitted = pos;
                    after_literals = false;
                }
                pos += 1;
            }
        }
        if emitted < end {
            codes[insert_code(end - emitted)] += 1;
            for &byte in &data[emitted..end] {
                literals[byte as usize] += 1;
            }
        }
    }

    /// Brotli stores a block raw when matches cover under 2% and sampled bytes look random.
    fn worth_compressing(&self, block: &[u8]) -> bool {
        const RATIO: f64 = 0.98;
        const STRIDE: usize = 43;
        let size = block.len() as f64;
        let literals: u32 = self.literals.iter().sum();
        if f64::from(literals) < RATIO * size {
            return true;
        }
        let mut sample = [0u32; 256];
        for &byte in block.iter().step_by(STRIDE) {
            sample[byte as usize] += 1;
        }
        let total: u32 = sample.iter().sum();
        let mut entropy = 0.0;
        for n in sample {
            entropy -= f64::from(n) * log2(n);
        }
        entropy += f64::from(total) * log2(total);
        entropy.max(f64::from(total)) < size * 8.0 * RATIO / STRIDE as f64
    }
}

/// The C encoder reads small logarithms from a table of `float` constants.
fn log2(n: u32) -> f64 {
    match n {
        0 => 0.0,
        1..256 => f64::from(f64::from(n).log2() as f32),
        _ => f64::from(n).log2(),
    }
}

#[inline(always)]
fn load(data: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(data[at..at + 8].try_into().expect("eight bytes"))
}

/// Common prefix length of `data[a..]` and `data[b..end]`, with `a < b`.
#[inline]
fn matching(data: &[u8], a: usize, b: usize, end: usize) -> usize {
    let mut n = 0;
    while b + n + 8 <= end {
        let diff = load(data, a + n) ^ load(data, b + n);
        if diff != 0 {
            return n + (diff.trailing_zeros() / 8) as usize;
        }
        n += 8;
    }
    while b + n < end && data[a + n] == data[b + n] {
        n += 1;
    }
    n
}

/// Two codes per power of two: the code's bucket for `tail`, as `2 * bits + top bit`.
#[inline(always)]
fn half_octave(tail: usize) -> usize {
    let bits = tail.ilog2() as usize - 1;
    2 * bits + (tail >> bits)
}

#[inline(always)]
fn insert_code(n: usize) -> usize {
    match n {
        0..6 => n,
        6..130 => half_octave(n - 2) + 2,
        130..2114 => (n - 66).ilog2() as usize + 10,
        2114..6210 => 21,
        6210..22594 => 22,
        _ => 23,
    }
}

#[inline(always)]
fn copy_code(n: usize) -> usize {
    match n {
        0..10 => n + 38,
        10..134 => half_octave(n - 6) + 44,
        134..2118 => (n - 70).ilog2() as usize + 52,
        _ => 63,
    }
}

/// Copy at the last distance; long copies also spend an explicit "same distance" code.
#[inline(always)]
fn repeat_copy_code(n: usize) -> (usize, bool) {
    match n {
        0..12 => (n + 20, false),
        12..72 => (half_octave(n - 8) + 28, false),
        72..136 => (((n - 8) >> 5) + 54, true),
        136..2120 => ((n - 72).ilog2() as usize + 52, true),
        _ => (63, true),
    }
}

#[inline(always)]
fn distance_code(n: usize) -> usize {
    half_octave(n + 3) + 76
}

fn block_header(size: usize) -> usize {
    let nibbles = match size {
        0..=0x1_0000 => 4,
        0x1_0001..=0x10_0000 => 5,
        _ => 6,
    };
    1 + 2 + 4 * nibbles + 1
}

fn raw_block(at: usize, size: usize) -> usize {
    (at + block_header(size)).next_multiple_of(8) + 8 * size
}

/// How Brotli orders tree leaves that have equal counts.
#[derive(Clone, Copy, PartialEq)]
enum Ties {
    /// Command, distance and code-length trees: higher symbol first.
    Symbol,
    /// Literal tree: wherever its unstable shell sort happens to leave them.
    ShellSort,
}

/// Collect the nonzero counts as `count << 9 | (511 - symbol)`, highest symbol first.
/// Counts are at most 2^17, so keys fit in 32 bits.
#[inline(always)]
fn collect(counts: &[u32], keys: &mut [u32]) -> usize {
    let mut n = 0;
    for (symbol, &count) in counts.iter().enumerate().rev() {
        keys[n] = count << 9 | (511 - symbol as u32);
        n += usize::from(count != 0);
    }
    n
}

/// Length-limited Huffman code lengths, equal to Brotli's including tie-breaking.
/// Returns the bits those lengths spend on `keys`. `N` must exceed the alphabet size.
fn code_lengths<const N: usize>(keys: &[u32], limit: u8, ties: Ties, depth: &mut [u8]) -> usize {
    let n = keys.len();
    let symbol = |key: u32| 511 - (key & 511) as usize;
    if n == 1 {
        depth[symbol(keys[0])] = 1;
        return (keys[0] >> 9) as usize;
    }
    let mut floor = 1;
    loop {
        // Brotli flattens too-deep trees by raising small counts to a growing floor.
        let mut leaves = [u32::MAX; N];
        for (leaf, key) in leaves.iter_mut().zip(keys) {
            *leaf = (key >> 9).max(floor) << 9 | key & 511;
        }
        match ties {
            Ties::Symbol => leaves[..n].sort_unstable(),
            Ties::ShellSort => shell_sort(&mut leaves[..n]),
        }
        // Two-queue merge. Counts repeat a lot, so these branches predict well.
        let mut weight = [u32::MAX; N];
        let mut leaf_parent = [0u8; N];
        let mut inner_parent = [0u8; N];
        let (mut leaf, mut inner) = (0, 0);
        let mut bits = 0;
        for node in 0..n - 1 {
            let mut sum = 0;
            for _ in 0..2 {
                // A leaf wins ties; inner nodes not made yet read as "infinite".
                if leaf < n && leaves[leaf] >> 9 <= weight[inner] {
                    sum += leaves[leaf] >> 9;
                    leaf_parent[leaf] = node as u8;
                    leaf += 1;
                } else {
                    sum += weight[inner];
                    inner_parent[inner] = node as u8;
                    inner += 1;
                }
            }
            weight[node] = sum;
            bits += sum as usize;
        }
        let mut level = [0u8; N];
        for node in (0..n - 2).rev() {
            level[node] = level[inner_parent[node] as usize] + 1;
        }
        // Leaves come out deepest first.
        if level[leaf_parent[0] as usize] < limit {
            for (&key, &up) in leaves[..n].iter().zip(&leaf_parent) {
                depth[symbol(key)] = level[up as usize] + 1;
            }
            if floor > 1 {
                let spent = |key: &u32| (key >> 9) as usize * depth[symbol(*key)] as usize;
                bits = keys.iter().map(spent).sum();
            }
            return bits;
        }
        floor *= 2;
    }
}

/// Sort by count alone. The gaps matter: they decide the final order of equal counts, and
/// through it which literals get the shorter codes.
fn shell_sort(keys: &mut [u32]) {
    let gaps: &[usize] = match keys.len() {
        0..13 => &[1],
        13..57 => &[23, 10, 4, 1],
        _ => &[132, 57, 23, 10, 4, 1],
    };
    for &gap in gaps {
        for i in gap..keys.len() {
            let key = keys[i];
            let mut j = i;
            while j >= gap && key >> 9 < keys[j - gap] >> 9 {
                keys[j] = keys[j - gap];
                j -= gap;
            }
            keys[j] = key;
        }
    }
}

/// Cost of a run of absent literals, by length.
const ABSENT: [u8; 257] = {
    let mut out = [21; 257];
    let mut n = 0;
    while n < 75 {
        out[n] = match n {
            0 => 0,
            1 => 4,
            2 => 8,
            3..=10 => 7,
            11 => 11,
            _ => 14,
        };
        n += 1;
    }
    out
};

/// Cost of repeating the previous code length, by whether it is 13 or more, then length.
const REPEAT: [[u8; 257]; 2] = {
    let mut out = [[24; 257]; 2];
    let mut n = 0;
    while n < 87 {
        let (short, long) = match n {
            0..3 => (4 * n as u8, 5 * n as u8),
            3..7 => (6, 6),
            7..23 => (12, 12),
            _ => (18, 18),
        };
        out[0][n] = short;
        out[1][n] = long;
        n += 1;
    }
    out
};

/// Bits for the literal prefix code plus every literal.
fn literal_bits(counts: &[u32; 256]) -> usize {
    let mut keys = [0u32; 256];
    let n = collect(counts, &mut keys);
    if n <= 1 {
        return 4 + 8;
    }
    // One spare entry, so that the last run ends in a change of value.
    let mut depth = [0u8; 264];
    let data = code_lengths::<257>(&keys[..n], 14, Ties::ShellSort, &mut depth);
    if n <= 4 {
        return data + 4 + 8 * n + usize::from(n == 4);
    }

    // A fixed 40-bit code describes the code lengths, which are run-length coded.
    let length = 512 - (keys[0] & 511) as usize;
    depth[length] = 0xff;
    let mut bits = data + 40;
    let mut previous = 8;
    let mut start = 0;
    for base in (0..256).step_by(8) {
        // One bit for each position whose successor differs.
        const LOW: u64 = 0x7f7f_7f7f_7f7f_7f7f;
        let diff = load(&depth, base) ^ load(&depth, base + 1);
        let high = ((diff & LOW) + LOW | diff) & !LOW;
        let mut ends = (high >> 7).wrapping_mul(0x0102_0408_1020_4080) >> 56;
        while ends != 0 {
            let end = base + ends.trailing_zeros() as usize + 1;
            ends &= ends - 1;
            if end > length {
                break;
            }
            let value = depth[end - 1];
            let run = end - start;
            start = end;
            let (absent, long) = (value == 0, value >= 13);
            let fresh = usize::from(value != previous);
            let coded = fresh * (4 + usize::from(long))
                + REPEAT[usize::from(long)][run - fresh] as usize;
            bits += if absent { ABSENT[run] as usize } else { coded };
            previous = if absent { previous } else { value };
        }
    }
    bits
}

/// Bits for the command and distance prefix codes plus every command and its extra bits.
fn command_bits(codes: &mut [u32; 128]) -> usize {
    let extra: usize = codes.iter().zip(&EXTRA).map(|(&n, &e)| n as usize * e as usize).sum();
    // Brotli seeds four codes so both trees always have at least two symbols.
    const SEEDS: [usize; 4] = [1, 2, 64, 84];
    for seed in SEEDS {
        codes[seed] += 1;
    }
    let mut depth = [0u8; 128];
    let (commands, distances) = depth.split_at_mut(64);
    let mut data = extra;
    for (counts, depth, limit) in [(&codes[..64], &mut *commands, 15), (&codes[64..], &mut *distances, 14)] {
        let mut keys = [0u32; 64];
        let n = collect(counts, &mut keys);
        data += code_lengths::<65>(&keys[..n], limit, Ties::Symbol, depth);
    }
    // The seeds shape the trees but are never written.
    data -= SEEDS.iter().map(|&s| depth[s] as usize).sum::<usize>();
    let commands = ALPHABET.iter().map(|&(at, code)| (at as usize, depth[code as usize]));
    let distances = depth[64..].iter().copied().enumerate();
    data + tree_bits(commands) + tree_bits(distances)
}

/// Bits to describe a sparse code-length table, given `(symbol, length)` in symbol order.
fn tree_bits(entries: impl Iterator<Item = (usize, u8)>) -> usize {
    // Runs of equal length, zeros included; trailing zeros are dropped.
    let mut runs = [(0u8, 0usize); 128];
    let mut n = 0;
    let mut end = 0;
    for (at, value) in entries.filter(|e| e.1 != 0) {
        if at > end {
            runs[n] = (0, at - end);
            n += 1;
        }
        if at == end && n > 0 && runs[n - 1].0 == value {
            runs[n - 1].1 += 1;
        } else {
            runs[n] = (value, 1);
            n += 1;
        }
        end = at + 1;
    }
    let runs = &runs[..n];

    // Run-length codes are used per class only when they cover enough symbols.
    let pays = |zero: bool, min: usize| {
        let long = runs.iter().filter(|r| (r.0 == 0) == zero && r.1 >= min);
        let (count, total) = long.fold((1, 0), |acc, r| (acc.0 + 1, acc.1 + r.1));
        total > 2 * count
    };
    let (rle_zero, rle_other) = (pays(true, 3), pays(false, 4));

    const COPY: usize = 16;
    const ZEROS: usize = 17;
    let mut seen = [0u32; 18];
    let mut previous = 8;
    for &(value, run) in runs {
        let mut run = run;
        let symbol = value as usize;
        let (packed, radix, repeat, literal) = if value == 0 {
            (rle_zero, 3, ZEROS, 11)
        } else {
            (rle_other, 2, COPY, 7)
        };
        if !packed {
            seen[symbol] += run as u32;
            previous = if value == 0 { previous } else { value };
            continue;
        }
        if value != 0 && value != previous {
            seen[symbol] += 1;
            run -= 1;
        }
        if value != 0 {
            previous = value;
        }
        if run == literal {
            seen[symbol] += 1;
            run -= 1;
        }
        if run < 3 {
            seen[symbol] += run as u32;
            continue;
        }
        run -= 3;
        loop {
            seen[repeat] += 1;
            run >>= radix;
            if run == 0 {
                break;
            }
            run -= 1;
        }
    }

    let mut keys = [0u32; 18];
    let n = collect(&seen, &mut keys);
    let mut depth = [0u8; 18];
    let mut bits = 2 + code_lengths::<19>(&keys[..n], 5, Ties::Symbol, &mut depth);
    if n == 1 {
        bits = 2; // a lone symbol is implied
    }

    // Those lengths are stored in this order with a fixed code of 2 to 4 bits.
    const ORDER: [usize; 18] = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15];
    const COST: [usize; 6] = [2, 4, 3, 2, 2, 4];
    let stored = if n > 1 {
        ORDER.iter().rposition(|&s| depth[s] != 0).map_or(0, |i| i + 1)
    } else {
        18
    };
    let skipped = match ORDER.map(|s| depth[s]) {
        [0, 0, 0, ..] => 3,
        [0, 0, ..] => 2,
        _ => 0,
    };
    for &s in &ORDER[skipped..stored] {
        bits += COST[depth[s] as usize];
    }
    bits + 2 * seen[COPY] as usize + 3 * seen[ZEROS] as usize
}

/// ArbOS pricing inputs that the poster charge depends on.
#[derive(Clone, Copy, Debug)]
pub struct Price {
    /// `L1PricingState.PricePerUnit`, in wei per calldata unit.
    pub per_unit: u128,
    /// Gas price the transaction pays, in wei.
    pub gas: u128,
}

/// Nitro `GetPosterGas` for `compressed` bytes: 16 units a byte, rounded down to whole gas.
pub fn poster_gas(compressed: usize, price: Price) -> u64 {
    if price.gas == 0 {
        return 0;
    }
    let cost = (compressed as u128 * 16).saturating_mul(price.per_unit);
    u64::try_from(cost / price.gas).unwrap_or(u64::MAX)
}

/// The vendored C encoder, as ground truth and as the baseline to beat.
pub mod oracle {
    unsafe extern "C" {
        fn port4320_brotli_len(
            input: *const u8,
            length: usize,
            level: u32,
            pooled: i32,
            output: *mut u8,
            capacity: usize,
            size: *mut usize,
        ) -> i32;
    }

    /// Compress into `output` (grown as needed) and return the length.
    pub fn compress(input: &[u8], level: u32, pooled: bool, output: &mut Vec<u8>) -> usize {
        let capacity = 2 * input.len() + 1024;
        if output.len() < capacity {
            output.resize(capacity, 0);
        }
        let mut size = 0;
        // SAFETY: both slices outlive the call and the C side honours `capacity`.
        let ok = unsafe {
            port4320_brotli_len(
                input.as_ptr(),
                input.len(),
                level,
                pooled.into(),
                output.as_mut_ptr(),
                output.len(),
                &mut size,
            )
        };
        assert_ne!(ok, 0, "Brotli failed on {} bytes", input.len());
        size
    }
}

/// Deterministic transaction-shaped inputs for tests and benchmarks.
pub mod corpus;
pub mod nitro;
