//! Concolic tracer: executes one Arc transaction over the *deployed bytecode* while keeping,
//! next to every concrete word, the expression that produced it. Whatever the trace decided
//! from an input becomes a guard; everything else folds away. The result is a straight-line
//! residual program ([`Path`]) that is valid for every transaction whose guards hold.
//!
//! The tracer refuses (returns `Err`) rather than approximate: unknown opcodes, block context
//! reads, symbolic jumps or memory offsets, value transfers, creates and administrative
//! precompile calls all stay on the interpreter.

use crate::oracle::original::glue::{AUTHORITY, CONTROL, COINBASE, LOG_SYSTEM, TOKEN, revert_blob};
use revm::primitives::{Address, B256, HashMap, U256, b256, keccak256};
use std::rc::Rc;

pub type Id = u32;

/// A word: known now, or the value of a node.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum V {
    C(U256),
    N(Id),
}

/// A byte: known now, or big-endian byte `1` of node `0`.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum B {
    C(u8),
    N(Id, u8),
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Bin {
    Add,
    Mul,
    Sub,
    Div,
    Mod,
    Lt,
    Slt,
    Eq,
    And,
    Or,
    Xor,
    Shl,
    Shr,
}

#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub enum Op {
    /// Address input: 0 is the sender, 1.. are the `address` calldata arguments.
    Role(u8),
    /// Integer calldata argument by argument index.
    Arg(u8),
    Coinbase,
    /// Native balance of a role when the call starts (the sender's after the gas prepayment).
    Bal(u8),
    /// 1 when the role has nonce 0 and no code.
    Inert(u8),
    Load(Address, V),
    Bin(Bin, V, V),
    IsZero(V),
    Not(V),
    Keccak(Vec<V>),
    Bytes(Box<[B; 32]>),
    /// `GAS`. Only allowed to flow into a CALL gas argument.
    Gas,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Address,
    Uint,
}

#[derive(Clone, Debug)]
pub struct Node {
    pub op: Op,
    pub value: U256,
    pub bits: usize,
}

#[derive(Clone, Debug)]
pub struct LogT {
    pub address: Address,
    pub topics: Vec<V>,
    pub data: Vec<B>,
}

/// Residual program of one path.
#[derive(Clone, Debug)]
pub struct Path {
    pub selector: Option<[u8; 4]>,
    pub kinds: Vec<Kind>,
    pub nodes: Vec<Node>,
    pub guards: Vec<(Id, bool)>,
    /// Execution gas after the intrinsic charge, before refunds.
    pub gas: u64,
    /// Least gas after the intrinsic charge with which every step of the path succeeds.
    pub need: u64,
    pub refund: u64,
    pub success: bool,
    pub output: Vec<B>,
    pub logs: Vec<LogT>,
    pub balances: Vec<(u8, V)>,
    pub stores: Vec<(Address, V, V)>,
    /// EVM instructions the trace executed.
    pub steps: usize,
}

/// Concrete state the tracer reads.
pub trait View {
    fn code(&self, address: Address) -> Vec<u8>;
    fn storage(&self, address: Address, key: U256) -> U256;
    fn balance(&self, address: Address) -> U256;
    fn inert(&self, address: Address) -> bool;
}

/// `selector -> argument kinds` of the entry points worth compiling. A wrong entry cannot
/// produce a wrong receipt: the kinds only choose which words are inputs.
pub fn kinds(selector: [u8; 4]) -> Option<Vec<Kind>> {
    use Kind::{Address as A, Uint as U};
    Some(match selector {
        [0xa9, 0x05, 0x9c, 0xbb] => vec![A, U],    // transfer(address,uint256)
        [0x23, 0xb8, 0x72, 0xdd] => vec![A, A, U], // transferFrom(address,address,uint256)
        [0x09, 0x5e, 0xa7, 0xb3] => vec![A, U],    // approve(address,uint256)
        [0x70, 0xa0, 0x82, 0x31] => vec![A],       // balanceOf(address)
        _ => return None,
    })
}

pub fn eval(op: Bin, a: U256, b: U256) -> U256 {
    let flag = |x: bool| U256::from(u8::from(x));
    match op {
        Bin::Add => a.wrapping_add(b),
        Bin::Mul => a.wrapping_mul(b),
        Bin::Sub => a.wrapping_sub(b),
        Bin::Div => a.checked_div(b).unwrap_or(U256::ZERO),
        Bin::Mod => a.checked_rem(b).unwrap_or(U256::ZERO),
        Bin::Lt => flag(a < b),
        Bin::Slt => {
            let sign = U256::ONE << 255;
            flag((a ^ sign) < (b ^ sign))
        }
        Bin::Eq => flag(a == b),
        Bin::And => a & b,
        Bin::Or => a | b,
        Bin::Xor => a ^ b,
        Bin::Shl => if a < U256::from(256) { b << a.to::<usize>() } else { U256::ZERO },
        Bin::Shr => if a < U256::from(256) { b >> a.to::<usize>() } else { U256::ZERO },
    }
}

