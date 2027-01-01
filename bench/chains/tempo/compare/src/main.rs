//! Head-to-head in-process Tempo (`4217`, T0) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 Tempo-tuned configs: default fresh-EVM vs persistent pre-analyzed).
//!
//! `revm` has no Tempo support, so this file carries an independent Rust
//! implementation of the Tempo T0 rules the workloads use, running on revm's
//! `CacheDB`: TIP-20 fee payment (`ceil(gas * price / 1e12)`), the fee manager
//! pre/post collection with the Fee AMM swap at 0.9970, the TIP-20 `transfer`
//! precompile with upstream storage metering, 2D nonces, type `0x76` intrinsic gas
//! and P256 signature verification. Contract workloads execute on revm's
//! interpreter (Osaka) between the fee pre-charge and settlement.
//!
//! It is a second implementation of the same reading of `tempoxyz/tempo`, not the
//! upstream client: it proves the two implementations agree, wei for wei.
//!
//! Enforces 0-tolerance parity on `success`, `gas_used`, TIP-20 fee spent,
//! validator credit, sender / recipient / fee manager balances, pool reserves and
//! `slot0` across EVERY engine & config.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::result::ExecutionResult,
    database::CacheDB,
    database_interface::{Database, EmptyDB},
    precompile::secp256r1::verify_impl,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    env,
    ffi::CString,
    path::Path,
    time::Instant,
};

#[repr(C)]
struct TempoBenchInput {
    profile_id: u8,
    workload_id: u8,
    warmup: u32,
    iters: u32,
}

#[repr(C)]
#[derive(Default, Debug, Clone, Copy, PartialEq)]
struct TempoBenchOutcome {
    success: u8,
    gas_used: u64,
    fee_spent_lo: u64,
    validator_credit_lo: u64,
    sender_balance_lo: u64,
    recipient_balance_lo: u64,
    fee_manager_balance_lo: u64,
    pool_user_lo: u64,
    pool_validator_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct TempoP256Fixture {
    hash: [u8; 32],
    r: [u8; 32],
    s: [u8; 32],
    x: [u8; 32],
    y: [u8; 32],
    signer: [u8; 20],
}

type BenchFn = unsafe extern "C" fn(*const TempoBenchInput, *mut TempoBenchOutcome) -> i32;
type FixtureFn = unsafe extern "C" fn(*mut TempoP256Fixture) -> i32;

const PATH_USD: Address = address!("0x20C0000000000000000000000000000000000000");
const USD_B: Address = address!("0x20C0000000000000000000000000000000000002");
const FM: Address = address!("0xfeec000000000000000000000000000000000000");
const NONCE_MANAGER: Address = address!("0x4E4F4E4345000000000000000000000000000000");
const SENDER: Address = address!("0x00000000000000000000000000000000000A11CE");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000B0B");
const RECIPIENT_2: Address = address!("0x00000000000000000000000000000000000CA401");
const VALIDATOR: Address = address!("0x00000000000000000000000000000000000007A1");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000C0DE");

const INITIAL_BALANCE: u64 = 1_000_000_000_000;
const POOL_RESERVE: u64 = 500_000_000;
const BASE_FEE: u64 = 10_000_000_000;
const MAX_FEE: u64 = 12_000_000_000;
const PRIORITY_FEE: u64 = 1_000_000_000;
const PRICE: u64 = BASE_FEE + PRIORITY_FEE;
const TIMESTAMP: u64 = 1_768_000_000;
const BATCH_NONCE_KEY: u64 = 7;
const SCALING: u128 = 1_000_000_000_000;

// TIP-20 storage slots (tip20.layout.json).
const SLOT_CURRENCY: u64 = 4;
const SLOT_POLICY: u64 = 7;
const SLOT_BALANCES: u64 = 9;
const SLOT_PAUSED: u64 = 12;
const SLOT_SUPPLY_CAP: u64 = 13;
const SLOT_GLOBAL_REWARD: u64 = 15;
const SLOT_REWARD_INFO: u64 = 17;
// Fee manager storage slots (fee_manager.layout.json).
const SLOT_VALIDATOR_TOKENS: u64 = 0;
const SLOT_USER_TOKENS: u64 = 1;
const SLOT_COLLECTED_FEES: u64 = 2;
const SLOT_POOLS: u64 = 3;

const COMPUTE_CLZ_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];
const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
];

