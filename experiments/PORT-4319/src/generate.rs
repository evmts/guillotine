//! Seeded synthetic block ranges in the `bench/blocks` bundle format. The pinned mainnet bundle
//! needs an archive RPC, so this supplies offline input with mainnet-like contention: skewed token
//! and pool popularity, builder payments, vault deposits, creations, blobs and EIP-7702.

use crate::{
    Status, bundle,
    edit::Edits,
    reference, schedule, Step,
};
use k256::ecdsa::{SigningKey, signature::hazmat::PrehashSigner};
use revm::{
    bytecode::opcode::OPCODE_INFO,
    context_interface::transaction::Authorization,
    primitives::{Address, B256, U256, keccak256},
};
use serde_json::{Value, json};
use std::collections::BTreeSet;

/// SplitMix64: small, seedable and stable across platforms.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }

    /// Skewed pick: a small index is much more likely, roughly Zipf with exponent 1.
    pub fn skewed(&mut self, n: usize) -> usize {
        let unit = (self.next() >> 11) as f64 / (1u64 << 53) as f64;
        (((n as f64 + 1.0).powf(unit) - 1.0) as usize).min(n - 1)
    }
}

/// Assembles mnemonics, decimal pushes, `:label` and `@label`.
pub fn assemble(source: &str) -> Vec<u8> {
    let (mut code, mut labels, mut uses) = (Vec::new(), Vec::new(), Vec::new());
    for word in source.split_whitespace() {
        if let Some(label) = word.strip_prefix(':') {
            labels.push((label, code.len()));
            code.push(0x5b);
        } else if let Some(label) = word.strip_prefix('@') {
            uses.push((label, code.len() + 1));
            code.extend([0x61, 0, 0]);
        } else if let Ok(n) = word.parse::<u64>() {
            let raw = n.to_be_bytes();
            let raw = &raw[(n.leading_zeros() as usize / 8).min(7)..];
            code.push(0x5f + raw.len() as u8);
            code.extend(raw);
        } else {
            let op = OPCODE_INFO.iter().position(|i| i.is_some_and(|i| i.name() == word));
            code.push(op.unwrap_or_else(|| panic!("unknown mnemonic {word}")) as u8);
        }
    }
    for (label, at) in uses {
        let to = labels.iter().find(|l| l.0 == label).unwrap_or_else(|| panic!("no label {label}")).1;
        code[at..at + 2].copy_from_slice(&(to as u16).to_be_bytes());
    }
    code
}

const FAIL: &str = ":fail 0 0 REVERT";

/// `transfer(to, amount)` on raw calldata words; balances live at `keccak(holder)`.
const TOKEN: &str = "
    CALLER 0 MSTORE 32 0 KECCAK256 DUP1 SLOAD 32 CALLDATALOAD DUP2 DUP2 GT @fail JUMPI
    SWAP1 SUB SWAP1 SSTORE
    0 CALLDATALOAD 0 MSTORE 32 0 KECCAK256 DUP1 SLOAD 32 CALLDATALOAD ADD SWAP1 SSTORE
    32 CALLDATALOAD 0 MSTORE 0 CALLDATALOAD CALLER 32 0 LOG2
    1 0 MSTORE 32 0 RETURN";

/// Constant-product swap of (amount in, direction, minimum out). Slot 2 is the fee in per mille
/// kept by the trader (997 = 0.3%), slot 3 the token paid out.
const POOL: &str = "
    0 CALLDATALOAD 2 SLOAD MUL 128 MSTORE
    32 CALLDATALOAD SLOAD 1000 MUL 128 MLOAD ADD
    32 CALLDATALOAD 1 XOR SLOAD 128 MLOAD MUL DIV 160 MSTORE
    64 CALLDATALOAD 160 MLOAD LT @fail JUMPI
    32 CALLDATALOAD DUP1 SLOAD 0 CALLDATALOAD ADD SWAP1 SSTORE
    32 CALLDATALOAD 1 XOR DUP1 SLOAD 160 MLOAD SWAP1 SUB SWAP1 SSTORE
    CALLER 0 MSTORE 160 MLOAD 32 MSTORE
    32 192 64 0 0 3 SLOAD GAS CALL ISZERO @fail JUMPI
    160 MLOAD 0 MSTORE 32 0 RETURN";

