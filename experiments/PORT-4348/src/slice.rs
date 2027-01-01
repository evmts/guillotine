//! Coverage slicing: keep the basic blocks a contract has been seen to execute, blank the rest.
//!
//! The slice has the same length as the original, so `PC` and `CODESIZE` are unchanged, and
//! `CODECOPY` reads the original through the interpreter frame. Execution of the slice equals
//! execution of the original until control first enters a blanked block. There the slice halts
//! exceptionally, because a blanked block holds only `INVALID` and is no longer a jump target.
//! The executor discards the whole transaction on any exceptional halt inside a slice.

const JUMP: u8 = 0x56;
const JUMPI: u8 = 0x57;
const JUMPDEST: u8 = 0x5b;
pub const BLANK: u8 = 0xfe;

/// Program counters seen by the profiling interpreter.
#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub struct Coverage {
    bits: Vec<u64>,
}

impl Coverage {
    pub fn new(len: usize) -> Self {
        // One spare position: the interpreter runs an implicit STOP one past the end.
        Self { bits: vec![0; len / 64 + 1] }
    }

    #[inline(always)]
    pub fn mark(&mut self, pc: usize) {
        if let Some(word) = self.bits.get_mut(pc / 64) {
            *word |= 1 << (pc % 64);
        }
    }

    pub fn any(&self, range: std::ops::Range<usize>) -> bool {
        range.into_iter().any(|pc| self.bits.get(pc / 64).is_some_and(|w| w >> (pc % 64) & 1 == 1))
    }
}

/// Half-open byte ranges of the basic blocks, in order, covering all of `code`.
pub fn blocks(code: &[u8]) -> Vec<std::ops::Range<usize>> {
    let mut out = Vec::new();
    let (mut start, mut pc) = (0, 0);
    while pc < code.len() {
        let op = code[pc];
        if op == JUMPDEST && pc > start {
            out.push(start..pc);
            start = pc;
        }
        pc += 1 + if (0x60..=0x7f).contains(&op) { op as usize - 0x5f } else { 0 };
        // STOP, JUMP, JUMPI, RETURN, REVERT, INVALID, SELFDESTRUCT
        if matches!(op, 0x00 | JUMP | JUMPI | 0xf3 | 0xfd | 0xfe | 0xff) {
            out.push(start..pc);
            start = pc;
        }
    }
    if start < code.len() {
        out.push(start..code.len());
    }
    out
}

#[derive(Clone, Debug)]
pub struct Slice {
    pub code: Vec<u8>,
    pub hot_blocks: usize,
    pub blocks: usize,
    pub hot_bytes: usize,
}

pub fn slice(code: &[u8], seen: &Coverage) -> Slice {
    let ranges = blocks(code);
    let mut out = Slice { code: vec![BLANK; code.len()], hot_blocks: 0, blocks: ranges.len(), hot_bytes: 0 };
    for r in ranges {
        if seen.any(r.clone()) {
            out.hot_blocks += 1;
            out.hot_bytes += r.len();
            out.code[r.clone()].copy_from_slice(&code[r]);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    // PUSH1 6 JUMPI | PUSH1 0x5b STOP | JUMPDEST PUSH1 1 STOP
    const CODE: &[u8] = &[0x60, 0x06, 0x57, 0x60, 0x5b, 0x00, 0x5b, 0x60, 0x01, 0x00];

    #[test]
    fn blocks_partition_code_and_ignore_push_data() {
        assert_eq!(blocks(CODE), vec![0..3, 3..6, 6..10]);
        assert_eq!(blocks(&[]), vec![]);
        assert_eq!(blocks(&[0x7f, 0x5b]), vec![0..2], "truncated push must stay in bounds");
        assert_eq!(blocks(&[0x5b, 0x5b]), vec![0..1, 1..2]);
    }

    #[test]
    fn slice_keeps_only_seen_blocks_and_length() {
        let mut seen = Coverage::new(CODE.len());
        seen.mark(0);
        seen.mark(7);
        let s = slice(CODE, &seen);
        assert_eq!(s.code, [0x60, 0x06, 0x57, 0xfe, 0xfe, 0xfe, 0x5b, 0x60, 0x01, 0x00]);
        assert_eq!((s.hot_blocks, s.blocks, s.hot_bytes), (2, 3, 7));
    }

    #[test]
    fn full_coverage_is_identity_and_none_is_blank() {
        let mut seen = Coverage::new(CODE.len());
        assert!(slice(CODE, &seen).code.iter().all(|&b| b == BLANK));
        (0..CODE.len()).for_each(|pc| seen.mark(pc));
        assert_eq!(slice(CODE, &seen).code, CODE);
    }

    #[test]
    fn marking_out_of_range_is_ignored() {
        let mut seen = Coverage::new(4);
        seen.mark(10_000);
        assert_eq!(seen, Coverage::new(4));
    }
}
