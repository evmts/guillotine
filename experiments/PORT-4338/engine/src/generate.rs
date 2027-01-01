//! Seeded World Chain blocks. Same seed and index, same block, on every machine.

use crate::{
    engine::upfront_extra,
    scenario::{Acct, L1_BLOCK, Scenario, Stmt, Tx, addr_low},
};
use op_revm::revm::primitives::{Address, U256};

pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64, index: u64) -> Self {
        let mut r = Self(seed ^ index.wrapping_mul(0xd134_2543_de82_ef95));
        r.next();
        r
    }
    /// SplitMix64.
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }
    pub fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.below(100) < percent
    }
    /// Uniform in magnitude: every bit length up to `bits` is equally likely.
    fn log(&mut self, bits: u32) -> u64 {
        let n = self.below(u64::from(bits) + 1) as u32;
        if n == 0 { 0 } else { (self.next() >> (64 - n)) | 1 << (n - 1) }
    }
    fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| self.next() as u8).collect()
    }
}

pub const NUMBER: u64 = 38_610_629;
/// One second after Jovian activation on World Chain Mainnet, as in the original workloads.
pub const TIMESTAMP: u64 = 1_777_593_601;
pub const BLOCK_GAS: u64 = 280_000_000;
pub const ETHER: u128 = 1_000_000_000_000_000_000;

pub fn sender(i: u64) -> Address {
    addr_low(0xA1, 1 + i as u8)
}
pub fn contract(i: usize) -> Address {
    addr_low(0xC0, 1 + i as u8)
}

fn push(code: &mut Vec<u8>, v: U256) {
    let b = v.to_be_bytes::<32>();
    let lead = b.iter().take_while(|&&x| x == 0).count().min(31);
    code.push(0x60 + (31 - lead) as u8);
    code.extend_from_slice(&b[lead..]);
}

fn value(r: &mut Rng) -> U256 {
    match r.below(5) {
        0 => U256::ZERO,
        1 => U256::MAX,
        2 => U256::from(r.log(64)),
        3 => U256::from(1u64) << (r.below(256) as usize),
        _ => U256::from_be_slice(&r.bytes(32)),
    }
}

/// Code that leaves exactly one word on the stack.
fn expr(r: &mut Rng, depth: u32) -> Vec<u8> {
    let mut c = Vec::new();
    match r.below(if depth == 0 { 4 } else { 7 }) {
        0 => push(&mut c, value(r)),
        1 => c.extend([0x60, (r.below(5) * 32) as u8, 0x35]), // CALLDATALOAD
        2 => {
            // ADDRESS ORIGIN CALLER CALLVALUE CALLDATASIZE GASPRICE COINBASE TIMESTAMP NUMBER
            // GASLIMIT CHAINID SELFBALANCE BASEFEE MSIZE GAS RETURNDATASIZE
            let ops = [0x30, 0x32, 0x33, 0x34, 0x36, 0x3a, 0x41, 0x42, 0x43, 0x45, 0x46, 0x47, 0x48, 0x59, 0x5a, 0x3d];
            c.push(ops[r.below(ops.len() as u64) as usize]);
        }
        3 => c.extend([0x60, r.below(4) as u8, 0x54]), // SLOAD
        4 => {
            // BALANCE, EXTCODESIZE, EXTCODEHASH
            let who = match r.below(4) {
                0 => crate::scenario::SEQUENCER_VAULT,
                1 => contract(r.below(3) as usize),
                2 => sender(r.below(3)),
                _ => addr_low(0xEE, r.below(3) as u8),
            };
            c.push(0x73);
            c.extend_from_slice(who.as_slice());
            c.push([0x31, 0x3b, 0x3f][r.below(3) as usize]);
        }
        5 => {
            // ADD MUL SUB DIV SDIV MOD SMOD EXP SIGNEXTEND LT GT SLT SGT EQ AND OR XOR BYTE SHL SHR SAR
            let ops = [1, 2, 3, 4, 5, 6, 7, 0x0a, 0x0b, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d];
            c.extend(expr(r, depth - 1));
            c.extend(expr(r, depth - 1));
            c.push(ops[r.below(ops.len() as u64) as usize]);
        }
        _ => {
            for _ in 0..3 {
                c.extend(expr(r, depth - 1));
            }
            c.push(0x08 + r.below(2) as u8); // ADDMOD, MULMOD
        }
    }
    c
}