#[derive(Clone, Copy, PartialEq)]
enum Workload {
    Tip20Transfer,
    FeeAmmSettlement,
    TempoBatch3,
    TempoP256,
    ComputeClz,
    KeccakMapping,
}

impl Workload {
    const ALL: [Workload; 6] = [
        Workload::Tip20Transfer,
        Workload::FeeAmmSettlement,
        Workload::TempoBatch3,
        Workload::TempoP256,
        Workload::ComputeClz,
        Workload::KeccakMapping,
    ];
    fn id(self) -> u8 {
        self as u8
    }
    fn name(self) -> &'static str {
        match self {
            Workload::Tip20Transfer => "tip20_payment_pathusd",
            Workload::FeeAmmSettlement => "fee_amm_settlement_swap",
            Workload::TempoBatch3 => "tempo_0x76_batch_3_transfers",
            Workload::TempoP256 => "tempo_0x76_p256_passkey",
            Workload::ComputeClz => "compute_clz_loop_200",
            Workload::KeccakMapping => "keccak_mapping_slot_64",
        }
    }
    fn code(self) -> Option<&'static [u8]> {
        match self {
            Workload::ComputeClz => Some(COMPUTE_CLZ_CODE),
            Workload::KeccakMapping => Some(KECCAK_MAPPING_CODE),
            _ => None,
        }
    }
}

fn word(address: Address) -> U256 {
    U256::from_be_slice(address.as_slice())
}

fn map_slot(key: U256, base: U256) -> U256 {
    let mut buf = [0u8; 64];
    buf[..32].copy_from_slice(&key.to_be_bytes::<32>());
    buf[32..].copy_from_slice(&base.to_be_bytes::<32>());
    U256::from_be_bytes(keccak256(buf).0)
}

fn balance_slot(account: Address) -> U256 {
    map_slot(word(account), U256::from(SLOT_BALANCES))
}

fn pool_slot() -> U256 {
    // PoolKey::get_id = keccak256(abi.encode(userToken, validatorToken)).
    map_slot(map_slot(word(PATH_USD), word(USD_B)), U256::from(SLOT_POOLS))
}

fn transfer_data(to: Address, amount: u64) -> Vec<u8> {
    let mut out = vec![0xa9, 0x05, 0x9c, 0xbb];
    out.extend_from_slice(&word(to).to_be_bytes::<32>());
    out.extend_from_slice(&U256::from(amount).to_be_bytes::<32>());
    out
}

fn calldata_tokens(data: &[u8]) -> u64 {
    data.iter().map(|b| if *b == 0 { 1 } else { 4 }).sum()
}

/// `calc_gas_balance_spending`: ceil(gas * price / 1e12).
fn fee_amount(gas: u64, price: u64) -> U256 {
    U256::from((gas as u128 * price as u128).div_ceil(SCALING))
}

/// Tempo T0 protocol layer over revm's `CacheDB`, with EIP-2929 warmth and
/// transaction-original values tracked per transaction.
struct Layer<'a> {
    db: &'a mut CacheDB<EmptyDB>,
    warm: HashSet<(Address, U256)>,
    originals: HashMap<(Address, U256), U256>,
    gas_left: u64,
    metered: bool,
}

/// A reverted or halted precompile call.
struct Failed;

impl<'a> Layer<'a> {
    fn new(db: &'a mut CacheDB<EmptyDB>) -> Self {
        Self { db, warm: HashSet::with_capacity(64), originals: HashMap::with_capacity(64), gas_left: 0, metered: false }
    }

    fn charge(&mut self, gas: u64) -> Result<(), Failed> {
        if !self.metered {
            return Ok(());
        }
        if self.gas_left < gas {
            self.gas_left = 0;
            return Err(Failed);
        }
        self.gas_left -= gas;
        Ok(())
    }

    /// Returns (value, original, is_cold).
    fn touch(&mut self, address: Address, slot: U256) -> (U256, U256, bool) {
        let value = self.db.storage(address, slot).unwrap();
        let cold = self.warm.insert((address, slot));
        let original = *self.originals.entry((address, slot)).or_insert(value);
        (value, original, cold)
    }

    fn sload(&mut self, address: Address, slot: U256) -> Result<U256, Failed> {
        let (value, _, cold) = self.touch(address, slot);
        self.charge(100)?;
        if cold {
            self.charge(2_000)?;
        }
        Ok(value)
    }

