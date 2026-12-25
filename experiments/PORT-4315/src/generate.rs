//! Deterministic synthetic windows in the bundle format of `bench/blocks/fetch.mjs`.
//!
//! The contracts are original and small. They have the state access patterns that matter to a
//! replay: mapping balances, a shared pool with a nested call, compute, creation, destruction in
//! the creating transaction, reverts, and reads of the fee recipient's balance.
use crate::{
    format::{Access, Account, Addr, Blob, Block, Bundle, Fixed, Result, Tx, Withdrawal, Word},
    world::World,
};
use std::collections::BTreeMap;

const START: u64 = 26_498_000;
const GWEI: u128 = 1_000_000_000;
const ETHER: u128 = 1_000_000_000 * GWEI;

#[derive(Clone, Copy, PartialEq)]
pub enum Shape {
    /// Transfers, tokens, swaps on eight pools, compute, creations and failures.
    Mixed,
    /// Every transaction swaps on one pool or reads the fee recipient's balance, so in serial order
    /// each depends on the one before.
    Hot,
    /// Plain transfers: the least work per transaction, so the most relative overhead.
    Tiny,
}

impl std::str::FromStr for Shape {
    type Err = String;
    fn from_str(text: &str) -> std::result::Result<Self, String> {
        match text {
            "mixed" => Ok(Self::Mixed),
            "hot" => Ok(Self::Hot),
            "tiny" => Ok(Self::Tiny),
            _ => Err(format!("unknown shape {text}; use mixed, hot or tiny")),
        }
    }
}

/// Assembles mnemonics, decimal or `0x` literals (shortest PUSH), `:label` and `@label`.
fn assemble(source: &str) -> Result<Vec<u8>> {
    let (mut code, mut labels, mut uses) = (Vec::new(), BTreeMap::new(), Vec::new());
    for token in source.split_whitespace() {
        if let Some(label) = token.strip_prefix(':') {
            labels.insert(label, code.len());
            code.push(0x5b);
            continue;
        }
        if let Some(label) = token.strip_prefix('@') {
            uses.push((label, code.len() + 1));
            code.extend([0x61, 0, 0]);
            continue;
        }
        if token.as_bytes()[0].is_ascii_digit() {
            let value = match token.strip_prefix("0x") {
                Some(hex) => u128::from_str_radix(hex, 16)?,
                None => token.parse()?,
            };
            let bytes = value.to_be_bytes();
            let skip = (value.leading_zeros() as usize / 8).min(15);
            code.push(0x60 + (15 - skip) as u8);
            code.extend(&bytes[skip..]);
            continue;
        }
        let numbered = |prefix: &str, base: u8| {
            token.strip_prefix(prefix)?.parse::<u8>().ok().map(|n| base + n - 1)
        };
        code.push(match token {
            "STOP" => 0x00, "ADD" => 0x01, "MUL" => 0x02, "SUB" => 0x03, "DIV" => 0x04, "MOD" => 0x06,
            "LT" => 0x10, "ISZERO" => 0x15, "AND" => 0x16, "KECCAK256" => 0x20, "BALANCE" => 0x31,
            "CALLER" => 0x33, "CALLDATALOAD" => 0x35, "CODECOPY" => 0x39, "BLOCKHASH" => 0x40,
            "COINBASE" => 0x41, "TIMESTAMP" => 0x42, "NUMBER" => 0x43, "MLOAD" => 0x51, "MSTORE" => 0x52,
            "SLOAD" => 0x54, "SSTORE" => 0x55, "JUMPI" => 0x57, "GAS" => 0x5a, "LOG3" => 0xa3,
            "CALL" => 0xf1, "RETURN" => 0xf3, "REVERT" => 0xfd, "SELFDESTRUCT" => 0xff,
            _ => numbered("DUP", 0x80)
                .or_else(|| numbered("SWAP", 0x90))
                .ok_or_else(|| format!("unknown mnemonic {token}"))?,
        });
    }
    for (label, at) in uses {
        let target = *labels.get(label).ok_or_else(|| format!("unknown label {label}"))? as u16;
        code[at..at + 2].copy_from_slice(&target.to_be_bytes());
    }
    Ok(code)
}