pub fn hash_words(words: &[U256]) -> U256 {
    let mut buf = Vec::with_capacity(words.len() * 32);
    for w in words {
        buf.extend_from_slice(&w.to_be_bytes::<32>());
    }
    U256::from_be_bytes(keccak256(&buf).0)
}

pub fn addr_word(a: Address) -> U256 {
    U256::from_be_bytes(a.into_word().0)
}

fn word_addr(w: U256) -> Address {
    Address::from_word(B256::from(w.to_be_bytes::<32>()))
}

type Res<T> = Result<T, String>;

#[derive(Clone)]
struct Slot {
    address: Address,
    key: V,
    orig: V,
    cur: V,
}

#[derive(Clone)]
struct Funds {
    role: u8,
    address: V,
    start: V,
    cur: V,
    inert: V,
}

/// The part of the trace a frame revert undoes.
#[derive(Clone)]
struct World {
    slots: Vec<Slot>,
    funds: Vec<Funds>,
    warm: Vec<V>,
    logs: Vec<LogT>,
    refund: i64,
}

struct Code {
    bytes: Vec<u8>,
    jump: Vec<bool>,
}

impl Code {
    fn new(bytes: Vec<u8>) -> Self {
        let mut jump = vec![false; bytes.len()];
        let mut pc = 0;
        while pc < bytes.len() {
            let op = bytes[pc];
            if op == 0x5b {
                jump[pc] = true;
            }
            if (0x60..=0x7f).contains(&op) {
                pc += usize::from(op - 0x5f);
            }
            pc += 1;
        }
        Self { bytes, jump }
    }
}

struct Tracer<'a, S: View> {
    view: &'a S,
    nodes: Vec<Node>,
    ids: HashMap<Op, Id>,
    known: HashMap<Id, bool>,
    guards: Vec<(Id, bool)>,
    world: World,
    gas: u64,
    /// `gas` when the running frame started, and the least gas that frame must start with.
    start: u64,
    need: u64,
    steps: usize,
}

const TRANSFER: B256 = b256!("ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef");
const MAX_STEPS: usize = 200_000;
const MAX_NODES: usize = 20_000;

