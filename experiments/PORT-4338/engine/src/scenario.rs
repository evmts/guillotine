//! A scenario: block parameters, a pre-state and an ordered list of transactions.
//! Contracts are kept as statement lists while they are being generated and reduced, and
//! as plain bytecode once written to or read from JSON.

use op_revm::revm::primitives::{Address, U256};
use serde_json::{Map, Value, json};

pub const L1_BLOCK: Address = addr_low(0x42, 0x15);
pub const SEQUENCER_VAULT: Address = addr_low(0x42, 0x11);

/// `<hi>00..00<lo>`, the shape of the OP Stack predeploy addresses.
pub const fn addr_low(hi: u8, lo: u8) -> Address {
    let mut b = [0u8; 20];
    b[0] = hi;
    b[19] = lo;
    Address::new(b)
}

/// One stack-neutral piece of contract code.
#[derive(Clone, Debug, PartialEq)]
pub enum Stmt {
    Raw(Vec<u8>),
    Loop(u8, Vec<Stmt>),
}

pub fn compile(stmts: &[Stmt]) -> Vec<u8> {
    fn emit(stmts: &[Stmt], out: &mut Vec<u8>) {
        for s in stmts {
            match s {
                Stmt::Raw(b) => out.extend_from_slice(b),
                Stmt::Loop(n, body) => {
                    out.extend([0x60, *n]);
                    let dest = out.len() as u16;
                    out.push(0x5b);
                    emit(body, out);
                    // 1, SWAP1, SUB, DUP1, PUSH2 dest, JUMPI, POP
                    out.extend([0x60, 0x01, 0x90, 0x03, 0x80, 0x61, (dest >> 8) as u8, dest as u8, 0x57, 0x50]);
                }
            }
        }
    }
    let mut out = Vec::new();
    emit(stmts, &mut out);
    out
}