    fn sstore(&mut self, address: Address, slot: U256, new: U256) -> Result<(), Failed> {
        let (value, original, cold) = self.touch(address, slot);
        self.db.insert_account_storage(address, slot, new).unwrap();
        let mut gas = 100 + if cold { 2_100 } else { 0 };
        if new != value && original == value {
            gas += if original.is_zero() { 19_900 } else { 2_800 };
        }
        self.charge(gas)
    }

    fn log(&mut self, topics: u64, data_len: u64) -> Result<(), Failed> {
        self.charge(375 + 375 * topics + 8 * data_len)
    }

    /// `update_rewards` before T8; returns true when the holder is opted in.
    fn update_rewards(&mut self, token: Address, holder: Address) -> Result<bool, Failed> {
        let base = map_slot(word(holder), U256::from(SLOT_REWARD_INFO));
        let delegate = self.sload(token, base)?;
        let paid = self.sload(token, base + U256::from(1))?;
        let _balance = self.sload(token, base + U256::from(2))?;
        let global = self.sload(token, U256::from(SLOT_GLOBAL_REWARD))?;
        // The workloads never distribute rewards, so the accumulator never moves.
        assert_eq!(global, paid, "reward accrual is outside the benchmark workloads");
        Ok(!delegate.is_zero())
    }

    fn increment_balance(&mut self, token: Address, account: Address, amount: U256) -> Result<(), Failed> {
        let slot = balance_slot(account);
        let current = self.sload(token, slot)?;
        self.sstore(token, slot, current + amount)
    }

    fn decrement_balance(&mut self, token: Address, account: Address, amount: U256) -> Result<(), Failed> {
        let slot = balance_slot(account);
        let current = self.sload(token, slot)?;
        if current < amount {
            return Err(Failed);
        }
        self.sstore(token, slot, current - amount)
    }

    fn check_not_paused(&mut self, token: Address) -> Result<(), Failed> {
        if self.sload(token, U256::from(SLOT_PAUSED))? & U256::from(0xff) != U256::ZERO { Err(Failed) } else { Ok(()) }
    }

    /// `ensure_transfer_authorized` for the built-in allow-all policy.
    fn ensure_authorized(&mut self, token: Address) -> Result<(), Failed> {
        let policy: U256 = self.sload(token, U256::from(SLOT_POLICY))? >> 160usize;
        if policy == U256::from(1) { Ok(()) } else { Err(Failed) }
    }

    fn currency_is_usd(&mut self, token: Address) -> Result<bool, Failed> {
        Ok(self.sload(token, U256::from(SLOT_CURRENCY))? == short_string(b"USD"))
    }

    /// `TIP20Token::call` for `transfer(address,uint256)`.
    fn tip20_transfer(&mut self, token: Address, from: Address, input: &[u8]) -> Result<(), Failed> {
        self.charge((input.len() as u64).div_ceil(32) * 6)?;
        self.charge(100)?; // token account is the warm call target
        assert_eq!(&input[..4], &[0xa9, 0x05, 0x9c, 0xbb]);
        let to = Address::from_slice(&input[16..36]);
        let amount = U256::from_be_slice(&input[36..68]);
        self.check_not_paused(token)?;
        if to.is_zero() || to.as_slice()[..12] == PATH_USD.as_slice()[..12] {
            return Err(Failed);
        }
        self.ensure_authorized(token)?;
        self.charge(100)?; // keychain transient probe
        let from_slot = balance_slot(from);
        let from_balance = self.sload(token, from_slot)?;
        if amount > from_balance {
            return Err(Failed);
        }
        let from_in = self.update_rewards(token, from)?;
        let to_in = self.update_rewards(token, to)?;
        assert!(!from_in && !to_in);
        self.sstore(token, from_slot, from_balance - amount)?;
        self.increment_balance(token, to, amount)?;
        self.log(3, 32)
    }