/// One statement of contract `me`. Calls only go to higher-numbered contracts, so call
/// graphs are acyclic.
fn stmt(r: &mut Rng, me: usize, nested: bool) -> Stmt {
    let mut c = Vec::new();
    match r.below(if nested { 9 } else { 11 }) {
        0 | 1 => {
            c.extend(expr(r, 2));
            c.extend([0x60, r.below(4) as u8, 0x55]);
        }
        2 => c.extend([0x5f, 0x60, r.below(4) as u8, 0x55]), // clear a slot, may refund
        3 => {
            c.extend(expr(r, 1));
            c.extend([0x60, (r.below(6) * 32) as u8, 0x52]); // MSTORE
        }
        4 => {
            // keccak256(mem[0..n]) into a slot
            c.extend([0x60, r.below(200) as u8, 0x5f, 0x20, 0x60, r.below(4) as u8, 0x55]);
        }
        5 => {
            let topics = r.below(3) as u8;
            (0..topics).for_each(|_| c.extend(expr(r, 0)));
            c.extend([0x60, r.below(100) as u8, 0x60, r.below(64) as u8, 0xa0 + topics]);
        }
        6 => {
            // TSTORE then persist what TLOAD of another slot sees
            c.extend(expr(r, 0));
            c.extend([0x60, r.below(2) as u8, 0x5d, 0x60, r.below(2) as u8, 0x5c, 0x60, r.below(4) as u8, 0x55]);
        }
        7 => {
            // STATICCALL to ecrecover, sha256, ripemd, identity or P256VERIFY
            let target = [1u16, 2, 3, 4, 0x100][r.below(5) as usize];
            c.extend([0x60, 0x40, 0x60, 0x80, 0x60, (r.below(6) * 32) as u8, 0x5f, 0x61, (target >> 8) as u8, target as u8]);
            c.extend([0x61, 0x27, 0x10, 0xfa, 0x60, r.below(4) as u8, 0x55]);
        }
        8 => {
            // CALL a later contract, an EOA or a fresh account; persist the result flag
            let to = if me < 2 && r.chance(70) { contract(me + 1 + r.below(2 - me as u64) as usize) } else { addr_low(0xEE, r.below(3) as u8) };
            let wei = if r.chance(40) { r.below(3) as u8 } else { 0 };
            c.extend([0x60, 0x20, 0x5f, 0x60, r.below(100) as u8, 0x5f, 0x60, wei, 0x73]);
            c.extend_from_slice(to.as_slice());
            if r.chance(60) { c.push(0x5a) } else { c.extend([0x61, 0x75, 0x30]) }
            c.extend([0xf1, 0x60, r.below(4) as u8, 0x55]);
        }
        9 => return Stmt::Loop(1 + r.below(40) as u8, (0..1 + r.below(2)).map(|_| stmt(r, me, true)).collect()),
        _ => {
            // CREATE a one-byte (STOP) contract with initcode PUSH1 1, PUSH0, RETURN
            c.extend([0x63, 0x60, 0x01, 0x5f, 0xf3, 0x5f, 0x52, 0x60, 0x04, 0x60, 0x1c, 0x60, r.below(2) as u8, 0xf0]);
            c.extend([0x60, r.below(4) as u8, 0x55]);
        }
    }
    Stmt::Raw(c)
}

fn body(r: &mut Rng, me: usize) -> Vec<Stmt> {
    let mut out: Vec<Stmt> = (0..1 + r.below(6)).map(|_| stmt(r, me, false)).collect();
    match r.below(8) {
        0 => out.push(Stmt::Raw(vec![0x60, r.below(70) as u8, 0x5f, 0xfd])), // REVERT
        1 => out.push(Stmt::Raw(vec![0xfe])),                                // INVALID
        2 | 3 => out.push(Stmt::Raw(vec![0x60, r.below(70) as u8, 0x5f, 0xf3])), // RETURN
        4 => {
            let mut c = vec![0x73];
            c.extend_from_slice(sender(0).as_slice());
            c.push(0xff); // SELFDESTRUCT
            out.push(Stmt::Raw(c));
        }
        _ => out.push(Stmt::Raw(vec![0x00])),
    }
    out
}

fn calldata(r: &mut Rng) -> Vec<u8> {
    let bits = if r.chance(5) { 15 } else { 11 };
    let n = r.log(bits) as usize;
    if r.chance(1) {
        // FastLZ only matches within 8,192 bytes: repeat one word around that distance.
        let gap = 8_150 + r.below(50) as usize;
        let tail = 32 + r.below(64) as usize;
        let mut c = r.bytes(gap + tail);
        c.copy_within(0..32, gap);
        return c;
    }
    match r.below(5) {
        0 => vec![],
        1 => r.bytes(n),
        2 => vec![0; n],
        3 => {
            let unit = 1 + r.below(300) as usize;
            r.bytes(unit).into_iter().cycle().take(n).collect()
        }
        // ABI-like: mostly zero words with short values
        _ => (0..n).map(|i| if i % 32 > 27 { r.next() as u8 } else { 0 }).collect(),
    }
}

pub fn l1_account(l1_base_fee: u64, base_scalar: u32, blob_fee: u64, blob_scalar: u32, op_scalar: u32, op_constant: u64) -> Acct {
    let w = |v: u64| U256::from(v);
    let scalars = (w(base_scalar.into()) << 96usize) | (w(blob_scalar.into()) << 64usize);
    let operator = (w(400) << 96usize) | (w(op_scalar.into()) << 64usize) | w(op_constant);
    Acct {
        addr: L1_BLOCK,
        nonce: 1,
        balance: U256::ZERO,
        code: vec![],
        slots: vec![(w(1), w(l1_base_fee)), (w(3), scalars), (w(7), w(blob_fee)), (w(8), operator)],
    }
}