impl<S: View> Tracer<'_, S> {
    fn val(&self, v: V) -> U256 {
        match v {
            V::C(c) => c,
            V::N(id) => self.nodes[id as usize].value,
        }
    }

    fn vals(&self, vs: &[V]) -> Vec<U256> {
        vs.iter().map(|v| self.val(*v)).collect()
    }

    fn byte(&self, b: B) -> u8 {
        match b {
            B::C(c) => c,
            B::N(id, i) => self.nodes[id as usize].value.to_be_bytes::<32>()[usize::from(i)],
        }
    }

    fn intern(&mut self, op: Op, value: U256, bits: usize) -> V {
        if let Some(id) = self.ids.get(&op) {
            return V::N(*id);
        }
        let id = self.nodes.len() as Id;
        self.nodes.push(Node { op: op.clone(), value, bits });
        self.ids.insert(op, id);
        V::N(id)
    }

    fn is_gas(&self, v: V) -> bool {
        matches!(v, V::N(id) if self.nodes[id as usize].op == Op::Gas)
    }

    fn explode(&self, v: V) -> [B; 32] {
        match v {
            V::C(c) => c.to_be_bytes::<32>().map(B::C),
            V::N(id) => {
                let node = &self.nodes[id as usize];
                if let Op::Bytes(bytes) = &node.op {
                    return **bytes;
                }
                let zero = 32 - node.bits.div_ceil(8);
                std::array::from_fn(|i| if i < zero { B::C(0) } else { B::N(id, i as u8) })
            }
        }
    }

    fn assemble(&mut self, bytes: [B; 32]) -> V {
        let mut first = None;
        let mut word = [0u8; 32];
        for (i, b) in bytes.iter().enumerate() {
            word[i] = self.byte(*b);
            if let (None, B::N(id, _)) = (first, *b) {
                first = Some(id);
            }
        }
        let value = U256::from_be_bytes(word);
        let Some(id) = first else {
            return V::C(value);
        };
        if self.explode(V::N(id)) == bytes {
            return V::N(id);
        }
        let zeros = bytes.iter().take_while(|b| **b == B::C(0)).count();
        self.intern(Op::Bytes(Box::new(bytes)), value, 256 - 8 * zeros)
    }

    fn bin(&mut self, op: Bin, a: V, b: V) -> Res<V> {
        if self.is_gas(a) || self.is_gas(b) {
            return Err("GAS used in arithmetic".into());
        }
        let value = eval(op, self.val(a), self.val(b));
        if let (V::C(_), V::C(_)) = (a, b) {
            return Ok(V::C(value));
        }
        // Byte-aligned masks, merges and shifts only move bytes around.
        match (op, a, b) {
            (Bin::And, V::C(m), x) | (Bin::And, x, V::C(m)) => {
                let mask = m.to_be_bytes::<32>();
                if mask.iter().all(|m| *m == 0 || *m == 0xff) {
                    let src = self.explode(x);
                    return Ok(self.assemble(std::array::from_fn(|i| if mask[i] == 0 { B::C(0) } else { src[i] })));
                }
            }
            (Bin::Or, x, y) => {
                let (x, y) = (self.explode(x), self.explode(y));
                if x.iter().zip(&y).all(|(x, y)| *x == B::C(0) || *y == B::C(0)) {
                    return Ok(self.assemble(std::array::from_fn(|i| if x[i] == B::C(0) { y[i] } else { x[i] })));
                }
            }
            (Bin::Shr | Bin::Shl, V::C(s), x) if s < U256::from(256) && s.to::<usize>() % 8 == 0 => {
                let (n, src) = (s.to::<usize>() / 8, self.explode(x));
                return Ok(self.assemble(std::array::from_fn(|i| {
                    let from = if op == Bin::Shr { i.checked_sub(n) } else { Some(i + n).filter(|j| *j < 32) };
                    from.map_or(B::C(0), |j| src[j])
                })));
            }
            (Bin::Div, x, V::C(d)) if d.is_power_of_two() && d.trailing_zeros() % 8 == 0 => {
                return self.bin(Bin::Shr, V::C(U256::from(d.trailing_zeros())), x);
            }
            (Bin::Eq, x, y) if x == y => return Ok(V::C(U256::ONE)),
            (Bin::Add, x, V::C(z)) | (Bin::Add, V::C(z), x) | (Bin::Sub, x, V::C(z)) if z.is_zero() => return Ok(x),
            _ => {}
        }
        // `Eq` is symmetric: order operands so both spellings share a node.
        let (a, b) = match (op, a, b) {
            (Bin::Eq, V::C(_), V::N(_)) => (b, a),
            (Bin::Eq, V::N(x), V::N(y)) if x > y => (b, a),
            _ => (a, b),
        };
        let bits = if matches!(op, Bin::Lt | Bin::Slt | Bin::Eq) { 1 } else { 256 };
        Ok(self.intern(Op::Bin(op, a, b), value, bits))
    }

    fn is_zero(&mut self, v: V) -> Res<V> {
        if self.is_gas(v) {
            return Err("GAS used in arithmetic".into());
        }
        let value = U256::from(u8::from(self.val(v).is_zero()));
        Ok(match v {
            V::C(_) => V::C(value),
            V::N(_) => self.intern(Op::IsZero(v), value, 1),
        })
    }

    fn keccak(&mut self, words: Vec<V>) -> V {
        let value = hash_words(&self.vals(&words));
        if words.iter().all(|w| matches!(w, V::C(_))) {
            return V::C(value);
        }
        self.intern(Op::Keccak(words), value, 256)
    }

    /// Branch on `v != 0`; a symbolic condition becomes a guard.
    fn decide(&mut self, v: V) -> bool {
        let id = match v {
            V::C(c) => return !c.is_zero(),
            V::N(id) => id,
        };
        if let Op::IsZero(inner) = self.nodes[id as usize].op {
            return !self.decide(inner);
        }
        let truth = !self.nodes[id as usize].value.is_zero();
        if self.known.insert(id, truth).is_none() {
            self.guards.push((id, truth));
        }
        truth
    }

    /// Decide `a == b`. Equality of hashes is decided on the preimages (keccak256 is treated
    /// as injective, the assumption Solidity storage layout itself rests on).
    fn same(&mut self, a: V, b: V) -> Res<bool> {
        if a == b {
            return Ok(true);
        }
        if let (V::N(x), V::N(y)) = (a, b)
            && let (Op::Keccak(p), Op::Keccak(q)) = (&self.nodes[x as usize].op, &self.nodes[y as usize].op)
            && p.len() == q.len()
        {
            let (p, q) = (p.clone(), q.clone());
            if p.iter().zip(&q).any(|(p, q)| matches!((p, q), (V::C(p), V::C(q)) if p != q)) {
                return Ok(false);
            }
            for (p, q) in p.into_iter().zip(q) {
                if !self.same(p, q)? {
                    return Ok(false);
                }
            }
            return Ok(true);
        }
        let eq = self.bin(Bin::Eq, a, b)?;
        Ok(self.decide(eq))
    }

    /// Pin a word that must be static (a call target): guard equality with today's value.
    fn pin(&mut self, v: V) -> Res<U256> {
        let c = self.val(v);
        self.same(v, V::C(c))?;
        Ok(c)
    }

    fn constant(&self, v: V, what: &str) -> Res<usize> {
        match v {
            V::C(c) if c < U256::from(1u64 << 24) => Ok(c.to()),
            _ => Err(format!("{what} is not a small constant")),
        }
    }

    fn touch(&mut self, address: V) -> Res<bool> {
        match address {
            V::C(c) if c <= U256::from(0x100) => return Err("Ethereum precompile address".into()),
            V::N(_) => {
                let ordinary = self.bin(Bin::Lt, V::C(U256::from(0x100)), address)?;
                if !self.decide(ordinary) {
                    return Err("Ethereum precompile address".into());
                }
            }
            V::C(_) => {}
        }
        for i in 0..self.world.warm.len() {
            if self.same(address, self.world.warm[i])? {
                return Ok(true);
            }
        }
        self.world.warm.push(address);
        Ok(false)
    }

    /// Code of a fixed call target. Deployed code never changes, but an empty or delegated
    /// account can still gain code, so paths through one are refused.
    fn deployed(&self, target: Address) -> Res<Vec<u8>> {
        let code = self.view.code(target);
        if code.is_empty() || code.starts_with(&[0xef, 0x01]) {
            return Err(format!("{target} has no fixed code"));
        }
        Ok(code)
    }

    /// The running frame must have `gas` left at this point.
    fn require(&mut self, gas: u64) {
        self.need = self.need.max(self.gas - self.start + gas);
    }

    fn charge_account(&mut self, address: V) -> Res<()> {
        self.gas += if self.touch(address)? { 100 } else { 2_600 };
        Ok(())
    }

    /// Index of the balance entry of `address`, aliasing decided by guards.
    fn funds(&mut self, address: V) -> Res<usize> {
        for i in 0..self.world.funds.len() {
            if self.same(address, self.world.funds[i].address)? {
                return Ok(i);
            }
        }
        let V::N(id) = address else {
            return Err("balance of a fixed address".into());
        };
        let Op::Role(role) = self.nodes[id as usize].op else {
            return Err("balance of a computed address".into());
        };
        let who = word_addr(self.val(address));
        let start = self.intern(Op::Bal(role), self.view.balance(who), 256);
        let inert = self.intern(Op::Inert(role), U256::from(u8::from(self.view.inert(who))), 1);
        self.world.funds.push(Funds { role, address, start, cur: start, inert });
        Ok(self.world.funds.len() - 1)
    }

    /// Storage entry of `(address, key)` and whether it was already warm.
    fn slot(&mut self, address: Address, key: V) -> Res<(usize, bool)> {
        for i in 0..self.world.slots.len() {
            if self.world.slots[i].address == address && self.same(key, self.world.slots[i].key)? {
                return Ok((i, true));
            }
        }
        let value = self.view.storage(address, self.val(key));
        let start = self.intern(Op::Load(address, key), value, 256);
        self.world.slots.push(Slot { address, key, orig: start, cur: start });
        Ok((self.world.slots.len() - 1, false))
    }

    fn sload(&mut self, address: Address, key: V) -> Res<V> {
        let (i, warm) = self.slot(address, key)?;
        self.gas += if warm { 100 } else { 2_100 };
        Ok(self.world.slots[i].cur)
    }

    /// EIP-2200/2929/3529 store; every comparison it makes is a guard.
    fn sstore(&mut self, address: Address, key: V, new: V) -> Res<()> {
        self.require(2_301);
        let (i, warm) = self.slot(address, key)?;
        let Slot { orig, cur, .. } = self.world.slots[i];
        self.gas += if warm { 0 } else { 2_100 };
        let zero = V::C(U256::ZERO);
        if self.same(new, cur)? {
            self.gas += 100;
            return Ok(());
        }
        if !self.same(orig, cur)? {
            return Err("second store to a dirty slot".into());
        }
        if self.same(orig, zero)? {
            self.gas += 20_000;
        } else {
            self.gas += 2_900;
            if self.same(new, zero)? {
                self.world.refund += 4_800;
            }
        }
        self.world.slots[i].cur = new;
        Ok(())
    }

    fn log(&mut self, address: Address, topics: Vec<V>, data: Vec<B>) {
        self.gas += 375 + 375 * topics.len() as u64 + 8 * data.len() as u64;
        self.world.logs.push(LogT { address, topics, data });
    }

    // -----------------------------------------------------------------------------------
    // Arc native-coin precompiles, expressed over the same symbolic world.
    // -----------------------------------------------------------------------------------

    fn arg_address(&mut self, input: &[B], index: usize) -> Res<V> {
        let at = 4 + 32 * index;
        let word: [B; 32] = input.get(at..at + 32).and_then(|s| s.try_into().ok()).ok_or("short precompile input")?;
        if word[..12].iter().any(|b| *b != B::C(0)) {
            return Err("precompile address argument with unknown padding".into());
        }
        Ok(self.assemble(word))
    }

    fn early(&mut self, msg: &str) -> (bool, Vec<B>) {
        self.gas += 200;
        (false, revert_blob(msg).iter().map(|b| B::C(*b)).collect())
    }

    fn blocked(&mut self, account: V) -> Res<V> {
        let key = self.keccak(vec![account, V::C(U256::from(2))]);
        self.sload(CONTROL, key)
    }

    fn precompile(&mut self, target: Address, caller: V, input: &[B], is_static: bool) -> Res<(bool, Vec<B>)> {
        let mut selector = [0u8; 4];
        for (i, s) in selector.iter_mut().enumerate() {
            let Some(B::C(b)) = input.get(i) else {
                return Err("symbolic precompile selector".into());
            };
            *s = *b;
        }
        match (target, selector) {
            (CONTROL, [0x8e, 0x20, 0x4c, 0x43]) => {
                let account = self.arg_address(input, 0)?;
                self.require(2_100);
                let status = self.blocked(account)?;
                let clear = self.is_zero(status)?;
                let flag = self.is_zero(clear)?;
                Ok((true, self.explode(flag).to_vec()))
            }
            (AUTHORITY, [0xbe, 0xab, 0xac, 0xc8]) => {
                if is_static || caller != V::C(addr_word(TOKEN)) {
                    return Err("native transfer outside the USDC contract".into());
                }
                let (from, to) = (self.arg_address(input, 0)?, self.arg_address(input, 1)?);
                let word: [B; 32] = input.get(68..100).and_then(|s| s.try_into().ok()).ok_or("short input")?;
                let amount = self.assemble(word);
                self.native_transfer(from, to, amount)
            }
            _ => Err(format!("precompile {target} selector {} stays interpreted", hex::encode(selector))),
        }
    }

    fn native_transfer(&mut self, from: V, to: V, amount: V) -> Res<(bool, Vec<B>)> {
        let zero = V::C(U256::ZERO);
        if self.same(from, zero)? || self.same(to, zero)? {
            return Ok(self.early("Zero address not allowed"));
        }
        for who in [from, to] {
            let status = self.blocked(who)?;
            if self.decide(status) {
                return Ok(self.early("Blocked address"));
            }
        }
        if self.decide(amount) {
            self.charge_account(from)?;
            let source = self.funds(from)?;
            let short = self.bin(Bin::Lt, self.world.funds[source].cur, amount)?;
            if self.decide(short) {
                return Ok((false, revert_blob("Insufficient funds").iter().map(|b| B::C(*b)).collect()));
            }
            self.gas += 2_900;
            self.charge_account(to)?;
            self.gas += 2_900;
            let target = self.funds(to)?;
            if source != target {
                let Funds { cur, inert, .. } = self.world.funds[target];
                if !self.decide(cur) && self.decide(inert) {
                    self.gas += 25_000;
                }
                let sum = self.bin(Bin::Add, cur, amount)?;
                let wrapped = self.bin(Bin::Lt, sum, amount)?;
                if self.decide(wrapped) {
                    return Err("native balance overflow".into());
                }
                self.world.funds[source].cur = self.bin(Bin::Sub, self.world.funds[source].cur, amount)?;
                self.world.funds[target].cur = sum;
                let topics = vec![V::C(U256::from_be_bytes(TRANSFER.0)), from, to];
                let data = self.explode(amount).to_vec();
                self.log(LOG_SYSTEM, topics, data);
            }
        }
        Ok((true, self.explode(V::C(U256::ONE)).to_vec()))
    }

    // -----------------------------------------------------------------------------------
    // Bytecode frames.
    // -----------------------------------------------------------------------------------

    fn call(&mut self, target: Address, code_at: Address, caller: V, input: Vec<B>, is_static: bool, depth: usize) -> Res<(bool, Vec<B>)> {
        let saved = self.world.clone();
        let outer = (std::mem::replace(&mut self.start, self.gas), std::mem::take(&mut self.need));
        let out = if [AUTHORITY, CONTROL].contains(&code_at) {
            if target != code_at {
                return Err("delegatecall into a precompile".into());
            }
            self.precompile(code_at, caller, &input, is_static)?
        } else if code_at.as_slice()[0] == 0x18 && code_at.as_slice()[1..19].iter().all(|b| *b == 0) {
            return Err(format!("Arc precompile {code_at}"));
        } else {
            let code = Rc::new(Code::new(self.deployed(code_at)?));
            self.frame(&code, target, caller, input, is_static, depth)?
        };
        // EIP-150: a call passes on at most `r - r / 64` of the caller's remaining gas `r`.
        let (at, inner) = (self.start, self.need.max(self.gas - self.start));
        (self.start, self.need) = outer;
        let left = inner + inner.saturating_sub(1) / 63;
        self.need = self.need.max(at - self.start + left);
        if !out.0 {
            self.world = saved;
        }
        Ok(out)
    }

    #[allow(clippy::too_many_lines)]
    fn frame(&mut self, code: &Rc<Code>, this: Address, caller: V, input: Vec<B>, is_static: bool, depth: usize) -> Res<(bool, Vec<B>)> {
        if depth > 8 {
            return Err("call depth".into());
        }
        let mut stack: Vec<V> = Vec::with_capacity(64);
        let mut mem: Vec<B> = Vec::new();
        let mut ret: Vec<B> = Vec::new();
        let mut pc = 0usize;
        macro_rules! pop {
            () => {
                stack.pop().ok_or("stack underflow")?
            };
        }
        macro_rules! small {
            ($what:expr) => {{
                let v = pop!();
                self.constant(v, $what)?
            }};
        }
        loop {
            self.steps += 1;
            if self.steps > MAX_STEPS || self.nodes.len() > MAX_NODES || stack.len() > 1024 {
                return Err("trace too long".into());
            }
            let op = code.bytes.get(pc).copied().unwrap_or(0);
            pc += 1;
            match op {
                0x00 => return Ok((true, Vec::new())),
                0x01..=0x04 | 0x06 | 0x10..=0x14 | 0x16..=0x18 | 0x1b | 0x1c => {
                    let (a, b) = (pop!(), pop!());
                    self.gas += if matches!(op, 0x02 | 0x04 | 0x06) { 5 } else { 3 };
                    let v = match op {
                        0x01 => self.bin(Bin::Add, a, b)?,
                        0x02 => self.bin(Bin::Mul, a, b)?,
                        0x03 => self.bin(Bin::Sub, a, b)?,
                        0x04 => self.bin(Bin::Div, a, b)?,
                        0x06 => self.bin(Bin::Mod, a, b)?,
                        0x10 => self.bin(Bin::Lt, a, b)?,
                        0x11 => self.bin(Bin::Lt, b, a)?,
                        0x12 => self.bin(Bin::Slt, a, b)?,
                        0x13 => self.bin(Bin::Slt, b, a)?,
                        0x14 => self.bin(Bin::Eq, a, b)?,
                        0x16 => self.bin(Bin::And, a, b)?,
                        0x17 => self.bin(Bin::Or, a, b)?,
                        0x18 => self.bin(Bin::Xor, a, b)?,
                        0x1b => self.bin(Bin::Shl, a, b)?,
                        _ => self.bin(Bin::Shr, a, b)?,
                    };
                    stack.push(v);
                }
                0x15 => {
                    self.gas += 3;
                    let a = pop!();
                    stack.push(self.is_zero(a)?);
                }
                0x19 => {
                    self.gas += 3;
                    let a = pop!();
                    let value = !self.val(a);
                    stack.push(match a {
                        V::C(_) => V::C(value),
                        V::N(_) => self.intern(Op::Not(a), value, 256),
                    });
                }
                0x1e => {
                    self.gas += 5;
                    let V::C(a) = pop!() else {
                        return Err("CLZ of an input".into());
                    };
                    stack.push(V::C(U256::from(a.leading_zeros())));
                }
                0x20 => {
                    let (at, len) = (small!("keccak offset"), small!("keccak length"));
                    self.gas += 30 + 6 * (len as u64).div_ceil(32);
                    self.expand(&mut mem, at, len);
                    let src = range(&mem, at, len);
                    let v = if src.iter().all(|b| matches!(b, B::C(_))) {
                        let bytes: Vec<u8> = src.iter().map(|b| self.byte(*b)).collect();
                        V::C(U256::from_be_bytes(keccak256(&bytes).0))
                    } else if len % 32 == 0 {
                        let words = src.chunks(32).map(|c| c.try_into().expect("32-byte chunk")).collect::<Vec<[B; 32]>>();
                        let words = words.into_iter().map(|w| self.assemble(w)).collect();
                        self.keccak(words)
                    } else {
                        return Err("keccak over a partial word".into());
                    };
                    stack.push(v);
                }
                0x30 => {
                    self.gas += 2;
                    stack.push(V::C(addr_word(this)));
                }
                0x31 => {
                    let a = pop!();
                    self.charge_account(a)?;
                    let i = self.funds(a)?;
                    stack.push(self.world.funds[i].cur);
                }
                0x32 => {
                    self.gas += 2;
                    stack.push(self.world.warm[0]);
                }
                0x33 => {
                    self.gas += 2;
                    stack.push(caller);
                }
                0x34 => {
                    self.gas += 2;
                    stack.push(V::C(U256::ZERO));
                }
                0x35 => {
                    self.gas += 3;
                    let word = match pop!() {
                        V::C(at) if at < U256::from(input.len()) => {
                            let at: usize = at.to();
                            std::array::from_fn(|i| input.get(at + i).copied().unwrap_or(B::C(0)))
                        }
                        V::C(_) => [B::C(0); 32],
                        V::N(_) => return Err("symbolic calldata offset".into()),
                    };
                    stack.push(self.assemble(word));
                }
                0x36 | 0x38 | 0x3d => {
                    self.gas += 2;
                    let n = match op {
                        0x36 => input.len(),
                        0x38 => code.bytes.len(),
                        _ => ret.len(),
                    };
                    stack.push(V::C(U256::from(n)));
                }
                0x37 | 0x39 | 0x3e => {
                    let (to, from, len) = (small!("copy target"), small!("copy source"), small!("copy length"));
                    self.gas += 3 + 3 * (len as u64).div_ceil(32);
                    if op == 0x3e && from + len > ret.len() {
                        return Err("return data out of bounds".into());
                    }
                    self.expand(&mut mem, to, len);
                    for i in 0..len {
                        mem[to + i] = match op {
                            0x37 => input.get(from + i).copied(),
                            0x39 => code.bytes.get(from + i).map(|b| B::C(*b)),
                            _ => ret.get(from + i).copied(),
                        }
                        .unwrap_or(B::C(0));
                    }
                }
                0x3b => {
                    let a = pop!();
                    let target = word_addr(self.pin(a)?);
                    self.charge_account(V::C(addr_word(target)))?;
                    stack.push(V::C(U256::from(self.deployed(target)?.len())));
                }
                0x50 => {
                    self.gas += 2;
                    pop!();
                }
                0x51 => {
                    self.gas += 3;
                    let at = small!("memory offset");
                    self.expand(&mut mem, at, 32);
                    let word = mem[at..at + 32].try_into().expect("32-byte slice");
                    stack.push(self.assemble(word));
                }
                0x52 | 0x53 => {
                    self.gas += 3;
                    let (at, v) = (small!("memory offset"), pop!());
                    if self.is_gas(v) {
                        return Err("GAS stored to memory".into());
                    }
                    let bytes = self.explode(v);
                    let src = if op == 0x52 { &bytes[..] } else { &bytes[31..] };
                    self.expand(&mut mem, at, src.len());
                    mem[at..at + src.len()].copy_from_slice(src);
                }
                0x54 => {
                    let key = pop!();
                    stack.push(self.sload(this, key)?);
                }
                0x55 => {
                    if is_static {
                        return Err("store in a static frame".into());
                    }
                    let (key, new) = (pop!(), pop!());
                    self.sstore(this, key, new)?;
                }
                0x56 | 0x57 => {
                    self.gas += if op == 0x56 { 8 } else { 10 };
                    let to = pop!();
                    let taken = if op == 0x56 {
                        true
                    } else {
                        let cond = pop!();
                        if self.is_gas(cond) {
                            return Err("branch on GAS".into());
                        }
                        self.decide(cond)
                    };
                    if taken {
                        let to = self.constant(to, "jump target")?;
                        if !code.jump.get(to).copied().unwrap_or(false) {
                            return Err("bad jump".into());
                        }
                        pc = to;
                    }
                }
                0x5a => {
                    self.gas += 2;
                    let g = self.intern(Op::Gas, U256::ZERO, 256);
                    stack.push(g);
                }
                0x5b => self.gas += 1,
                0x5f..=0x7f => {
                    self.gas += if op == 0x5f { 2 } else { 3 };
                    let n = usize::from(op - 0x5f);
                    let mut word = [0u8; 32];
                    for i in 0..n {
                        word[32 - n + i] = code.bytes.get(pc + i).copied().unwrap_or(0);
                    }
                    pc += n;
                    stack.push(V::C(U256::from_be_bytes(word)));
                }
                0x80..=0x8f => {
                    self.gas += 3;
                    let i = stack.len().checked_sub(usize::from(op - 0x7f)).ok_or("stack underflow")?;
                    stack.push(stack[i]);
                }
                0x90..=0x9f => {
                    self.gas += 3;
                    let top = stack.len().checked_sub(1).ok_or("stack underflow")?;
                    let i = top.checked_sub(usize::from(op - 0x8f)).ok_or("stack underflow")?;
                    stack.swap(top, i);
                }
                0xa0..=0xa4 => {
                    if is_static {
                        return Err("log in a static frame".into());
                    }
                    let (at, len) = (small!("log offset"), small!("log length"));
                    let mut topics = Vec::new();
                    for _ in 0..op - 0xa0 {
                        topics.push(pop!());
                    }
                    self.expand(&mut mem, at, len);
                    self.log(this, topics, range(&mem, at, len));
                }
                0xf1 | 0xf4 | 0xfa => {
                    let (gas, target) = (pop!(), pop!());
                    if !self.is_gas(gas) {
                        return Err("call with an explicit gas limit".into());
                    }
                    if op == 0xf1 && pop!() != V::C(U256::ZERO) {
                        return Err("value-bearing call".into());
                    }
                    let (at, len) = (small!("call input offset"), small!("call input length"));
                    let (out, room) = (small!("call output offset"), small!("call output length"));
                    self.expand(&mut mem, at, len);
                    self.expand(&mut mem, out, room);
                    let target = word_addr(self.pin(target)?);
                    self.charge_account(V::C(addr_word(target)))?;
                    let input = range(&mem, at, len);
                    let (ok, data) = if op == 0xf4 {
                        self.call(this, target, caller, input, is_static, depth + 1)?
                    } else {
                        self.call(target, target, V::C(addr_word(this)), input, is_static || op == 0xfa, depth + 1)?
                    };
                    let n = room.min(data.len());
                    if n > 0 {
                        mem[out..out + n].copy_from_slice(&data[..n]);
                    }
                    ret = data;
                    stack.push(V::C(U256::from(u8::from(ok))));
                }
                0xf3 | 0xfd => {
                    let (at, len) = (small!("return offset"), small!("return length"));
                    self.expand(&mut mem, at, len);
                    return Ok((op == 0xf3, range(&mem, at, len)));
                }
                _ => return Err(format!("opcode 0x{op:02x} stays interpreted")),
            }
        }
    }

    fn expand(&mut self, mem: &mut Vec<B>, at: usize, len: usize) {
        // Zero-length ranges never touch memory, whatever their offset.
        if len == 0 {
            return;
        }
        let words = |n: usize| (n as u64).div_ceil(32);
        let cost = |w: u64| 3 * w + w * w / 512;
        let (old, new) = (words(mem.len()), words(at + len));
        if new > old {
            self.gas += cost(new) - cost(old);
            mem.resize(new as usize * 32, B::C(0));
        }
    }
}