/// Arithmetic and memory loop; calldata gives the number of rounds.
const COMPUTE: &str = "
    CALLER 32 MSTORE 0 CALLDATALOAD
    :loop 0 MLOAD 2654435761 MUL 32 MLOAD XOR 7 ADD 0 MSTORE 1 SWAP1 SUB DUP1 @loop JUMPI
    POP 64 0 KECCAK256 CALLER SSTORE STOP";

/// Forwards its value to the block builder, like a private-order-flow payment.
const BRIBE: &str = "0 0 0 0 CALLVALUE COINBASE GAS CALL POP STOP";
const VAULT: &str = "CALLER SLOAD CALLVALUE ADD CALLER SSTORE STOP";
/// Stand-ins for the EIP-4788 / EIP-2935 / EIP-7002 / EIP-7251 system contracts.
const BY_TIME: &str = "0 CALLDATALOAD 8191 TIMESTAMP MOD SSTORE STOP";
const BY_NUMBER: &str = "0 CALLDATALOAD 8191 NUMBER MOD SSTORE STOP";
const COUNTER: &str = "0 SLOAD 1 ADD 0 SSTORE STOP";
/// Init code that deploys a one-byte contract, and init code that destroys itself.
const DEPLOY: &str = "7 0 SSTORE 1 0 RETURN";
const VANISH: &str = "7 0 SSTORE CALLER SELFDESTRUCT";

pub struct Shape {
    pub blocks: usize,
    pub txs: usize,
    pub seed: u64,
    /// Percent of transactions that swap on one single pool: the adverse, fully serial case.
    pub hot: usize,
}

fn named(kind: &str, n: usize) -> Address {
    Address::from_word(keccak256(format!("{kind}-{n}")))
}

fn words(list: &[U256]) -> String {
    list.iter().fold("0x".to_owned(), |s, w| s + &hex::encode(w.to_be_bytes::<32>()))
}

pub fn holder_slot(who: Address) -> U256 {
    keccak256(B256::left_padding_from(who.as_slice())).into()
}

pub struct World {
    pub users: usize,
    pub tokens: usize,
    pub pools: usize,
}

pub const WORLD: World = World { users: 12_000, tokens: 300, pools: 150 };

pub fn token(n: usize) -> Address {
    named("token", n)
}

pub fn pool(n: usize) -> Address {
    named("pool", n)
}

pub fn token_code(patch: &str) -> Vec<u8> {
    assemble(&format!("{patch} {TOKEN} {FAIL}"))
}