pub fn block(seed: u64, index: u64) -> Scenario {
    let r = &mut Rng::new(seed, index);
    let l1 = match r.below(10) {
        0..=3 => l1_account(0x09ea_7c16, 8_697, 0x88_ae63, 906_223, 2 * r.below(2) as u32, 1_000 * r.below(2)),
        4 => l1_account(r.log(34), 0, r.log(34), 0, 0, 0),
        _ => l1_account(r.log(34), r.log(32) as u32, r.log(34), r.log(32) as u32, r.log(24) as u32, r.log(56)),
    };
    let base_fee = [500_000, r.log(34).max(1)][r.below(2) as usize];
    let mut accts = vec![l1];
    for i in 0..3 {
        accts.push(Acct { addr: sender(i), nonce: r.below(3), balance: U256::from(10_000 * ETHER), code: vec![], slots: vec![] });
    }
    for i in 0..3 {
        let slots = (0..4u64).filter(|_| r.next() & 1 == 1).collect::<Vec<_>>();
        let slots = slots.into_iter().map(|k| (U256::from(k), value(r))).filter(|s| !s.1.is_zero()).collect();
        accts.push(Acct { addr: contract(i), nonce: 1, balance: U256::from(r.below(4)), code: body(r, i), slots });
    }
    let mut sc = Scenario { number: NUMBER, timestamp: TIMESTAMP, gas_limit: BLOCK_GAS, base_fee, accts, txs: vec![] };

    let mut nonces: Vec<u64> = (1..4).map(|i| sc.accts[i].nonce).collect();
    for _ in 0..1 + r.below(8) {
        let who = r.below(3) as usize;
        let kind = [0, 1, 2, 2, 2, 2, 2, 0x7E][r.below(8) as usize];
        let create = r.chance(10);
        let input = if create {
            // Deploy a generated contract: PUSH2 n, DUP1, PUSH1 11, PUSH0, CODECOPY, PUSH0, RETURN
            let code = crate::scenario::compile(&body(r, 2));
            let mut c = vec![0x61, (code.len() >> 8) as u8, code.len() as u8, 0x80, 0x60, 0x0a, 0x5f, 0x39, 0x5f, 0xf3];
            c.extend(code);
            c
        } else {
            calldata(r)
        };
        let to = match r.below(10) {
            _ if create => None,
            0 => Some(addr_low(0xEE, r.below(3) as u8)),
            1 => Some(sender(r.below(3))),
            _ => Some(contract(r.below(3) as usize)),
        };
        let access = if (kind == 1 || kind == 2) && r.chance(25) {
            (0..1 + r.below(3)).map(|_| (contract(r.below(3) as usize), (0..r.below(3)).map(|_| U256::from(r.below(4))).collect())).collect()
        } else {
            vec![]
        };
        let room = [r.below(5_000), 30_000 + r.below(300_000), 2_000_000][r.below(3) as usize];
        let gas = 21_000 + 40 * input.len() as u64 + if create { 32_000 } else { 0 } + 9_000 * access.len() as u64 + room;
        let max_fee = base_fee + r.log(33);
        let tip = if kind == 2 { r.below(max_fee + 1) } else { 0 };
        let mut tx = Tx {
            kind,
            from: sender(who as u64),
            to,
            gas,
            nonce: nonces[who],
            max_fee,
            tip,
            value: U256::from([0, 0, r.log(60)][r.below(3) as usize]),
            mint: if kind == 0x7E { u128::from(r.log(63)) } else { 0 },
            input,
            access,
            signed: None,
        };
        let mut valid = true;
        if kind == 0x7E {
            tx.nonce = 0;
            if r.chance(15) {
                tx.value = U256::from(20_000 * ETHER); // unpayable: a failed deposit
            }
        } else if r.chance(12) {
            // Admission rules: each of these must be rejected and leave no trace.
            valid = false;
            match r.below(5) {
                0 => tx.nonce += 1,
                1 if tx.nonce > 0 => tx.nonce -= 1,
                2 => tx.max_fee = base_fee - 1,
                3 if kind == 2 => tx.tip = tx.max_fee + 1,
                _ => tx.gas = 21_000 - 1 + 4 * r.below(2) * u64::from(tx.input.is_empty()),
            }
            tx.tip = if tx.kind == 2 && tx.tip <= max_fee { tx.tip.min(tx.max_fee) } else { tx.tip };
            valid |= tx.gas >= 21_000 && tx.nonce == nonces[who] && tx.max_fee >= base_fee && tx.tip <= tx.max_fee;
        }
        if valid {
            nonces[who] += 1;
        }
        sc.txs.push(tx);
    }
    // Put one payer exactly on, or one wei below, the balance its transaction needs.
    if r.chance(25) && sc.txs[0].kind != 0x7E {
        let t = &sc.txs[0];
        let need = U256::from(t.gas) * U256::from(t.max_fee) + t.value + upfront_extra(&sc, t);
        let from = t.from;
        let short = U256::from(r.below(2));
        if let Some(a) = sc.accts.iter_mut().find(|a| a.addr == from) {
            a.balance = need.saturating_sub(short);
        }
    }
    sc
}