#[derive(Clone, Debug, PartialEq)]
pub struct Acct {
    pub addr: Address,
    pub nonce: u64,
    pub balance: U256,
    pub code: Vec<Stmt>,
    pub slots: Vec<(U256, U256)>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Tx {
    /// 0, 1, 2 or 0x7E.
    pub kind: u8,
    pub from: Address,
    pub to: Option<Address>,
    pub gas: u64,
    pub nonce: u64,
    pub max_fee: u64,
    pub tip: u64,
    pub value: U256,
    pub mint: u128,
    pub input: Vec<u8>,
    pub access: Vec<(Address, Vec<U256>)>,
    /// Exact signed bytes when known; otherwise `envelope()` encodes the fields.
    pub signed: Option<Vec<u8>>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Scenario {
    pub number: u64,
    pub timestamp: u64,
    pub gas_limit: u64,
    pub base_fee: u64,
    pub accts: Vec<Acct>,
    pub txs: Vec<Tx>,
}

fn rlp_bytes(out: &mut Vec<u8>, b: &[u8]) {
    if b.len() == 1 && b[0] < 0x80 {
        out.push(b[0]);
        return;
    }
    rlp_head(out, 0x80, b.len());
    out.extend_from_slice(b);
}

fn rlp_head(out: &mut Vec<u8>, base: u8, len: usize) {
    if len < 56 {
        out.push(base + len as u8);
        return;
    }
    let be = len.to_be_bytes();
    let lead = be.iter().take_while(|&&x| x == 0).count();
    out.push(base + 55 + (be.len() - lead) as u8);
    out.extend_from_slice(&be[lead..]);
}

fn rlp_uint(out: &mut Vec<u8>, v: U256) {
    let be = v.to_be_bytes::<32>();
    let lead = be.iter().take_while(|&&x| x == 0).count();
    rlp_bytes(out, &be[lead..]);
}

impl Tx {
    /// EIP-2718 bytes. The signature words are placeholders of realistic entropy: both
    /// engines take the sender as given and read the envelope only to price its size.
    pub fn envelope(&self) -> Vec<u8> {
        if let Some(b) = &self.signed {
            return b.clone();
        }
        let n = |v: u64| U256::from(v);
        let mut f = Vec::with_capacity(self.input.len() + 200);
        match self.kind {
            0 => [n(self.nonce), n(self.max_fee), n(self.gas)].iter().for_each(|v| rlp_uint(&mut f, *v)),
            1 => [n(480), n(self.nonce), n(self.max_fee), n(self.gas)].iter().for_each(|v| rlp_uint(&mut f, *v)),
            2 => [n(480), n(self.nonce), n(self.tip), n(self.max_fee), n(self.gas)]
                .iter()
                .for_each(|v| rlp_uint(&mut f, *v)),
            _ => {
                rlp_bytes(&mut f, &[0x11; 32]);
                rlp_bytes(&mut f, self.from.as_slice());
            }
        }
        rlp_bytes(&mut f, self.to.as_ref().map_or(&[], |a| a.as_slice()));
        if self.kind == 0x7E {
            rlp_uint(&mut f, U256::from(self.mint));
        }
        rlp_uint(&mut f, self.value);
        if self.kind == 0x7E {
            rlp_uint(&mut f, n(self.gas));
            rlp_bytes(&mut f, &[]);
        }
        rlp_bytes(&mut f, &self.input);
        if self.kind == 1 || self.kind == 2 {
            let mut list = Vec::new();
            for (addr, keys) in &self.access {
                let mut ks = Vec::new();
                keys.iter().for_each(|k| rlp_bytes(&mut ks, &k.to_be_bytes::<32>()));
                let mut entry = Vec::new();
                rlp_bytes(&mut entry, addr.as_slice());
                rlp_head(&mut entry, 0xc0, ks.len());
                entry.extend(ks);
                rlp_head(&mut list, 0xc0, entry.len());
                list.extend(entry);
            }
            rlp_head(&mut f, 0xc0, list.len());
            f.extend(list);
        }
        if self.kind != 0x7E {
            rlp_uint(&mut f, n(u64::from(self.kind == 0) * 995));
            for salt in [0x9e37_79b9u64, 0x7f4a_7c15] {
                let word: Vec<u8> = (0..32u64).map(|i| ((self.nonce + i + 1).wrapping_mul(salt) >> 13) as u8 | 1).collect();
                rlp_bytes(&mut f, &word);
            }
        }
        let mut out = if self.kind == 0 { Vec::new() } else { vec![self.kind] };
        rlp_head(&mut out, 0xc0, f.len());
        out.extend(f);
        out
    }
}

pub fn hex(b: &[u8]) -> String {
    b.iter().fold(String::from("0x"), |s, x| s + &format!("{x:02x}"))
}

fn unhex(s: &str) -> Result<Vec<u8>, String> {
    let s = s.strip_prefix("0x").unwrap_or(s);
    if s.len() % 2 != 0 || !s.is_ascii() {
        return Err(format!("not a hex byte string: {s:.40}"));
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).map_err(|e| e.to_string())).collect()
}

fn word(v: &Value, what: &str) -> Result<U256, String> {
    match v {
        Value::Null => Ok(U256::ZERO),
        Value::Number(n) => n.as_u64().map(U256::from).ok_or(format!("{what}: not an unsigned integer")),
        Value::String(s) => match s.strip_prefix("0x") {
            Some("") => Ok(U256::ZERO),
            Some(h) => U256::from_str_radix(h, 16).map_err(|e| format!("{what}: {e}")),
            None => U256::from_str_radix(s, 10).map_err(|e| format!("{what}: {e}")),
        },
        _ => Err(format!("{what}: expected a number or hex string")),
    }
}

fn small(v: &Value, what: &str) -> Result<u64, String> {
    word(v, what)?.try_into().map_err(|_| format!("{what}: does not fit in 64 bits"))
}

fn address(v: &str) -> Result<Address, String> {
    let b = unhex(v)?;
    if b.len() != 20 { Err(format!("not an address: {v}")) } else { Ok(Address::from_slice(&b)) }
}

fn bytes(v: &Value, what: &str) -> Result<Vec<u8>, String> {
    match v {
        Value::Null => Ok(Vec::new()),
        Value::String(s) => unhex(s).map_err(|e| format!("{what}: {e}")),
        _ => Err(format!("{what}: expected a hex string")),
    }
}

impl Scenario {
    /// `accounts` has the shape of a `prestateTracer` result.
    pub fn to_json(&self) -> Value {
        let mut accounts = Map::new();
        for a in &self.accts {
            let mut m = Map::new();
            m.insert("balance".into(), json!(format!("{:#x}", a.balance)));
            m.insert("nonce".into(), json!(a.nonce));
            if !a.code.is_empty() {
                m.insert("code".into(), json!(hex(&compile(&a.code))));
            }
            if !a.slots.is_empty() {
                let s: Map<_, _> = a.slots.iter().map(|(k, v)| (format!("{k:#x}"), json!(format!("{v:#x}")))).collect();
                m.insert("storage".into(), s.into());
            }
            accounts.insert(hex(a.addr.as_slice()), m.into());
        }
        let txs: Vec<Value> = self.txs.iter().map(|t| {
            let access: Vec<Value> = t.access.iter().map(|(a, ks)| {
                json!({"address": hex(a.as_slice()), "storageKeys": ks.iter().map(|k| format!("{k:#x}")).collect::<Vec<_>>()})
            }).collect();
            json!({
                "type": t.kind, "from": hex(t.from.as_slice()), "to": t.to.map(|a| hex(a.as_slice())),
                "gas": t.gas, "nonce": t.nonce, "maxFeePerGas": t.max_fee, "maxPriorityFeePerGas": t.tip,
                "value": format!("{:#x}", t.value), "mint": format!("{:#x}", t.mint), "input": hex(&t.input),
                "accessList": access, "envelope": t.signed.as_ref().map(|b| hex(b)),
            })
        }).collect();
        json!({"number": self.number, "timestamp": self.timestamp, "gasLimit": self.gas_limit,
               "baseFeePerGas": self.base_fee, "accounts": accounts, "transactions": txs})
    }

