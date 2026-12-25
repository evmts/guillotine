//! The original comparator's eight workloads, read through its own C ABI and turned into
//! scenarios, so both comparators can be measured on identical transactions.

use crate::{
    engine::{Guillotine, symbol},
    scenario::{Acct, Scenario, Stmt, Tx},
};
use op_revm::revm::primitives::{Address, U256};

type Word = [u8; 32];

#[repr(C)]
struct SlotWrite {
    slot: Word,
    value: Word,
}

/// Layout of `WorkloadDesc` in `guillotine_worldchain_bridge.zig`.
#[repr(C)]
struct Desc {
    name: *const u8,
    name_len: usize,
    chain_id: u64,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    max_fee: u64,
    tip: u64,
    tx_gas: u64,
    warmup: u32,
    iters: u32,
    is_deposit: u8,
    sender: [u8; 20],
    to: [u8; 20],
    coinbase: [u8; 20],
    l1_block: [u8; 20],
    balance: Word,
    value: Word,
    mint: Word,
    probe: Word,
    code: *const u8,
    code_len: usize,
    input: *const u8,
    input_len: usize,
    envelope: *const u8,
    envelope_len: usize,
    seeds: *const SlotWrite,
    seeds_len: usize,
    l1_slots: [SlotWrite; 4],
}

fn slice<'a, T>(p: *const T, n: usize) -> &'a [T] {
    if p.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(p, n) } }
}

pub fn workloads(g: &Guillotine) -> Result<Vec<(String, Scenario)>, String> {
    let count: extern "C" fn() -> usize = unsafe { std::mem::transmute(symbol(g.handle, "gwc_workload_count")?) };
    let get: extern "C" fn(usize, *mut Desc) -> i32 = unsafe { std::mem::transmute(symbol(g.handle, "gwc_workload")?) };
    let w = U256::from_be_bytes::<32>;
    let mut out = Vec::new();
    for i in 0..count() {
        let mut d = std::mem::MaybeUninit::<Desc>::zeroed();
        if get(i, d.as_mut_ptr()) != 0 {
            return Err(format!("gwc_workload({i}) failed"));
        }
        let d = unsafe { d.assume_init() };
        let slots = |s: &[SlotWrite]| s.iter().map(|x| (w(x.slot), w(x.value))).collect::<Vec<_>>();
        let acct = |addr: [u8; 20], nonce, balance| Acct { addr: Address::from(addr), nonce, balance, code: vec![], slots: vec![] };
        let mut l1 = acct(d.l1_block, 1, U256::ZERO);
        l1.slots = slots(&d.l1_slots);
        let mut accts = vec![l1, acct(d.sender, 0, w(d.balance))];
        if d.code_len > 0 {
            let mut c = acct(d.to, 1, U256::ZERO);
            c.code = vec![Stmt::Raw(slice(d.code, d.code_len).to_vec())];
            c.slots = slots(slice(d.seeds, d.seeds_len));
            accts.push(c);
        }
        let deposit = d.is_deposit != 0;
        let tx = Tx {
            kind: if deposit { 0x7E } else { 2 },
            from: Address::from(d.sender),
            to: Some(Address::from(d.to)),
            gas: d.tx_gas,
            nonce: 0,
            max_fee: d.max_fee,
            tip: d.tip,
            value: w(d.value),
            mint: w(d.mint).to::<u128>(),
            input: slice(d.input, d.input_len).to_vec(),
            access: vec![],
            signed: Some(slice(d.envelope, d.envelope_len).to_vec()),
        };
        let name = String::from_utf8_lossy(slice(d.name, d.name_len)).into_owned();
        let sc = Scenario { number: d.number, timestamp: d.timestamp, gas_limit: d.gas_limit, base_fee: d.base_fee, accts, txs: vec![tx] };
        out.push((name, sc));
    }
    Ok(out)
}