pub fn generate(shape: &Shape) -> Result<Value, String> {
    let mut rng = Rng(shape.seed);
    let big = U256::from(10u64).pow(U256::from(24u64));
    let gwei = 1_000_000_000u64;
    let rich = "0x3635c9adc5dea00000"; // 1000 ether
    let sources = [
        token_code(""),
        assemble(&format!("{POOL} {FAIL}")),
        assemble(COMPUTE),
        assemble(BRIBE),
        assemble(VAULT),
        assemble(BY_TIME),
        assemble(BY_NUMBER),
        assemble(COUNTER),
    ];
    let mut codes = vec![json!("0x")];
    codes.extend(sources.iter().map(|c| json!(format!("0x{}", hex::encode(c)))));

    let builders: Vec<Address> = (0..6).map(|n| named("builder", n)).collect();
    // Token balances exist only for users who send that token.
    let mut holders: Vec<BTreeSet<usize>> = vec![BTreeSet::new(); WORLD.tokens];
    let mut nonces = std::collections::HashMap::<Address, u64>::new();
    let mut signers = 0u64;
    let start = 26_498_000u64;
    let block_hash = |n: u64| format!("{:#x}", keccak256(format!("block-{n}")));
    let mut blocks = Vec::new();
    for b in 0..shape.blocks as u64 {
        let base = 2 * gwei;
        let builder = builders[rng.skewed(builders.len())];
        let mut txs = Vec::new();
        for t in 0..shape.txs {
            let user = rng.skewed(WORLD.users * 8) % WORLD.users;
            let mut from = named("user", user);
            let mut tx = json!({"type": 2, "max_fee_per_gas": format!("{:#x}", 50 * gwei),
                "max_priority_fee_per_gas": format!("{:#x}", gwei / 100 * (1 + rng.below(200) as u64)),
                "value": "0x0", "input": "0x", "gas": 200_000, "expected_gas_used": 0, "expected_status": true});
            let to = |tx: &mut Value, a: Address| tx["to"] = json!(a);
            let roll = if rng.below(100) < shape.hot { 100 } else { rng.below(100) };
            if t + 1 == shape.txs {
                // The builder pays the proposer last, from the balance its fees arrive on.
                from = builder;
                to(&mut tx, named("proposer", b as usize % 40));
                tx["value"] = json!(format!("{:#x}", gwei * 50_000_000));
            } else if roll < 38 {
                let n = rng.skewed(WORLD.tokens);
                holders[n].insert(user);
                to(&mut tx, token(n));
                let peer = U256::from_be_slice(named("user", rng.skewed(WORLD.users)).as_slice());
                // Now and then more than anyone holds, so that some transfers revert.
                let amount = if rng.below(40) == 0 { big * big } else { U256::from(1 + rng.below(1 << 40)) };
                tx["input"] = json!(words(&[peer, amount]));
            } else if roll < 58 || roll == 100 {
                let n = if roll == 100 { 0 } else { rng.skewed(WORLD.pools) };
                to(&mut tx, pool(n));
                let amount = U256::from(1 + rng.below(1 << 60));
                tx["input"] = json!(words(&[amount, U256::from(rng.below(2)), U256::ZERO]));
                tx["gas"] = json!(300_000);
            } else if roll < 74 {
                to(&mut tx, named("compute", 0));
                tx["input"] = json!(words(&[U256::from(500 + rng.below(13_000))]));
                tx["gas"] = json!(2_000_000);
            } else if roll < 86 {
                to(&mut tx, named("user", rng.skewed(WORLD.users)));
                tx["value"] = json!(format!("{:#x}", 1 + rng.below(1 << 50)));
            } else if roll < 91 {
                to(&mut tx, named("vault", rng.skewed(8)));
                tx["value"] = json!("0x2386f26fc10000");
            } else if roll < 95 {
                to(&mut tx, named("bribe", 0));
                tx["value"] = json!(format!("{:#x}", 1 + rng.below(1 << 50)));
            } else if roll < 97 {
                tx["to"] = json!("");
                let init = assemble(if rng.below(3) == 0 { VANISH } else { DEPLOY });
                tx["input"] = json!(format!("0x{}", hex::encode(init)));
            } else if roll < 98 {
                tx["type"] = json!(3);
                to(&mut tx, named("user", rng.below(WORLD.users)));
                tx["max_fee_per_blob_gas"] = json!(format!("{:#x}", gwei));
                let mut blob = keccak256(b"blob");
                blob.0[0] = 1;
                tx["blob_versioned_hashes"] = json!([blob]);
            } else {
                // Delegate a fresh key to a vault, then call it in the same transaction.
                signers += 1;
                let secret = keccak256(format!("test-signer-{}-{signers}", shape.seed));
                let key = SigningKey::from_slice(secret.as_slice()).map_err(|e| e.to_string())?;
                let public = key.verifying_key().to_encoded_point(false);
                let authority = Address::from_raw_public_key(&public.as_bytes()[1..]);
                let grant = Authorization { chain_id: U256::from(1), address: named("vault", 0), nonce: 0 };
                let (sig, odd): (k256::ecdsa::Signature, k256::ecdsa::RecoveryId) =
                    key.sign_prehash(grant.signature_hash().as_slice()).map_err(|e| e.to_string())?;
                let (r, s) = (U256::from_be_slice(&sig.r().to_bytes()), U256::from_be_slice(&sig.s().to_bytes()));
                tx["type"] = json!(4);
                to(&mut tx, authority);
                tx["value"] = json!("0x5");
                tx["authorization_list"] = json!([{"chain_id": "0x1", "address": grant.address, "nonce": 0,
                    "y_parity": odd.is_y_odd() as u8, "r": format!("{r:#x}"), "s": format!("{s:#x}")}]);
            }
            let nonce = nonces.entry(from).or_default();
            tx["from"] = json!(from);
            tx["nonce"] = json!(*nonce);
            *nonce += 1;
            txs.push(tx);
        }
        let withdrawals: Vec<Value> = (0..16)
            .map(|_| json!({"address": named("user", rng.below(WORLD.users)), "amount_gwei": 1 + rng.below(20_000_000)}))
            .collect();
        blocks.push(json!({"number": start + b, "hash": block_hash(start + b), "parent_hash": block_hash(start + b - 1),
            "timestamp": 1_795_679_591 + 12 * b, "coinbase": builder, "gas_limit": 60_000_000, "gas_used": 0,
            "base_fee": format!("{base:#x}"), "prev_randao": keccak256(format!("randao-{b}")), "excess_blob_gas": 0,
            "parent_beacon_block_root": keccak256(format!("beacon-{b}")), "withdrawals": withdrawals, "transactions": txs}));
    }
    let mut accounts = Vec::new();
    let mut account = |a: Address, balance: &str, nonce: u64, code: usize, storage: Vec<Value>| {
        accounts.push(json!({"address": a, "balance": balance, "nonce": nonce, "code_id": code,
            "first_block": 0, "first_tx": 0, "exact_pre_start": true, "storage": storage}));
    };
    let cell = |k: U256, v: U256| json!([format!("{k:#x}"), format!("{v:#x}"), 0, 0]);
    for n in 0..WORLD.users {
        account(named("user", n), rich, 0, 0, vec![]);
    }
    for n in 0..WORLD.tokens {
        let mut storage: Vec<Value> = holders[n].iter().map(|u| cell(holder_slot(named("user", *u)), big)).collect();
        let pools = (0..WORLD.pools).filter(|p| p % WORLD.tokens == n);
        storage.extend(pools.map(|p| cell(holder_slot(pool(p)), big * U256::from(1000))));
        account(token(n), "0x0", 1, 1, storage);
    }
    for n in 0..WORLD.pools {
        let paid = U256::from_be_slice(token(n % WORLD.tokens).as_slice());
        let reserves = [big, big * U256::from(2), U256::from(997), paid];
        account(pool(n), "0x0", 1, 2, reserves.iter().enumerate().map(|(k, v)| cell(U256::from(k), *v)).collect());
    }
    account(named("compute", 0), "0x0", 1, 3, vec![]);
    account(named("bribe", 0), "0x0", 1, 4, vec![]);
    for n in 0..8 {
        account(named("vault", n), "0x0", 1, 5, vec![]);
    }
    account(bundle::BEACON_ROOTS, "0x0", 1, 6, vec![]);
    account(bundle::HISTORY, "0x0", 1, 7, vec![]);
    account(bundle::WITHDRAWAL_REQUESTS, "0x0", 1, 8, vec![]);
    account(bundle::CONSOLIDATION_REQUESTS, "0x0", 1, 8, vec![]);
    builders.iter().for_each(|b| account(*b, rich, 0, 0, vec![]));

    let mut out = json!({"chain_id": 1, "start_block": start, "end_block": start + shape.blocks as u64 - 1,
        "ancestor_hashes": {}, "codes": codes, "accounts": accounts, "blocks": blocks});

    // Fill in the receipts from the stock serial replay.
    let parsed = bundle::parse(&out)?;
    let nodes = schedule(&parsed);
    let db = reference::genesis(&parsed, &reference::discover(&parsed, &nodes));
    let (outcomes, _) = reference::run(&parsed, &nodes, 0, &Edits::default(), db, |_, _| {});
    let (mut total, mut count) = (0, 0);
    for (node, outcome) in nodes.iter().zip(outcomes) {
        let Step::Tx { index } = node.step else { continue };
        if outcome.status == Status::Invalid {
            return Err(format!("generated an invalid transaction: block {} tx {index}", node.block));
        }
        let tx = &mut out["blocks"][node.block]["transactions"][index];
        tx["expected_gas_used"] = json!(outcome.gas);
        tx["expected_status"] = json!(outcome.status == Status::Success);
        total += outcome.gas;
        count += 1;
    }
    out["total_transactions"] = json!(count);
    out["total_gas_used"] = json!(total);
    Ok(out)
}