    pub fn from_json(v: &Value) -> Result<Self, String> {
        let mut accts = Vec::new();
        for (k, a) in v["accounts"].as_object().ok_or("accounts: expected an object")? {
            let mut slots = Vec::new();
            if let Some(s) = a["storage"].as_object() {
                for (key, val) in s {
                    slots.push((word(&json!(key), "storage key")?, word(val, "storage value")?));
                }
            }
            let code = bytes(&a["code"], "code")?;
            accts.push(Acct {
                addr: address(k)?,
                nonce: small(&a["nonce"], "nonce")?,
                balance: word(&a["balance"], "balance")?,
                code: if code.is_empty() { vec![] } else { vec![Stmt::Raw(code)] },
                slots,
            });
        }
        let mut txs = Vec::new();
        for (i, t) in v["transactions"].as_array().ok_or("transactions: expected an array")?.iter().enumerate() {
            let at = |f: &str| format!("transactions[{i}].{f}");
            let kind = small(&t["type"], &at("type"))?;
            if ![0, 1, 2, 0x7E].contains(&kind) {
                return Err(format!("{}: {kind} is not supported", at("type")));
            }
            let mut access = Vec::new();
            for e in t["accessList"].as_array().map_or(&[][..], |v| v) {
                let keys = e["storageKeys"].as_array().map_or(&[][..], |v| v);
                let keys: Result<Vec<_>, _> = keys.iter().map(|k| word(k, "storageKeys")).collect();
                access.push((address(e["address"].as_str().ok_or(at("accessList"))?)?, keys?));
            }
            txs.push(Tx {
                kind: kind as u8,
                from: address(t["from"].as_str().ok_or(at("from"))?)?,
                to: t["to"].as_str().map(address).transpose()?,
                gas: small(&t["gas"], &at("gas"))?,
                nonce: small(&t["nonce"], &at("nonce"))?,
                max_fee: small(&t["maxFeePerGas"], &at("maxFeePerGas"))?,
                tip: small(&t["maxPriorityFeePerGas"], &at("maxPriorityFeePerGas"))?,
                value: word(&t["value"], &at("value"))?,
                mint: word(&t["mint"], &at("mint"))?.try_into().map_err(|_| at("mint"))?,
                input: bytes(&t["input"], &at("input"))?,
                access,
                signed: t["envelope"].as_str().map(unhex).transpose()?,
            });
        }
        Ok(Scenario {
            number: small(&v["number"], "number")?,
            timestamp: small(&v["timestamp"], "timestamp")?,
            gas_limit: small(&v["gasLimit"], "gasLimit")?,
            base_fee: small(&v["baseFeePerGas"], "baseFeePerGas")?,
            accts,
            txs,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{engine::op_observe, generate::block};

    #[test]
    fn generation_is_repeatable_and_json_round_trips() {
        for i in 0..200 {
            let sc = block(9, i);
            assert_eq!(sc, block(9, i));
            let text = sc.to_json().to_string();
            let back = Scenario::from_json(&serde_json::from_str(&text).unwrap()).unwrap();
            assert_eq!(op_observe(&sc), op_observe(&back), "block {i}");
        }
    }

    #[test]
    fn envelope_matches_the_rlp_rules() {
        let mut tx = block(1, 0).txs[0].clone();
        tx = Tx { kind: 2, nonce: 0, tip: 1, max_fee: 0x80, gas: 21_000, value: U256::ZERO, input: vec![], access: vec![], to: None, ..tx };
        // type, list head, chain ID 480, nonce, tip, max fee, gas, to, value, input, access list
        let e = tx.envelope();
        assert_eq!(e[0], 2);
        assert_eq!(&e[1..3], &[0xf8, (e.len() - 3) as u8]);
        assert_eq!(&e[3..18], &[0x82, 0x01, 0xe0, 0x80, 0x01, 0x81, 0x80, 0x82, 0x52, 0x08, 0x80, 0x80, 0x80, 0xc0, 0x80]);
    }

    #[test]
    fn bad_files_are_refused_with_the_field_name() {
        let mut v = block(1, 1).to_json();
        v["transactions"][0]["from"] = json!("0x12");
        assert!(Scenario::from_json(&v).unwrap_err().contains("not an address"));
        v = block(1, 1).to_json();
        v["transactions"][0]["type"] = json!(3);
        assert!(Scenario::from_json(&v).unwrap_err().contains("transactions[0].type"));
    }
}