    /// `resolve_fee_token` + balance check for a payer whose calls are TIP-20 transfers
    /// (`inferred`) or anything else.
    fn resolve_fee_token(&mut self, payer: Address, inferred: Option<Address>, gas_limit: u64) -> Address {
        let stored = self.sload(FM, map_slot(word(payer), U256::from(SLOT_USER_TOKENS))).ok().unwrap();
        let mut token = PATH_USD;
        if !stored.is_zero() {
            token = Address::from_word(B256::from(stored.to_be_bytes::<32>()));
        } else if let Some(candidate) = inferred {
            if self.currency_is_usd(candidate).ok().unwrap() {
                token = candidate;
            }
        }
        assert!(self.currency_is_usd(token).ok().unwrap());
        let balance = self.sload(token, balance_slot(payer)).ok().unwrap();
        assert!(balance >= fee_amount(gas_limit, MAX_FEE), "insufficient fee token balance");
        token
    }

    fn validator_token(&mut self) -> Address {
        let stored = self.sload(FM, map_slot(word(VALIDATOR), U256::from(SLOT_VALIDATOR_TOKENS))).ok().unwrap();
        if stored.is_zero() { PATH_USD } else { Address::from_word(B256::from(stored.to_be_bytes::<32>())) }
    }

    /// `collect_fee_pre_tx`.
    fn collect_fee_pre(&mut self, payer: Address, token: Address, max_amount: U256) -> Result<(), Failed> {
        let wanted = self.validator_token();
        self.ensure_authorized(token)?;
        self.check_not_paused(token)?;
        self.update_rewards(token, payer)?;
        self.decrement_balance(token, payer, max_amount)?;
        self.increment_balance(token, FM, max_amount)?;
        if token != wanted {
            let pool = self.sload(FM, pool_slot())?;
            let reserve_validator: U256 = pool >> 128usize;
            let out = max_amount * U256::from(9_970) / U256::from(10_000);
            if reserve_validator.is_zero() || reserve_validator < out {
                return Err(Failed);
            }
        }
        Ok(())
    }

    /// `collect_fee_post_tx`; the validator credit is written to the collected-fees slot.
    fn collect_fee_post(&mut self, payer: Address, token: Address, spent: U256, refund: U256) -> Result<(), Failed> {
        self.log(3, 32)?;
        if !refund.is_zero() {
            self.update_rewards(token, payer)?;
            self.decrement_balance(token, FM, refund)?;
            self.increment_balance(token, payer, refund)?;
        }
        let wanted = self.validator_token();
        let mut credit = spent;
        if token != wanted {
            credit = spent * U256::from(9_970) / U256::from(10_000);
            if !spent.is_zero() {
                let pool = self.sload(FM, pool_slot())?;
                let mask = (U256::from(1) << 128usize) - U256::from(1);
                let user = (pool & mask) + spent;
                let validator: U256 = pool >> 128usize;
                if credit > validator {
                    return Err(Failed);
                }
                self.sstore(FM, pool_slot(), user | ((validator - credit) << 128usize))?;
            }
        }
        if !credit.is_zero() {
            let slot = map_slot(word(wanted), map_slot(word(VALIDATOR), U256::from(SLOT_COLLECTED_FEES)));
            let current = self.sload(FM, slot)?;
            self.sstore(FM, slot, current + credit)?;
        }
        Ok(())
    }
}

fn short_string(text: &[u8]) -> U256 {
    let mut buf = [0u8; 32];
    buf[..text.len()].copy_from_slice(text);
    buf[31] = (text.len() * 2) as u8;
    U256::from_be_bytes(buf)
}

fn seed_token(db: &mut CacheDB<EmptyDB>, token: Address) {
    let code = Bytecode::new_raw(Bytes::from_static(&[0xEF]));
    db.insert_account_info(
        token,
        AccountInfo { balance: U256::ZERO, nonce: 1, code_hash: code.hash_slow(), code: Some(code), ..Default::default() },
    );
    db.insert_account_storage(token, U256::from(SLOT_CURRENCY), short_string(b"USD")).unwrap();
    db.insert_account_storage(token, U256::from(SLOT_POLICY), U256::from(1) << 160usize).unwrap();
    db.insert_account_storage(token, U256::from(SLOT_SUPPLY_CAP), U256::from(u128::MAX)).unwrap();
}