/// `transfer(to, amount)` over `balance[owner] = keccak(owner, 0)`.
const TOKEN: &str = "
    CALLER 0 MSTORE 0 32 MSTORE 64 0 KECCAK256
    DUP1 SLOAD 32 CALLDATALOAD DUP1 DUP3 LT @fail JUMPI
    DUP1 SWAP2 SUB DUP3 SSTORE
    0 CALLDATALOAD 0 MSTORE 64 0 KECCAK256
    DUP1 SLOAD DUP3 ADD SWAP1 SSTORE
    0 MSTORE 0 CALLDATALOAD CALLER 0x5472616e73666572 32 0 LOG3
    1 0 MSTORE 32 0 RETURN
    :fail 0 0 REVERT";

/// `swap(amount, token)`: constant product with a 0.3% fee, then pays out through the token.
const POOL: &str = "
    0 CALLDATALOAD DUP1 997 MUL 0 SLOAD 1 SLOAD
    DUP3 DUP2 MUL DUP3 1000 MUL DUP5 ADD SWAP1 DIV
    DUP1 SWAP2 SUB 1 SSTORE
    SWAP1 DUP4 ADD 0 SSTORE
    CALLER 0 MSTORE DUP1 32 MSTORE
    32 0 64 0 0 32 CALLDATALOAD GAS CALL
    ISZERO @fail JUMPI STOP
    :fail 0 0 REVERT";

/// `work(n)`: a chain of `n` hashes and multiplications, stored under the caller.
const WORK: &str = "
    0 CALLDATALOAD
    :loop DUP1 32 MSTORE 64 0 KECCAK256 DUP1 MUL 0 MSTORE
    1 SWAP1 SUB DUP1 @loop JUMPI
    0 MLOAD CALLER SSTORE STOP";

/// Stores the fee recipient's balance, which every earlier transaction in the block changed.
const FEES: &str = "
    COINBASE BALANCE 0 SSTORE
    1 NUMBER SUB BLOCKHASH NUMBER 255 AND 1 ADD SSTORE STOP";

/// Stand-ins for the system contracts, with a similar number of writes.
const BEACON: &str = "
    TIMESTAMP 8191 TIMESTAMP MOD SSTORE
    0 CALLDATALOAD 8191 TIMESTAMP MOD 8191 ADD SSTORE STOP";
const HISTORY: &str = "0 CALLDATALOAD 8191 1 NUMBER SUB MOD SSTORE STOP";
const QUEUE: &str = "1 0 SLOAD ADD 0 SSTORE STOP";