fn range(mem: &[B], at: usize, len: usize) -> Vec<B> {
    if len == 0 { Vec::new() } else { mem[at..at + len].to_vec() }
}

/// Trace one call. `from`'s balance in `view` must already exclude the gas prepayment.
pub fn trace<S: View>(view: &S, from: Address, to: Address, input: &[u8]) -> Result<Path, String> {
    let mut t = Tracer {
        view,
        nodes: Vec::new(),
        ids: HashMap::default(),
        known: HashMap::default(),
        guards: Vec::new(),
        world: World { slots: Vec::new(), funds: Vec::new(), warm: Vec::new(), logs: Vec::new(), refund: 0 },
        gas: 0,
        start: 0,
        need: 0,
        steps: 0,
    };
    let (selector, kinds) = match input.split_first_chunk::<4>() {
        None if input.is_empty() => (None, Vec::new()),
        None => return Err("short calldata".into()),
        Some((s, _)) => (Some(*s), kinds(*s).ok_or("selector not compiled")?),
    };
    if input.len() != selector.map_or(0, |_| 4) + 32 * kinds.len() {
        return Err("calldata length differs from the ABI".into());
    }
    let caller = t.intern(Op::Role(0), addr_word(from), 160);
    let mut data: Vec<B> = selector.iter().flatten().map(|b| B::C(*b)).collect();
    let mut role = 0;
    for (i, kind) in kinds.iter().enumerate() {
        let word = U256::from_be_slice(&input[4 + 32 * i..36 + 32 * i]);
        let v = match kind {
            Kind::Address => {
                if !(word >> 160usize).is_zero() {
                    return Err("address argument with dirty padding".into());
                }
                role += 1;
                t.intern(Op::Role(role), word, 160)
            }
            Kind::Uint => t.intern(Op::Arg(i as u8), word, 256),
        };
        data.extend_from_slice(&t.explode(v));
    }
    let coinbase = t.intern(Op::Coinbase, addr_word(COINBASE), 160);
    t.world.warm = vec![caller, V::C(addr_word(to)), coinbase, V::C(addr_word(CONTROL))];
    let start = t.intern(Op::Bal(0), view.balance(from), 256);
    t.world.funds.push(Funds { role: 0, address: caller, start, cur: start, inert: V::C(U256::ZERO) });
    // ArcHandler: a blocklisted sender makes the transaction invalid, and the check warms the slot.
    let key = t.keccak(vec![caller, V::C(U256::from(2))]);
    let (slot, _) = t.slot(CONTROL, key)?;
    if t.decide(t.world.slots[slot].cur) {
        return Err("blocklisted sender".into());
    }
    let before = t.world.clone();
    let code = Rc::new(Code::new(t.deployed(to)?));
    let (success, output) = t.frame(&code, to, caller, data, false, 0)?;
    if !success {
        t.world = before;
    }
    if t.world.refund < 0 {
        return Err("negative refund".into());
    }
    let world = t.world.clone();
    Ok(Path {
        selector,
        kinds,
        guards: t.guards,
        gas: t.gas,
        need: t.need.max(t.gas),
        refund: world.refund as u64,
        success,
        output,
        logs: world.logs,
        balances: world.funds.iter().filter(|f| f.cur != f.start).map(|f| (f.role, f.cur)).collect(),
        stores: world.slots.iter().filter(|s| s.cur != s.orig).map(|s| (s.address, s.key, s.cur)).collect(),
        nodes: t.nodes,
        steps: t.steps,
    })
}