fn build_db(wl: Workload, passkey: Address, preanalyze: bool) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::new(EmptyDB::default());
    seed_token(&mut db, PATH_USD);
    seed_token(&mut db, USD_B);
    // revm's interpreter needs a native balance to admit a transaction; Tempo has
    // none, so this scratch balance is never compared.
    db.insert_account_info(
        SENDER,
        AccountInfo { balance: U256::from(u128::MAX), nonce: 0, code_hash: B256::ZERO, code: None, ..Default::default() },
    );
    db.insert_account_storage(PATH_USD, balance_slot(SENDER), U256::from(INITIAL_BALANCE)).unwrap();
    db.insert_account_storage(PATH_USD, balance_slot(passkey), U256::from(INITIAL_BALANCE)).unwrap();
    db.insert_account_storage(FM, pool_slot(), U256::from(POOL_RESERVE) << 128usize).unwrap();
    db.insert_account_storage(USD_B, balance_slot(FM), U256::from(POOL_RESERVE)).unwrap();
    if wl == Workload::FeeAmmSettlement {
        db.insert_account_storage(FM, map_slot(word(VALIDATOR), U256::from(SLOT_VALIDATOR_TOKENS)), word(USD_B)).unwrap();
    }
    if let Some(code) = wl.code() {
        let bc = if preanalyze {
            Bytecode::new_legacy(Bytes::copy_from_slice(code))
        } else {
            Bytecode::new_raw(Bytes::copy_from_slice(code))
        };
        db.insert_account_info(
            CONTRACT,
            AccountInfo { balance: U256::ZERO, nonce: 1, code_hash: bc.hash_slow(), code: Some(bc), ..Default::default() },
        );
    }
    db
}

/// P256 passkey check of `tempo_0x76_p256_passkey`: pre-hash, low-s, verify, derive.
fn verify_passkey(fx: &TempoP256Fixture) -> Address {
    const P256N_HALF: [u8; 32] = [
        0x7F, 0xFF, 0xFF, 0xFF, 0x80, 0x00, 0x00, 0x00, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xDE, 0x73,
        0x7D, 0x56, 0xD3, 0x8B, 0xCF, 0x42, 0x79, 0xDC, 0xE5, 0x61, 0x7E, 0x31, 0x92, 0xA8,
    ];
    assert!(fx.s <= P256N_HALF, "high-s P256 signature");
    let digest = Sha256::digest(fx.hash);
    let mut input = [0u8; 160];
    input[..32].copy_from_slice(&digest);
    input[32..64].copy_from_slice(&fx.r);
    input[64..96].copy_from_slice(&fx.s);
    input[96..128].copy_from_slice(&fx.x);
    input[128..].copy_from_slice(&fx.y);
    assert!(verify_impl(&input), "P256 signature must verify");
    let mut public_key = [0u8; 64];
    public_key[..32].copy_from_slice(&fx.x);
    public_key[32..].copy_from_slice(&fx.y);
    Address::from_slice(&keccak256(public_key).0[12..])
}

struct Plan {
    sender: Address,
    calls: Vec<Vec<u8>>,
    gas_limit: u64,
    intrinsic: u64,
    floor: u64,
    nonce_key: u64,
}

fn plan(wl: Workload, passkey: Address) -> Plan {
    let pay_1 = transfer_data(RECIPIENT, 1_000_000);
    let tokens = calldata_tokens(&pay_1);
    match wl {
        Workload::Tip20Transfer | Workload::FeeAmmSettlement => Plan {
            sender: SENDER,
            calls: vec![pay_1],
            gas_limit: 100_000,
            intrinsic: 21_000 + tokens * 4,
            floor: 21_000 + tokens * 10,
            nonce_key: 0,
        },
        Workload::TempoBatch3 => {
            let calls = vec![pay_1, transfer_data(RECIPIENT_2, 2_000_000), transfer_data(RECIPIENT, 3_000_000)];
            let all: u64 = calls.iter().map(|c| calldata_tokens(c)).sum();
            // base + 2 extra calls (cold account each) + calldata + new 2D nonce key.
            Plan { sender: SENDER, calls, gas_limit: 300_000, intrinsic: 21_000 + 2 * 2_600 + all * 4 + 22_100, floor: 21_000 + all * 10, nonce_key: BATCH_NONCE_KEY }
        }
        Workload::TempoP256 => Plan {
            sender: passkey,
            calls: vec![pay_1],
            gas_limit: 150_000,
            // base + P256 surcharge (8,000 - 3,000) + calldata.
            intrinsic: 21_000 + 5_000 + tokens * 4,
            floor: 21_000 + tokens * 10,
            nonce_key: 0,
        },
        Workload::ComputeClz | Workload::KeccakMapping => {
            Plan { sender: SENDER, calls: vec![], gas_limit: 1_000_000, intrinsic: 21_000, floor: 21_000, nonce_key: 0 }
        }
    }
}