/// SplitMix64.
struct Random(u64);
impl Random {
    fn below(&mut self, bound: usize) -> usize {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut mixed = self.0;
        mixed = (mixed ^ (mixed >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        ((mixed ^ (mixed >> 31)) % bound as u64) as usize
    }
}

fn number(value: u128) -> Word {
    let mut out = [0; 32];
    out[16..].copy_from_slice(&value.to_be_bytes());
    Fixed(out)
}
fn padded(address: Addr) -> Word {
    let mut out = [0; 32];
    out[12..].copy_from_slice(&address.0);
    Fixed(out)
}
fn suffix(hash: Word) -> Addr {
    let mut out = [0; 20];
    out.copy_from_slice(&hash.0[12..]);
    Fixed(out)
}
fn named(label: &str, index: usize) -> Addr {
    suffix(World::code_hash(format!("{label}:{index}").as_bytes()))
}
fn words(values: &[Word]) -> Blob {
    Blob(values.iter().flat_map(|value| value.0).collect())
}
/// The storage slot of `balance[owner]` in `TOKEN`.
fn balance_slot(owner: Addr) -> Word {
    World::code_hash(&words(&[padded(owner), Word::default()]).0)
}
/// The address a creation by `sender` at `nonce` (below 256) deploys to.
fn created(sender: Addr, nonce: u64) -> Addr {
    let tail: Vec<u8> = match nonce {
        0 => vec![0x80],
        1..=127 => vec![nonce as u8],
        _ => vec![0x81, nonce as u8],
    };
    let mut rlp = vec![0xc0 + 21 + tail.len() as u8, 0x94];
    rlp.extend(sender.0);
    rlp.extend(tail);
    suffix(World::code_hash(&rlp))
}
/// Init code that stores one slot and deploys `runtime`.
fn init(runtime: &[u8]) -> Result<Vec<u8>> {
    // The prefix length feeds back into its own CODECOPY operand, so fix the operand's width.
    let head = |offset: usize| {
        let len = runtime.len();
        assemble(&format!("CALLER 0 SSTORE {len} {offset} 0 CODECOPY {len} 0 RETURN"))
    };
    let offset = head(1)?.len();
    let mut code = head(offset)?;
    code.extend(runtime);
    Ok(code)
}

pub fn bundle(shape: Shape, blocks: usize, txs: usize, seed: u64) -> Result<Bundle> {
    let mut random = Random(seed);
    let senders: Vec<Addr> = (0..(blocks * txs / 20).clamp(8, 4096)).map(|n| named("sender", n)).collect();
    let mut nonces = vec![0u64; senders.len()];
    let tokens: Vec<Addr> = (0..4).map(|n| named("token", n)).collect();
    let pools: Vec<Addr> = (0..8).map(|n| named("pool", n)).collect();
    let (work, fees) = (named("work", 0), named("fees", 0));
    let mut codes = vec![Blob::default()];
    let mut accounts = Vec::new();
    let mut add = |address, balance: u128, code: Option<&str>, storage: Vec<(Word, Word)>| -> Result<()> {
        let code_id = match code {
            None => 0,
            Some(source) => {
                let code = Blob(assemble(source)?);
                codes.iter().position(|known| *known == code).unwrap_or_else(|| {
                    codes.push(code);
                    codes.len() - 1
                })
            }
        };
        accounts.push(Account {
            address,
            balance: number(balance),
            nonce: u64::from(code_id != 0),
            code_id,
            first_block: 0,
            first_tx: 0,
            exact_pre_start: true,
            storage: storage.into_iter().map(|(key, value)| (key, value, 0, 0)).collect(),
        });
        Ok(())
    };
    for sender in &senders {
        add(*sender, 1000 * ETHER, None, vec![])?;
    }
    for token in &tokens {
        let owners = senders.iter().map(|owner| (balance_slot(*owner), number(1_000_000 * ETHER)));
        let pools = pools.iter().map(|owner| (balance_slot(*owner), number(1_000_000_000 * ETHER)));
        add(*token, 0, Some(TOKEN), owners.chain(pools).collect())?;
    }
    for pool in &pools {
        let reserves = vec![(number(0), number(1_000_000 * ETHER)), (number(1), number(3_000_000 * ETHER))];
        add(*pool, 0, Some(POOL), reserves)?;
    }
    add(work, 0, Some(WORK), vec![])?;
    add(fees, 0, Some(FEES), vec![])?;
    for (address, code) in [
        ("0x000f3df6d732807ef1319fb7b8bb8522d0beac02", BEACON),
        ("0x0000f90827f1c53a10cb7a02335b175320002935", HISTORY),
        ("0x00000961ef480eb55e80d19ad83579a64c007002", QUEUE),
        ("0x0000bbddc7ce488642fb579f8b00f3a590007251", QUEUE),
    ] {
        add(Addr::parse(address)?, 0, Some(code), vec![])?;
    }

    let hash = |number: u64| World::code_hash(format!("block:{seed}:{number}").as_bytes());
    let runtime = assemble(WORK)?;
    let mut deployed: Vec<Addr> = Vec::new();
    let mut out = Vec::new();
    for index in 0..blocks {
        let height = START + index as u64;
        let mut transactions = Vec::new();
        let mut blobs = 0;
        // Contracts can be called from the block after their creation.
        let callable = deployed.len();
        for _ in 0..txs {
            let who = random.below(senders.len());
            let (from, nonce) = (senders[who], nonces[who]);
            nonces[who] += 1;
            let other = senders[random.below(senders.len())];
            let mut tx = Tx {
                r#type: 2,
                from,
                to: other.to_string(),
                nonce,
                gas: 200_000,
                gas_price: number(2 * GWEI),
                max_fee_per_gas: number(3 * GWEI),
                max_priority_fee_per_gas: number(GWEI),
                max_fee_per_blob_gas: Word::default(),
                value: Word::default(),
                input: Blob::default(),
                access_list: vec![],
                blob_versioned_hashes: vec![],
                authorization_list: vec![],
                expected_gas_used: 0,
                expected_status: true,
            };
            let amount = 1 + random.below(1_000_000_000) as u128;
            let token = tokens[random.below(tokens.len())];
            let swap = |tx: &mut Tx, pool: Addr| {
                tx.to = pool.to_string();
                tx.input = words(&[number(amount * GWEI), padded(token)]);
            };
            let choice = match shape {
                Shape::Mixed => random.below(100),
                Shape::Hot => [45, 45, 45, 80][random.below(4)],
                Shape::Tiny => 0,
            };
            match choice {
                0..15 => {
                    tx.value = number(amount);
                    tx.gas = 21_000;
                    tx.r#type = if choice < 5 { 0 } else { 2 };
                }
                15..45 => {
                    tx.to = token.to_string();
                    tx.input = words(&[padded(other), number(amount)]);
                    if choice < 20 {
                        tx.r#type = 1;
                        tx.access_list = vec![Access { address: token, storage_keys: vec![balance_slot(from)] }];
                    }
                }
                45..60 => {
                    let pool = if shape == Shape::Hot { pools[0] } else { pools[random.below(pools.len())] };
                    swap(&mut tx, pool);
                }
                60..78 => {
                    tx.to = work.to_string();
                    tx.gas = 2_000_000;
                    tx.input = words(&[number(100 + random.below(4000) as u128)]);
                }
                78..83 => tx.to = fees.to_string(),
                83..87 => {
                    // The tail makes every deployed code distinct.
                    let mut runtime = runtime.clone();
                    runtime.extend(hash(height ^ (nonce << 32) ^ ((who as u64) << 40)).0);
                    tx.input = Blob(init(&runtime)?);
                    tx.to = String::new();
                    deployed.push(created(from, nonce));
                }
                87..90 => {
                    tx.input = Blob(assemble("1 1 SSTORE CALLER SELFDESTRUCT")?);
                    tx.to = String::new();
                    tx.value = number(amount);
                }
                90..94 if callable > 0 => {
                    tx.to = deployed[random.below(callable)].to_string();
                    tx.input = words(&[number(50)]);
                }
                90..97 => {
                    // More than the balance: reverts.
                    tx.to = token.to_string();
                    tx.input = words(&[padded(other), number(u128::MAX)]);
                }
                97..98 => {
                    tx.to = work.to_string();
                    tx.input = words(&[number(1_000_000)]); // Runs out of gas.
                }
                _ => {
                    swap(&mut tx, pools[0]);
                    if blobs < 6 {
                        blobs += 1;
                        let mut versioned = hash(height);
                        versioned.0[0] = 1;
                        tx.r#type = 3;
                        tx.blob_versioned_hashes = vec![versioned];
                        tx.max_fee_per_blob_gas = number(GWEI);
                    }
                }
            }
            transactions.push(tx);
        }
        out.push(Block {
            number: height,
            hash: hash(height),
            parent_hash: hash(height - 1),
            timestamp: 1_795_679_591 + 12 * index as u64,
            coinbase: named("builder", index % 3),
            gas_limit: 60_000_000,
            gas_used: 0,
            base_fee: number(GWEI),
            prev_randao: hash(height ^ (1 << 40)),
            excess_blob_gas: 0,
            blob_gas_used: blobs * 131_072,
            parent_beacon_block_root: hash(height ^ (1 << 41)),
            withdrawals: (0..16)
                .map(|n| Withdrawal { address: named("validator", (index * 16 + n) % 200), amount_gwei: 19_000_000 })
                .collect(),
            transactions,
        });
    }
    if nonces.iter().any(|nonce| *nonce > 255) {
        return Err("too many transactions per sender for this generator".into());
    }
    Ok(Bundle {
        schema: "guillotine-mainnet-blocks-v2".into(),
        chain_id: 1,
        hardfork: "OSAKA".into(),
        start_block: START,
        end_block: START + blocks as u64 - 1,
        block_count: blocks,
        total_transactions: blocks * txs,
        total_gas_used: 0,
        ancestor_hashes: (START - 256..START).map(|n| (n.to_string(), hash(n))).collect(),
        codes,
        accounts,
        blocks: out,
    })
}