/// What the timed section produces; state is read back later by `collect_outcome`.
struct TxExecution {
    success: bool,
    gas_used: u64,
    spent: U256,
}

/// One Tempo transaction on `db`. `run_evm` executes the contract call on revm and
/// returns (success, gas_used) for contract workloads.
fn run_tx(
    db: &mut CacheDB<EmptyDB>,
    wl: Workload,
    p: &Plan,
    fx: &TempoP256Fixture,
    run_evm: &mut dyn FnMut(&mut CacheDB<EmptyDB>) -> (bool, u64),
) -> TxExecution {
    if wl == Workload::TempoP256 {
        assert_eq!(verify_passkey(fx), p.sender);
    }
    let is_contract = p.calls.is_empty();
    let mut layer = Layer::new(db);
    if p.nonce_key != 0 {
        let slot = map_slot(U256::from(p.nonce_key), map_slot(word(p.sender), U256::ZERO));
        let current = layer.sload(NONCE_MANAGER, slot).ok().unwrap();
        assert!(current.is_zero());
        layer.sstore(NONCE_MANAGER, slot, U256::from(1)).ok().unwrap();
    }
    let inferred = if is_contract { None } else { Some(PATH_USD) };
    let token = layer.resolve_fee_token(p.sender, inferred, p.gas_limit);
    let collected = fee_amount(p.gas_limit, PRICE);
    assert!(layer.collect_fee_pre(p.sender, token, collected).is_ok(), "fee collection failed");

    let (success, gas_used) = if is_contract {
        run_evm(layer.db)
    } else {
        layer.metered = true;
        layer.gas_left = p.gas_limit - p.intrinsic;
        let mut ok = true;
        for call in &p.calls {
            if layer.tip20_transfer(PATH_USD, p.sender, call).is_err() {
                ok = false;
                break;
            }
        }
        let raw = p.gas_limit - layer.gas_left;
        layer.metered = false;
        (ok, raw.max(p.floor))
    };

    let spent = fee_amount(gas_used, PRICE);
    layer.collect_fee_post(p.sender, token, spent, collected - spent).ok().unwrap();
    TxExecution { success, gas_used, spent }
}

/// Reads the parity fields back from `db`. Call this after the timer has stopped.
fn collect_outcome(db: &mut CacheDB<EmptyDB>, sender: Address, tx: &TxExecution) -> TempoBenchOutcome {
    let validator_token = db.storage(FM, map_slot(word(VALIDATOR), U256::from(SLOT_VALIDATOR_TOKENS))).unwrap();
    let credit_token = if validator_token.is_zero() { word(PATH_USD) } else { validator_token };
    let credit_slot = map_slot(credit_token, map_slot(word(VALIDATOR), U256::from(SLOT_COLLECTED_FEES)));
    let pool = db.storage(FM, pool_slot()).unwrap();
    TempoBenchOutcome {
        success: u8::from(tx.success),
        gas_used: tx.gas_used,
        fee_spent_lo: tx.spent.to::<u64>(),
        validator_credit_lo: db.storage(FM, credit_slot).unwrap().to::<u64>(),
        sender_balance_lo: db.storage(PATH_USD, balance_slot(sender)).unwrap().to::<u64>(),
        recipient_balance_lo: db.storage(PATH_USD, balance_slot(RECIPIENT)).unwrap().to::<u64>(),
        fee_manager_balance_lo: db.storage(PATH_USD, balance_slot(FM)).unwrap().to::<u64>(),
        pool_user_lo: pool.as_limbs()[0],
        pool_validator_lo: pool.as_limbs()[2],
        slot0_lo: db.storage(CONTRACT, U256::ZERO).unwrap().as_limbs()[0],
        median_ns: 0.0,
    }
}

fn bench_revm_tempo(wl: Workload, fx: &TempoP256Fixture, persistent_vm: bool, warmup: u32, iters: u32) -> TempoBenchOutcome {
    let passkey = Address::from_slice(&fx.signer);
    let base_db = build_db(wl, passkey, persistent_vm);
    let p = plan(wl, passkey);

    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = 4_217;
    let block = BlockEnv {
        number: U256::from(1_000u64),
        beneficiary: VALIDATOR,
        timestamp: U256::from(TIMESTAMP),
        gas_limit: 500_000_000,
        basefee: BASE_FEE,
        ..Default::default()
    };
    let make_tx = || {
        TxEnv::builder()
            .caller(SENDER)
            .kind(TxKind::Call(CONTRACT))
            .nonce(0)
            .gas_limit(p.gas_limit)
            .gas_price(MAX_FEE as u128)
            .gas_priority_fee(Some(PRIORITY_FEE as u128))
            .chain_id(Some(4_217))
            .build()
            .unwrap()
    };
    let mut reusable =
        Context::mainnet().with_db(base_db.clone()).with_cfg(cfg.clone()).with_block(block.clone()).build_mainnet();

    let mut samples = Vec::with_capacity(iters as usize);
    let mut last = TempoBenchOutcome::default();
    for i in 0..(warmup + iters) {
        let mut db = base_db.clone();
        let t0 = Instant::now();
        let mut run_evm = |db: &mut CacheDB<EmptyDB>| -> (bool, u64) {
            if persistent_vm {
                std::mem::swap(&mut reusable.ctx.journaled_state.database, db);
                let res = reusable.transact_commit(make_tx()).unwrap();
                std::mem::swap(&mut reusable.ctx.journaled_state.database, db);
                (matches!(res, ExecutionResult::Success { .. }), res.tx_gas_used())
            } else {
                let mut evm = Context::mainnet()
                    .with_db(std::mem::take(db))
                    .with_cfg(cfg.clone())
                    .with_block(block.clone())
                    .build_mainnet();
                let res = evm.transact_commit(make_tx()).unwrap();
                *db = std::mem::take(&mut evm.ctx.journaled_state.database);
                (matches!(res, ExecutionResult::Success { .. }), res.tx_gas_used())
            }
        };
        let tx = run_tx(&mut db, wl, &p, fx, &mut run_evm);
        let dt = t0.elapsed().as_nanos() as u64;
        if i >= warmup {
            samples.push(dt);
        }
        last = collect_outcome(&mut db, p.sender, &tx);
    }
    samples.sort_unstable();
    let n = samples.len();
    last.median_ns = if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 };
    last
}

fn load_bridge() -> (BenchFn, FixtureFn) {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_tempo_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_tempo_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_TEMPO_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Tempo bridge at {lib_path}; run `zig build bench-chain-tempo-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let bench = libc::dlsym(handle, CString::new("gtempo_bench_tx").unwrap().as_ptr());
        assert!(!bench.is_null(), "dlsym gtempo_bench_tx failed");
        let fixture = libc::dlsym(handle, CString::new("gtempo_p256_fixture").unwrap().as_ptr());
        assert!(!fixture.is_null(), "dlsym gtempo_p256_fixture failed");
        (
            std::mem::transmute::<*mut libc::c_void, BenchFn>(bench),
            std::mem::transmute::<*mut libc::c_void, FixtureFn>(fixture),
        )
    }
}

fn parity_view(o: &TempoBenchOutcome) -> TempoBenchOutcome {
    TempoBenchOutcome { median_ns: 0.0, ..*o }
}

const TABLE_HEADER: &str = "| Workload | Gas | Fee (token units) | revm-default (ns) | revm-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |";
const TABLE_ALIGN: &str = "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |";

/// One results row; `g_outs` is indexed by Guillotine profile id.
fn render_row(name: &str, revm_def: &TempoBenchOutcome, revm_opt: &TempoBenchOutcome, g_outs: &[TempoBenchOutcome; 4]) -> String {
    let best_g = g_outs.iter().map(|o| o.median_ns).fold(f64::INFINITY, f64::min);
    format!(
        "| `{}` | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
        name,
        revm_opt.gas_used,
        revm_opt.fee_spent_lo,
        revm_def.median_ns,
        revm_opt.median_ns,
        g_outs[0].median_ns,
        g_outs[1].median_ns,
        g_outs[2].median_ns,
        g_outs[3].median_ns,
        revm_opt.median_ns / best_g,
    )
}

fn main() {
    let (bridge, fixture_fn) = load_bridge();
    let mut fx = TempoP256Fixture { hash: [0; 32], r: [0; 32], s: [0; 32], x: [0; 32], y: [0; 32], signer: [0; 20] };
    assert_eq!(unsafe { fixture_fn(&mut fx) }, 0, "fixture export failed");
    let (warmup, iters) = (24u32, 80u32);

    println!("# Cross-EVM Tempo (`4217`, `t0`) Benchmark: Guillotine vs revm\n");
    println!("{TABLE_HEADER}");
    println!("{TABLE_ALIGN}");

    for wl in Workload::ALL {
        let revm_def = bench_revm_tempo(wl, &fx, false, warmup, iters);
        let revm_opt = bench_revm_tempo(wl, &fx, true, warmup, iters);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name());
        assert_eq!(parity_view(&revm_def), parity_view(&revm_opt), "revm config mismatch on {}", wl.name());

        let mut g_outs = [TempoBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = TempoBenchInput { profile_id: pid as u8, workload_id: wl.id(), warmup, iters };
            let rc = unsafe { bridge(&req, out) };
            assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} pid={pid}", wl.name());
            // 0-tolerance consensus parity gate: Guillotine vs revm on every field.
            assert_eq!(parity_view(out), parity_view(&revm_opt), "parity mismatch on {} pid={pid}", wl.name());
        }

        println!("{}", render_row(wl.name(), &revm_def, &revm_opt, &g_outs));
    }
    println!("\n0-tolerance parity: 6/6 workloads x (2 revm configs + 4 Guillotine profiles) exact match.");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn execute(wl: Workload) -> (CacheDB<EmptyDB>, Plan, TxExecution) {
        let fx = TempoP256Fixture { hash: [0; 32], r: [0; 32], s: [0; 32], x: [0; 32], y: [0; 32], signer: [0x11; 20] };
        let passkey = Address::from(fx.signer);
        let mut db = build_db(wl, passkey, false);
        let p = plan(wl, passkey);
        let mut no_evm = |_: &mut CacheDB<EmptyDB>| -> (bool, u64) { unreachable!("transfer workloads never run the EVM") };
        let tx = run_tx(&mut db, wl, &p, &fx, &mut no_evm);
        (db, p, tx)
    }

    #[test]
    fn validator_credit_is_read_from_storage() {
        for (wl, token) in [(Workload::Tip20Transfer, PATH_USD), (Workload::FeeAmmSettlement, USD_B)] {
            let (mut db, p, tx) = execute(wl);
            let spent = tx.spent.to::<u64>();
            let expected = if token == PATH_USD { spent } else { spent * 9_970 / 10_000 };
            assert_eq!(collect_outcome(&mut db, p.sender, &tx).validator_credit_lo, expected);

            let slot = map_slot(word(token), map_slot(word(VALIDATOR), U256::from(SLOT_COLLECTED_FEES)));
            db.insert_account_storage(FM, slot, U256::from(expected + 1)).unwrap();
            assert_eq!(collect_outcome(&mut db, p.sender, &tx).validator_credit_lo, expected + 1);
        }
    }

    #[test]
    fn batch_credits_both_recipients_and_consumes_nonce() {
        let (mut db, p, tx) = execute(Workload::TempoBatch3);
        assert!(tx.success);
        assert_eq!(db.storage(PATH_USD, balance_slot(RECIPIENT)).unwrap(), U256::from(4_000_000));
        assert_eq!(db.storage(PATH_USD, balance_slot(RECIPIENT_2)).unwrap(), U256::from(2_000_000));
        let nonce_slot = map_slot(U256::from(BATCH_NONCE_KEY), map_slot(word(p.sender), U256::ZERO));
        assert_eq!(db.storage(NONCE_MANAGER, nonce_slot).unwrap(), U256::from(1));
    }

    #[test]
    fn table_reports_every_guillotine_profile() {
        let timed = |median_ns| TempoBenchOutcome { median_ns, ..Default::default() };
        let row = render_row("w", &timed(2_000.0), &timed(1_000.0), &[timed(100.0), timed(200.0), timed(300.0), timed(400.0)]);
        let cells: Vec<&str> = row.split('|').map(str::trim).collect();
        assert_eq!(cells, ["", "`w`", "0", "0", "2000", "1000", "100", "200", "300", "400", "**10.00x**", ""]);
        assert_eq!(TABLE_HEADER.split('|').count(), cells.len());
        assert_eq!(TABLE_ALIGN.split('|').count(), cells.len());
        assert!(TABLE_HEADER.contains("guillotine-portable (ns)"));
    }
}
