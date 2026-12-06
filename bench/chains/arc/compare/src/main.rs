//! Head-to-head in-process Arc (Circle) (`5042`, Arc hardfork `zero8`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive, through the
//! `garc_bench_tx` C ABI of `libguillotine_arc_bench`) vs `revm` 43 with Arc's consensus
//! rules (2 configs: `revm-default` builds a fresh EVM per iteration from raw bytecode,
//! `revm-tuned` keeps one EVM and resets its pre-analyzed `CacheDB` per iteration).
//!
//! Every workload runs over the Arc Mainnet genesis system contracts (the real
//! `FiatTokenProxy` + `NativeFiatTokenV2_2` and `ProtocolConfig` bytecode) and enforces
//! zero-tolerance parity on `success`, `gas_used`, fee paid, sender/watch/validator balances,
//! a probed storage slot, native total supply, output hash, log count and logs hash.
//!
//! # Ported from `circlefin/arc-node` v0.9.0 (`69280c04`, Apache-2.0)
//!
//! - `crates/evm/src/handler.rs` `ArcEvmHandler` -> [`ArcHandler`]: before the caller is
//!   charged, load `0x1800..01` and `sload` the blocklist slot of the caller and, for a
//!   value-bearing call, of the recipient (no CREATE recipient check before Zero9); the
//!   beneficiary receives `effective_gas_price * gas_used` and nothing is burned; a
//!   self-destructed beneficiary is rejected (Zero8).
//! - `crates/precompiles/src/precompile_provider.rs` -> [`ArcPrecompiles`]: the Osaka
//!   Ethereum set plus NativeCoinAuthority (`0x1800..00`), NativeCoinControl (`0x1800..01`)
//!   and SystemAccounting (`0x1800..02`), dispatched on `bytecode_address`. Upstream reaches
//!   them through a lookup function, so they are not in `warm_addresses()` and start cold.
//! - `crates/precompiles/src/{helpers,native_coin_authority,native_coin_control,
//!   system_accounting}.rs`, `macros.rs` (selector dispatch), `crates/shared/src/precompile.rs`
//!   (strict static ABI decode: short input fails, `address`/`uint64` padding must be zero,
//!   trailing bytes ignored) and `crates/execution-config/src/native_coin_control.rs`
//!   (blocklist slot): same check order, gas charging order, `Error(string)` payloads,
//!   out-of-gas halts and storage layout, with Zero8 rules (the delegatecall rejection pays
//!   the 200 gas early-revert penalty; a debit may drain an account to empty).
//!   `EvmInternals` calls map onto the revm 43 journal one to one.
//! - `assets/mainnet/genesis.json` system accounts, as `src/chains/arc/genesis.zig` extracts them.
//!
//! revm's `EthFrame::make_call_frame` already opens a journal checkpoint around every
//! precompile call and reverts it (state, warm marks and logs) unless the precompile returns
//! success, so a reverting or halting Arc precompile leaves no state behind.
//!
//! # Not modeled (no workload reaches these paths; the Guillotine side models none of them)
//!
//! - `ArcEvm::frame_init` (`crates/evm/src/evm.rs`): zero-address, blocklist and
//!   self-destructed-target checks on every value-moving CALL/CREATE frame, the EIP-7708
//!   `Transfer` log Arc emits from `0xff..fe` for those frames, and the Zero7/Zero8
//!   SELFDESTRUCT restrictions. Upstream runs this hook for the top-level frame too, so on
//!   Arc `native_usdc_transfer_18dec` carries one EIP-7708 log; both engines here report 0.
//! - The CallFrom (`0x1800..03`) and PQ (`0x1800..04`) precompiles: a call to either aborts
//!   the run with an error instead of executing the `0xef` placeholder code.
//! - `validate_env`'s rejection of the Arc system transaction type and block-level checks
//!   (blocklisted beneficiary, base fee bounds): every workload sends a plain EIP-1559 call.

use revm::{
    Context, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, ContextSetters, Evm, FrameStack, Journal, TxEnv},
    context_interface::{
        Block, Cfg, ContextTr, JournalTr, Transaction,
        journaled_state::{TransferError, account::JournaledAccountTr},
        result::{EVMError, ExecutionResult, HaltReason, InvalidTransaction},
    },
    database::CacheDB,
    database_interface::{DatabaseCommit, DatabaseRef, EmptyDB},
    handler::{
        EthFrame, EthPrecompiles, FrameResult, Handler, MainnetContext, PrecompileProvider, SYSTEM_ADDRESS,
        instructions::EthInstructions, pre_execution, precompile_output_to_interpreter_result,
    },
    interpreter::{CallInputs, InitialAndFloorGas, InterpreterResult, interpreter::EthInterpreter},
    precompile::{PrecompileHalt, PrecompileOutput},
    primitives::{Address, AddressSet, B256, Bytes, Log, TxKind, U256, address, b256, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{convert::Infallible, env, ffi::CString, fmt::Debug, path::Path, time::Instant};

// ---------------------------------------------------------------------------------------
// Guillotine bridge C ABI (`bench/chains/arc/guillotine_arc_bridge.zig`).
// ---------------------------------------------------------------------------------------

#[repr(C)]
struct ArcTxInput {
    profile_id: u8,
    tx_type: u8,
    has_setup: u8,
    reserved: u8,
    warmup: u32,
    iters: u32,
    gas_limit: u64,
    value: [u8; 32],
    sender: [u8; 20],
    to: [u8; 20],
    input_ptr: *const u8,
    input_len: usize,
    code_ptr: *const u8,
    code_len: usize,
    setup_sender: [u8; 20],
    setup_to: [u8; 20],
    setup_input_ptr: *const u8,
    setup_input_len: usize,
    watch: [u8; 20],
    watch_prefund: [u8; 32],
    probe_address: [u8; 20],
    probe_slot: [u8; 32],
}

#[repr(C)]
#[derive(Default)]
struct ArcBenchOutcome {
    success: u8,
    log_count: u32,
    gas_used: u64,
    median_ns: f64,
    fee_paid: [u8; 32],
    sender_balance: [u8; 32],
    watch_balance: [u8; 32],
    validator_balance: [u8; 32],
    probe_value: [u8; 32],
    total_supply: [u8; 32],
    output_hash: [u8; 32],
    logs_hash: [u8; 32],
}

type BenchFn = unsafe extern "C" fn(*const ArcTxInput, *mut ArcBenchOutcome) -> i32;

const PROFILES: [&str; 4] = ["guillotine-portable", "guillotine-opt", "guillotine-keccak", "guillotine-jit"];

// ---------------------------------------------------------------------------------------
// Benchmark environment (`bench/chains/arc/workloads.zig`).
// ---------------------------------------------------------------------------------------

const CHAIN_ID: u64 = 5_042;
const BLOCK_NUMBER: u64 = 34_927_732;
const BLOCK_TIMESTAMP: u64 = 1_796_550_599;
const BLOCK_GAS_LIMIT: u64 = 30_000_000;
const BASE_FEE: u64 = 20_000_000_000;
const MAX_FEE: u64 = 40_000_000_000;
const PRIORITY_FEE: u64 = 5_000_000_000;
const EIP1559_TX_TYPE: u8 = 2;
const WARMUP: u32 = 24;
const ITERS: u32 = 80;
const DEFAULT_GAS_LIMIT: u64 = 200_000;
const ONE_USDC_NATIVE: u128 = 1_000_000_000_000_000_000;
const FUNDED_BALANCE: u128 = 1_000 * ONE_USDC_NATIVE;
/// `FiatTokenV1.allowed` mapping base slot.
const ALLOWED_MAPPING_SLOT: u64 = 10;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const FRESH: Address = address!("0x000000000000000000000000000000000000f4e5");
const SPENDER: Address = address!("0x0000000000000000000000000000000005be4de5");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const VALIDATOR: Address = address!("0x0000000000000000000000000000000000000fee");
const P256_VERIFY: Address = address!("0x0000000000000000000000000000000000000100");

// ---------------------------------------------------------------------------------------
// Arc system addresses, genesis and precompile constants.
// ---------------------------------------------------------------------------------------

/// USDC `FiatTokenProxy`; the only caller NativeCoinAuthority and NativeCoinControl accept.
const NATIVE_FIAT_TOKEN: Address = address!("0x3600000000000000000000000000000000000000");
const PROTOCOL_CONFIG: Address = address!("0x3600000000000000000000000000000000000001");
const FIAT_TOKEN_IMPL: Address = address!("0xC6AD664ac6679F4Ce74e10E91449C93Ec1ae3cA6");
const PROTOCOL_CONFIG_IMPL: Address = address!("0x695d85e3437daa1f8f6de97c5aedf75b82dea80a");
const NATIVE_COIN_AUTHORITY: Address = address!("0x1800000000000000000000000000000000000000");
const NATIVE_COIN_CONTROL: Address = address!("0x1800000000000000000000000000000000000001");
const SYSTEM_ACCOUNTING: Address = address!("0x1800000000000000000000000000000000000002");
const CALL_FROM: Address = address!("0x1800000000000000000000000000000000000003");
const PQ_VERIFY: Address = address!("0x1800000000000000000000000000000000000004");

const USDC_PROXY_CODE: &[u8] = include_bytes!("../../../../../src/chains/arc/genesis/usdc_proxy.bin");
const USDC_IMPL_CODE: &[u8] = include_bytes!("../../../../../src/chains/arc/genesis/usdc_impl.bin");
const PROTOCOL_CONFIG_PROXY_CODE: &[u8] =
    include_bytes!("../../../../../src/chains/arc/genesis/protocol_config_proxy.bin");
const PROTOCOL_CONFIG_IMPL_CODE: &[u8] = include_bytes!("../../../../../src/chains/arc/genesis/protocol_config_impl.bin");
/// One-byte code at `0x1800..00`..`0x1800..ff`, so Solidity `extcodesize` checks pass.
const PRECOMPILE_PLACEHOLDER_CODE: &[u8] = &[0xef];
const GENESIS_NONCE: u64 = 1;
/// Native total supply at genesis: 10,000 USDC in 18 decimals.
const GENESIS_TOTAL_SUPPLY: u128 = 10_000 * ONE_USDC_NATIVE;
/// The one NativeCoinControl blocklist slot set at genesis.
const GENESIS_BLOCKLIST_SLOT: &str = "c141df5e4f31a4ad000065d1c11b38075b88c74e6e761baa68cd227ec7b803c6";
/// `TOTAL_SUPPLY_STORAGE_KEY` of NativeCoinAuthority.
const TOTAL_SUPPLY_SLOT: U256 = U256::from_limbs([2, 0, 0, 0]);
/// NativeCoinControl `isBlocklisted` mapping base slot.
const BLOCKLIST_MAPPING_SLOT: u64 = 2;
/// SystemAccounting `GAS_VALUES_STORAGE_KEY` mapping base slot and ring buffer size.
const GAS_VALUES_MAPPING_SLOT: u64 = 1;
const GAS_VALUES_RING_BUFFER_SIZE: u64 = 64;

/// `(slot, value)` hex pairs of the `FiatTokenProxy` genesis storage.
const USDC_PROXY_STORAGE: &[(&str, &str)] = &[
    ("10d6a54a4754c8869d6886b5f5d7fbfa5b4522237ea5c60d11bc4e7a1ff9390b", "9005e53e3ee2f27999f15e7a52c58f804fc716e0"),
    ("7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3", "c6ad664ac6679f4ce74e10e91449c93ec1ae3ca6"),
    ("0", "f5a5658b55983e2aa037cac7a8431b510e8a97f4"),
    ("4", "5553444300000000000000000000000000000000000000000000000000000008"),
    ("5", "5553444300000000000000000000000000000000000000000000000000000008"),
    ("6", "6"),
    ("7", "5553440000000000000000000000000000000000000000000000000000000006"),
    ("8", "10000000000000000000000000000000000000000"),
    ("12", "3"),
];

/// `(slot, value)` hex pairs of the `ProtocolConfig` proxy genesis storage.
const PROTOCOL_CONFIG_STORAGE: &[(&str, &str)] = &[
    ("b53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103", "bd3738ab866eff9b0908ef8985d00eeca22da4ef"),
    ("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc", "695d85e3437daa1f8f6de97c5aedf75b82dea80a"),
    ("9016d09d72d40fdae2fd8ceac6b6234c7706214fd39c1cd1e609a0528c199300", "a5fed552f38e11291dd2fc9cb91e2a5f6ae86ed4"),
    ("f0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00", "1"),
    ("958f8fec699b51a1249f513eceda5429078000657f74abd1721bba363087af00", "41fe044f1f71ff69f46f35f41ec93369a0e94733"),
    ("0642d7922329a434cf4fd17a3c95eb692c24fd95f9f94d0b55420a5d895f4a00", "85c8825829fc649694d569bccc374e8382df2d12"),
    ("668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385200", "138800000000000000c80000000000000014"),
    ("668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385201", "4a817c800"),
    ("668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385202", "12309ce54000"),
    ("668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385203", "1c9c380"),
    ("668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385205", "1f4138801f403e801f403e801f40bb8"),
];

// Precompile selectors (checked against `keccak256(signature)` in `check_abi_constants`).
const SEL_MINT: [u8; 4] = [0x40, 0xc1, 0x0f, 0x19];
const SEL_BURN: [u8; 4] = [0x9d, 0xc2, 0x9f, 0xac];
const SEL_NATIVE_TRANSFER: [u8; 4] = [0xbe, 0xab, 0xac, 0xc8];
const SEL_TOTAL_SUPPLY: [u8; 4] = [0x18, 0x16, 0x0d, 0xdd];
const SEL_BLOCKLIST: [u8; 4] = [0xe5, 0xc7, 0x16, 0x0b];
const SEL_IS_BLOCKLISTED: [u8; 4] = [0x8e, 0x20, 0x4c, 0x43];
const SEL_UNBLOCKLIST: [u8; 4] = [0x31, 0xb2, 0x30, 0x20];
const SEL_STORE_GAS_VALUES: [u8; 4] = [0x93, 0x50, 0xff, 0x5c];
const SEL_GET_GAS_VALUES: [u8; 4] = [0x80, 0x51, 0x08, 0x15];
// USDC ERC-20 selectors used to build workload calldata.
const SEL_ERC20_TRANSFER: [u8; 4] = [0xa9, 0x05, 0x9c, 0xbb];
const SEL_ERC20_TRANSFER_FROM: [u8; 4] = [0x23, 0xb8, 0x72, 0xdd];
const SEL_ERC20_APPROVE: [u8; 4] = [0x09, 0x5e, 0xa7, 0xb3];
const SEL_ERC20_BALANCE_OF: [u8; 4] = [0x70, 0xa0, 0x82, 0x31];

const TRANSFER_TOPIC: B256 = b256!("ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef");
const BLOCKLISTED_TOPIC: B256 = b256!("917c251bb231c4b997a420bebe47edad5c20e70715da16c38e9b2e172e44ab92");
const UNBLOCKLISTED_TOPIC: B256 = b256!("bc3fe0fc667d12a7a22748747f024a7d971127ffc48f6622675d3e97a2591a51");

// `helpers.rs` gas constants (revm `gas::*` values where upstream names them).
const PRECOMPILE_SSTORE_GAS_COST: u64 = 2_900;
const PRECOMPILE_SLOAD_GAS_COST: u64 = 2_100;
const PRECOMPILE_EMPTY_ACCOUNT_GAS_COST: u64 = 25_000;
const PRECOMPILE_EARLY_REVERT_GAS_PENALTY: u64 = 200;
const COLD_ACCOUNT_ACCESS_COST: u64 = 2_600;
const WARM_STORAGE_READ_COST: u64 = 100;
const COLD_SLOAD_COST: u64 = 2_100;
const SSTORE_SET: u64 = 20_000;
const WARM_SSTORE_RESET: u64 = 2_900;
const CALL_STIPEND: u64 = 2_300;
const LOG_BASE_COST: u64 = 375;
const LOG_TOPIC_COST: u64 = 375;
const LOG_DATA_COST: u64 = 8;
/// NativeCoinControl (un)blocklist success-path floor minus the SLOAD it no longer does.
const BLOCKLIST_GAS_FLOOR: u64 = PRECOMPILE_SSTORE_GAS_COST + LOG_BASE_COST + 2 * LOG_TOPIC_COST;

const ERR_EXECUTION_REVERTED: &str = "Execution reverted";
const ERR_INSUFFICIENT_FUNDS: &str = "Insufficient funds";
const ERR_OVERFLOW: &str = "Arithmetic overflow";
const ERR_INVALID_CALLER: &str = "Invalid caller";
const ERR_DELEGATE_CALL_NOT_ALLOWED: &str = "Delegate call not allowed";
const ERR_STATE_CHANGE_DURING_STATIC_CALL: &str = "State change during static call";
const ERR_BLOCKED_ADDRESS: &str = "Blocked address";
const ERR_ZERO_ADDRESS: &str = "Zero address not allowed";
const ERR_SELFDESTRUCTED_BALANCE_INCREASED: &str = "Cannot increase the balance of selfdestructed account";
const ERR_CANNOT_MINT: &str = "Not enabled native coin minter";
const ERR_CANNOT_BURN: &str = "Not enabled native coin burner";
const ERR_CANNOT_TRANSFER: &str = "Not enabled for native coin transfers";
const ERR_ZERO_AMOUNT: &str = "Zero amount invalid";
const ERR_CANNOT_BLOCKLIST: &str = "Not enabled for blocklisting";
const ERR_CANNOT_UNBLOCKLIST: &str = "Not enabled for unblocklisting";

// ---------------------------------------------------------------------------------------
// revm types.
// ---------------------------------------------------------------------------------------

type ArcDb = CacheDB<EmptyDB>;
type ArcContext = MainnetContext<ArcDb>;
type ArcJournal = Journal<ArcDb>;
type ArcEvm = Evm<ArcContext, (), EthInstructions<EthInterpreter, ArcContext>, ArcPrecompiles, EthFrame<EthInterpreter>>;
type ArcError = EVMError<Infallible, InvalidTransaction>;

fn hex_word(hex: &str) -> U256 {
    U256::from_str_radix(hex, 16).expect("genesis table holds valid hex words")
}

fn mapping_slot(key: B256, base: u64) -> U256 {
    let mut preimage = [0u8; 64];
    preimage[..32].copy_from_slice(key.as_slice());
    preimage[32..].copy_from_slice(&U256::from(base).to_be_bytes::<32>());
    U256::from_be_bytes(keccak256(preimage).0)
}

/// `compute_is_blocklisted_storage_slot`: `keccak256(pad32(account) ++ pad32(2))`.
fn blocklist_slot(account: Address) -> U256 {
    mapping_slot(account.into_word(), BLOCKLIST_MAPPING_SLOT)
}

/// `compute_gas_values_storage_slot`: `keccak256(pad32(block_number % 64) ++ pad32(1))`.
fn gas_values_slot(block_number: u64) -> U256 {
    mapping_slot(B256::from(U256::from(block_number % GAS_VALUES_RING_BUFFER_SIZE).to_be_bytes::<32>()), GAS_VALUES_MAPPING_SLOT)
}

/// `revert_message_to_bytes`: `Error(string)` selector ++ `abi.encode(msg)`.
fn revert_message(msg: &str) -> Bytes {
    let mut out = Vec::with_capacity(4 + 64 + msg.len().div_ceil(32) * 32);
    out.extend_from_slice(&[0x08, 0xc3, 0x79, 0xa0]);
    out.extend_from_slice(&U256::from(32).to_be_bytes::<32>());
    out.extend_from_slice(&U256::from(msg.len()).to_be_bytes::<32>());
    out.extend_from_slice(msg.as_bytes());
    out.resize(4 + 64 + msg.len().div_ceil(32) * 32, 0);
    Bytes::from(out)
}

fn word_bytes(words: &[U256]) -> Bytes {
    words.iter().flat_map(|w| w.to_be_bytes::<32>()).collect()
}

fn bool_word(value: bool) -> Bytes {
    word_bytes(&[U256::from(u8::from(value))])
}

// ---------------------------------------------------------------------------------------
// Strict static ABI decoding (`abi_decode_raw_borrowed`).
// ---------------------------------------------------------------------------------------

/// 32-byte argument word `index`, or `None` when `args` is too short.
fn arg_word(args: &[u8], index: usize) -> Option<U256> {
    let start = index.checked_mul(32)?;
    args.get(start..start.checked_add(32)?).map(U256::from_be_slice)
}

/// `address` argument: the upper 12 bytes must be zero.
fn arg_address(args: &[u8], index: usize) -> Option<Address> {
    let value = arg_word(args, index)?;
    (value >> 160usize).is_zero().then(|| Address::from_word(B256::from(value.to_be_bytes::<32>())))
}

/// `uint64` argument: the upper 24 bytes must be zero.
fn arg_u64(args: &[u8], index: usize) -> Option<u64> {
    u64::try_from(arg_word(args, index)?).ok()
}

// ---------------------------------------------------------------------------------------
// Arc stateful precompiles (`crates/precompiles/src`).
// ---------------------------------------------------------------------------------------

/// Non-success precompile result (`PrecompileErrorOrRevert`).
enum Stop {
    /// Revert or out-of-gas halt, returned to the caller frame.
    Output(PrecompileOutput),
    /// Journal I/O failure: aborts the transaction (`PrecompileError::Fatal`).
    Fatal(String),
}

type Step<T> = Result<T, Stop>;

fn storage_io_error(op: &str, e: impl Debug) -> Stop {
    Stop::Fatal(format!("Storage {op} failed: {e:?}"))
}

/// Account as `helpers.rs` reads it after `internals.load_account`.
struct Loaded {
    balance: U256,
    empty: bool,
    selfdestructed: bool,
}

/// One precompile invocation: the `PrecompileInput` fields Arc reads plus a gas counter with
/// `revm_interpreter::Gas::record_regular_cost` semantics.
struct Call {
    caller: Address,
    target: Address,
    bytecode: Address,
    is_static: bool,
    reservoir: u64,
    limit: u64,
    used: u64,
}

impl Call {
    fn remaining(&self) -> u64 {
        self.limit - self.used
    }

    /// `halt_oog`: the frame consumes all of its gas.
    fn halt_oog(&self) -> Stop {
        Stop::Output(PrecompileOutput::halt(PrecompileHalt::OutOfGas, self.reservoir))
    }

    /// `record_cost_or_out_of_gas`.
    fn charge(&mut self, cost: u64) -> Step<()> {
        if cost > self.remaining() {
            return Err(self.halt_oog());
        }
        self.used += cost;
        Ok(())
    }

    /// `check_gas_remaining`: halt unless `cost` is available; charges nothing.
    fn require(&self, cost: u64) -> Step<()> {
        if self.remaining() < cost {
            return Err(self.halt_oog());
        }
        Ok(())
    }

    /// `new_reverted`: keep the gas used so far.
    fn revert(&self, msg: &str) -> Stop {
        Stop::Output(PrecompileOutput::revert(self.used, revert_message(msg), self.reservoir))
    }

    /// `new_reverted_with_early_penalty`: 200 gas more, or an out-of-gas halt.
    fn early_revert(&self, msg: &str) -> Stop {
        if PRECOMPILE_EARLY_REVERT_GAS_PENALTY > self.remaining() {
            return self.halt_oog();
        }
        Stop::Output(PrecompileOutput::revert(
            self.used + PRECOMPILE_EARLY_REVERT_GAS_PENALTY,
            revert_message(msg),
            self.reservoir,
        ))
    }

    fn success(&self, bytes: Bytes) -> PrecompileOutput {
        PrecompileOutput::new(self.used, bytes, self.reservoir)
    }

    /// The `precompile!` macro prologue: split off the 4-byte selector.
    fn selector<'a>(&self, input: &'a [u8]) -> Step<([u8; 4], &'a [u8])> {
        match input.split_first_chunk::<4>() {
            Some((selector, args)) => Ok((*selector, args)),
            None => Err(self.early_revert("Input too short")),
        }
    }

    /// `check_staticcall`: a state change in a static context spends all gas and reverts.
    fn check_staticcall(&mut self) -> Step<()> {
        if self.is_static {
            self.used = self.limit;
            return Err(self.revert(ERR_STATE_CHANGE_DURING_STATIC_CALL));
        }
        Ok(())
    }

    /// `check_delegatecall` at Zero8: reject with the early-revert penalty.
    fn check_delegatecall(&self, precompile: Address) -> Step<()> {
        if self.target != precompile || self.bytecode != precompile {
            return Err(self.early_revert(ERR_DELEGATE_CALL_NOT_ALLOWED));
        }
        Ok(())
    }

    /// `read`: probe warmth without I/O, charge 100 warm or 2100 cold, then load.
    fn read(&mut self, journal: &mut ArcJournal, address: Address, key: U256) -> Step<U256> {
        let mut account = journal.load_account_mut(address).map_err(|e| storage_io_error("read", e))?.data;
        match account.sload(key, true) {
            Ok(slot) => {
                let value = slot.data.present_value();
                self.charge(WARM_STORAGE_READ_COST)?;
                Ok(value)
            }
            Err(e) if e.is_cold_load_skipped() => {
                self.charge(COLD_SLOAD_COST)?;
                let slot = account.sload(key, false).map_err(|e| storage_io_error("read", e))?;
                Ok(slot.data.present_value())
            }
            Err(e) => Err(storage_io_error("read", e)),
        }
    }

    /// `write`: EIP-2200 sentry, cold surcharge, Istanbul base cost, then the store.
    fn write(&mut self, journal: &mut ArcJournal, address: Address, key: U256, value: U256) -> Step<()> {
        if self.remaining() <= CALL_STIPEND {
            return Err(self.halt_oog());
        }
        let mut account = journal.load_account_mut(address).map_err(|e| storage_io_error("write", e))?.data;
        let (original, present) = match account.sload(key, true) {
            Ok(slot) => (slot.data.original_value(), slot.data.present_value()),
            Err(e) if e.is_cold_load_skipped() => {
                self.charge(COLD_SLOAD_COST)?;
                let slot = account.sload(key, false).map_err(|e| storage_io_error("write", e))?;
                (slot.data.original_value(), slot.data.present_value())
            }
            Err(e) => return Err(storage_io_error("write", e)),
        };
        self.charge(sstore_base_cost(original, present, value))?;
        account.sstore(key, value, false).map_err(|e| storage_io_error("write", e))?;
        Ok(())
    }

    /// `internals.load_account` followed by the EIP-2929 account load charge.
    fn load(&mut self, journal: &mut ArcJournal, address: Address) -> Step<Loaded> {
        let load = journal.load_account(address).map_err(|e| storage_io_error("load", e))?;
        let cost = if load.is_cold { COLD_ACCOUNT_ACCESS_COST } else { WARM_STORAGE_READ_COST };
        let loaded = Loaded {
            balance: load.data.info.balance,
            empty: load.data.info.is_empty(),
            selfdestructed: load.data.is_selfdestructed(),
        };
        self.charge(cost)?;
        Ok(loaded)
    }

    /// `check_can_decr_account` at Zero8: insufficient funds revert; draining to empty is allowed.
    fn check_can_decr(&self, account: &Loaded, amount: U256) -> Step<()> {
        if account.balance < amount {
            return Err(self.revert(ERR_INSUFFICIENT_FUNDS));
        }
        Ok(())
    }

    /// `record_empty_account_creation_cost`.
    fn charge_empty_account(&mut self, account: &Loaded, amount: U256) -> Step<()> {
        if !amount.is_zero() && account.empty {
            self.charge(PRECOMPILE_EMPTY_ACCOUNT_GAS_COST)?;
        }
        Ok(())
    }

    /// `helpers::transfer`.
    fn transfer(&mut self, journal: &mut ArcJournal, from: Address, to: Address, amount: U256) -> Step<()> {
        let source = self.load(journal, from)?;
        self.check_can_decr(&source, amount)?;
        self.charge(PRECOMPILE_SSTORE_GAS_COST)?;
        let target = self.load(journal, to)?;
        self.charge(PRECOMPILE_SSTORE_GAS_COST)?;
        if target.selfdestructed {
            return Err(self.revert(ERR_SELFDESTRUCTED_BALANCE_INCREASED));
        }
        self.charge_empty_account(&target, amount)?;
        match journal.transfer(from, to, amount).map_err(|e| storage_io_error("transfer", e))? {
            None => Ok(()),
            Some(TransferError::OutOfFunds) => Err(self.revert(ERR_INSUFFICIENT_FUNDS)),
            Some(TransferError::OverflowPayment) => Err(self.revert(ERR_OVERFLOW)),
            Some(TransferError::CreateCollision) => Err(self.revert(ERR_EXECUTION_REVERTED)),
        }
    }

    /// `helpers::balance_incr`.
    fn balance_incr(&mut self, journal: &mut ArcJournal, to: Address, amount: U256) -> Step<()> {
        let account = self.load(journal, to)?;
        if account.selfdestructed {
            return Err(self.revert(ERR_SELFDESTRUCTED_BALANCE_INCREASED));
        }
        if account.balance.checked_add(amount).is_none() {
            return Err(self.revert(ERR_OVERFLOW));
        }
        self.charge(PRECOMPILE_SSTORE_GAS_COST)?;
        self.charge_empty_account(&account, amount)?;
        journal.balance_incr(to, amount).map_err(|e| storage_io_error("write", e))
    }

    /// `helpers::balance_decr`.
    fn balance_decr(&mut self, journal: &mut ArcJournal, from: Address, amount: U256) -> Step<()> {
        let account = self.load(journal, from)?;
        self.check_can_decr(&account, amount)?;
        self.charge(PRECOMPILE_SSTORE_GAS_COST)?;
        let mut account = journal.load_account_mut(from).map_err(|e| storage_io_error("load", e))?.data;
        if !account.decr_balance(amount) {
            return Err(self.revert(ERR_INSUFFICIENT_FUNDS));
        }
        Ok(())
    }

    /// `emit_event`: `375 + 375 * topics + 8 * data bytes`, then the journal log.
    fn emit(&mut self, journal: &mut ArcJournal, address: Address, topics: Vec<B256>, data: Bytes) -> Step<()> {
        let topic_gas = LOG_TOPIC_COST.saturating_mul(topics.len() as u64);
        let data_gas = LOG_DATA_COST.saturating_mul(data.len() as u64);
        self.charge(LOG_BASE_COST.saturating_add(topic_gas).saturating_add(data_gas))?;
        journal.log(Log::new_unchecked(address, topics, data));
        Ok(())
    }

    /// Native `Transfer(from, to, value)` in 18 decimals from `SYSTEM_ADDRESS`.
    fn emit_native_transfer(&mut self, journal: &mut ArcJournal, from: Address, to: Address, value: U256) -> Step<()> {
        let topics = vec![TRANSFER_TOPIC, from.into_word(), to.into_word()];
        self.emit(journal, SYSTEM_ADDRESS, topics, word_bytes(&[value]))
    }

    /// `native_coin_authority::is_blocklisted`: a metered `read` of the blocklist slot.
    fn is_blocklisted(&mut self, journal: &mut ArcJournal, account: Address) -> Step<bool> {
        Ok(!self.read(journal, NATIVE_COIN_CONTROL, blocklist_slot(account))?.is_zero())
    }
}

/// `sstore_base_cost`: Istanbul SSTORE cost without the cold surcharge or refunds.
fn sstore_base_cost(original: U256, present: U256, new: U256) -> u64 {
    if new == present {
        WARM_STORAGE_READ_COST
    } else if original == present {
        if original.is_zero() { SSTORE_SET } else { WARM_SSTORE_RESET }
    } else {
        WARM_STORAGE_READ_COST
    }
}

type PrecompileFn = fn(&mut ArcJournal, &mut Call, &[u8]) -> Step<PrecompileOutput>;

/// `run_native_coin_authority`.
fn native_coin_authority(journal: &mut ArcJournal, call: &mut Call, input: &[u8]) -> Step<PrecompileOutput> {
    let (selector, args) = call.selector(input)?;
    match selector {
        SEL_MINT => nca_mint(journal, call, args),
        SEL_BURN => nca_burn(journal, call, args),
        SEL_NATIVE_TRANSFER => nca_transfer(journal, call, args),
        SEL_TOTAL_SUPPLY => {
            // `totalSupply()` takes no arguments, so decoding cannot fail.
            call.require(PRECOMPILE_SLOAD_GAS_COST)?;
            let supply = call.read(journal, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT)?;
            Ok(call.success(word_bytes(&[supply])))
        }
        _ => Err(call.early_revert("Invalid selector")),
    }
}

fn nca_mint(journal: &mut ArcJournal, call: &mut Call, args: &[u8]) -> Step<PrecompileOutput> {
    call.check_staticcall()?;
    let decoded = arg_address(args, 0).zip(arg_word(args, 1));
    let (to, amount) = decoded.ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
    if call.caller != NATIVE_FIAT_TOKEN {
        return Err(call.early_revert(ERR_CANNOT_MINT));
    }
    call.check_delegatecall(NATIVE_COIN_AUTHORITY)?;
    if to.is_zero() {
        return Err(call.early_revert(ERR_ZERO_ADDRESS));
    }
    if call.is_blocklisted(journal, to)? {
        return Err(call.early_revert(ERR_BLOCKED_ADDRESS));
    }
    if amount.is_zero() {
        return Err(call.early_revert(ERR_ZERO_AMOUNT));
    }
    let supply = call.read(journal, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT)?;
    let Some(new_supply) = supply.checked_add(amount) else {
        return Err(call.early_revert(ERR_OVERFLOW));
    };
    call.write(journal, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT, new_supply)?;
    call.balance_incr(journal, to, amount)?;
    call.emit_native_transfer(journal, Address::ZERO, to, amount)?;
    Ok(call.success(bool_word(true)))
}

fn nca_burn(journal: &mut ArcJournal, call: &mut Call, args: &[u8]) -> Step<PrecompileOutput> {
    call.check_staticcall()?;
    let decoded = arg_address(args, 0).zip(arg_word(args, 1));
    let (from, amount) = decoded.ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
    if call.caller != NATIVE_FIAT_TOKEN {
        return Err(call.early_revert(ERR_CANNOT_BURN));
    }
    call.check_delegatecall(NATIVE_COIN_AUTHORITY)?;
    if from.is_zero() {
        return Err(call.early_revert(ERR_ZERO_ADDRESS));
    }
    if call.is_blocklisted(journal, from)? {
        return Err(call.early_revert(ERR_BLOCKED_ADDRESS));
    }
    if amount.is_zero() {
        return Err(call.early_revert(ERR_ZERO_AMOUNT));
    }
    call.balance_decr(journal, from, amount)?;
    let supply = call.read(journal, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT)?;
    call.write(journal, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT, supply.saturating_sub(amount))?;
    call.emit_native_transfer(journal, from, Address::ZERO, amount)?;
    Ok(call.success(bool_word(true)))
}

fn nca_transfer(journal: &mut ArcJournal, call: &mut Call, args: &[u8]) -> Step<PrecompileOutput> {
    call.check_staticcall()?;
    let decoded = arg_address(args, 0).zip(arg_address(args, 1)).zip(arg_word(args, 2));
    let ((from, to), amount) = decoded.ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
    if call.caller != NATIVE_FIAT_TOKEN {
        return Err(call.early_revert(ERR_CANNOT_TRANSFER));
    }
    call.check_delegatecall(NATIVE_COIN_AUTHORITY)?;
    if from.is_zero() || to.is_zero() {
        return Err(call.early_revert(ERR_ZERO_ADDRESS));
    }
    if call.is_blocklisted(journal, from)? || call.is_blocklisted(journal, to)? {
        return Err(call.early_revert(ERR_BLOCKED_ADDRESS));
    }
    // Zero-amount transfers succeed without moving funds or logging.
    if !amount.is_zero() {
        call.transfer(journal, from, to, amount)?;
        // EIP-7708: self-transfers do not log.
        if from != to {
            call.emit_native_transfer(journal, from, to, amount)?;
        }
    }
    Ok(call.success(bool_word(true)))
}

/// `run_native_coin_control`.
fn native_coin_control(journal: &mut ArcJournal, call: &mut Call, input: &[u8]) -> Step<PrecompileOutput> {
    let (selector, args) = call.selector(input)?;
    match selector {
        SEL_BLOCKLIST => ncc_set(journal, call, args, U256::ONE, BLOCKLISTED_TOPIC, ERR_CANNOT_BLOCKLIST),
        SEL_UNBLOCKLIST => ncc_set(journal, call, args, U256::ZERO, UNBLOCKLISTED_TOPIC, ERR_CANNOT_UNBLOCKLIST),
        SEL_IS_BLOCKLISTED => {
            let account = arg_address(args, 0).ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
            call.require(PRECOMPILE_SLOAD_GAS_COST)?;
            let status = call.read(journal, NATIVE_COIN_CONTROL, blocklist_slot(account))?;
            // Anything but the exact unblocklisted status (0) counts as blocklisted.
            Ok(call.success(bool_word(!status.is_zero())))
        }
        _ => Err(call.early_revert("Invalid selector")),
    }
}

/// `blocklist` / `unBlocklist` with the Zero8 check order (delegatecall before the gas floor).
fn ncc_set(
    journal: &mut ArcJournal,
    call: &mut Call,
    args: &[u8],
    status: U256,
    topic: B256,
    unauthorized: &str,
) -> Step<PrecompileOutput> {
    call.check_staticcall()?;
    let account = arg_address(args, 0).ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
    if call.caller != NATIVE_FIAT_TOKEN {
        return Err(call.early_revert(unauthorized));
    }
    call.check_delegatecall(NATIVE_COIN_CONTROL)?;
    call.require(BLOCKLIST_GAS_FLOOR)?;
    call.write(journal, NATIVE_COIN_CONTROL, blocklist_slot(account), status)?;
    call.emit(journal, NATIVE_COIN_CONTROL, vec![topic, account.into_word()], Bytes::new())?;
    Ok(call.success(bool_word(true)))
}

/// `run_system_accounting`.
fn system_accounting(journal: &mut ArcJournal, call: &mut Call, input: &[u8]) -> Step<PrecompileOutput> {
    let (selector, args) = call.selector(input)?;
    match selector {
        SEL_STORE_GAS_VALUES => {
            call.check_staticcall()?;
            // `storeGasValues(uint64 blockNumber, (uint64 gasUsed, uint64 gasUsedSmoothed, uint64 nextBaseFee))`.
            let decoded = (|| Some((arg_u64(args, 0)?, arg_u64(args, 1)?, arg_u64(args, 2)?, arg_u64(args, 3)?)))();
            let (block, gas_used, smoothed, next_base_fee) =
                decoded.ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
            if call.caller != SYSTEM_ADDRESS {
                return Err(call.early_revert(ERR_INVALID_CALLER));
            }
            call.check_delegatecall(SYSTEM_ACCOUNTING)?;
            // `pack_gas_values_for_storage`: bytes [24..32] gasUsed, [16..24] smoothed, [8..16] nextBaseFee.
            let packed = U256::from(gas_used) | (U256::from(smoothed) << 64) | (U256::from(next_base_fee) << 128);
            call.write(journal, SYSTEM_ACCOUNTING, gas_values_slot(block), packed)?;
            Ok(call.success(bool_word(true)))
        }
        SEL_GET_GAS_VALUES => {
            let block = arg_u64(args, 0).ok_or_else(|| call.early_revert(ERR_EXECUTION_REVERTED))?;
            let packed = call.read(journal, SYSTEM_ACCOUNTING, gas_values_slot(block))?;
            let field = |shift: usize| (packed >> shift) & U256::from(u64::MAX);
            Ok(call.success(word_bytes(&[field(0), field(64), field(128)])))
        }
        _ => Err(call.early_revert("Invalid selector")),
    }
}

/// `ArcPrecompileProvider`: Osaka Ethereum precompiles plus the Arc stateful set. The Arc
/// addresses are deliberately absent from `warm_addresses()`.
struct ArcPrecompiles {
    eth: EthPrecompiles,
}

impl PrecompileProvider<ArcContext> for ArcPrecompiles {
    type Output = InterpreterResult;

    fn set_spec(&mut self, spec: SpecId) -> bool {
        <EthPrecompiles as PrecompileProvider<ArcContext>>::set_spec(&mut self.eth, spec)
    }

    fn run(&mut self, context: &mut ArcContext, inputs: &CallInputs) -> Result<Option<InterpreterResult>, String> {
        let run: PrecompileFn = match inputs.bytecode_address {
            NATIVE_COIN_AUTHORITY => native_coin_authority,
            NATIVE_COIN_CONTROL => native_coin_control,
            SYSTEM_ACCOUNTING => system_accounting,
            CALL_FROM | PQ_VERIFY => {
                return Err(format!("Arc precompile {} is not modeled by this comparator", inputs.bytecode_address));
            }
            _ => return <EthPrecompiles as PrecompileProvider<ArcContext>>::run(&mut self.eth, context, inputs),
        };
        let input = inputs.input.bytes(context);
        let mut call = Call {
            caller: inputs.caller,
            target: inputs.target_address,
            bytecode: inputs.bytecode_address,
            is_static: inputs.is_static,
            reservoir: inputs.reservoir,
            limit: inputs.gas_limit,
            used: 0,
        };
        let output = match run(context.journal_mut(), &mut call, &input) {
            Ok(output) | Err(Stop::Output(output)) => output,
            Err(Stop::Fatal(message)) => return Err(message),
        };
        Ok(Some(precompile_output_to_interpreter_result(output, inputs.gas_limit)))
    }

    fn warm_addresses(&self) -> &AddressSet {
        self.eth.warm_addresses()
    }

    fn contains(&self, address: &Address) -> bool {
        self.eth.contains(address)
    }
}

// ---------------------------------------------------------------------------------------
// Arc handler (`crates/evm/src/handler.rs`).
// ---------------------------------------------------------------------------------------

/// `ArcEvmHandler` at Zero8.
struct ArcHandler;

/// `is_address_blocklisted`: unmetered journal `sload`; any nonzero word blocks.
fn handler_is_blocklisted(journal: &mut ArcJournal, address: Address) -> Result<bool, ArcError> {
    let status = journal.sload(NATIVE_COIN_CONTROL, blocklist_slot(address)).map_err(EVMError::Database)?;
    Ok(!status.data.is_zero())
}

impl Handler for ArcHandler {
    type Evm = ArcEvm;
    type Error = ArcError;
    type HaltReason = HaltReason;

    fn validate_against_state_and_deduct_caller(
        &self,
        evm: &mut ArcEvm,
        _init_and_floor_gas: &mut InitialAndFloorGas,
    ) -> Result<(), ArcError> {
        let tx = evm.ctx.tx();
        let (caller, kind, value) = (tx.caller(), tx.kind(), tx.value());
        let journal = evm.ctx.journal_mut();
        journal.load_account(NATIVE_COIN_CONTROL).map_err(EVMError::Database)?;
        if handler_is_blocklisted(journal, caller)? {
            return Err(InvalidTransaction::Str(ERR_BLOCKED_ADDRESS.into()).into());
        }
        // Before Zero9 a CREATE's recipient is not checked here.
        if let TxKind::Call(to) = kind
            && !value.is_zero()
            && handler_is_blocklisted(journal, to)?
        {
            return Err(InvalidTransaction::Str(ERR_BLOCKED_ADDRESS.into()).into());
        }
        pre_execution::validate_against_state_and_deduct_caller(&mut evm.ctx)
    }

    fn reward_beneficiary(&self, evm: &mut ArcEvm, exec_result: &mut FrameResult) -> Result<(), ArcError> {
        let beneficiary = evm.ctx.block().beneficiary();
        let basefee = evm.ctx.block().basefee() as u128;
        let effective_gas_price = evm.ctx.tx().effective_gas_price(basefee);
        let total_fee = U256::from(effective_gas_price) * U256::from(exec_result.gas().used());
        let account = evm.ctx.journal_mut().load_account(beneficiary).map_err(EVMError::Database)?;
        if account.data.is_selfdestructed() {
            return Err(InvalidTransaction::Str(ERR_SELFDESTRUCTED_BALANCE_INCREASED.into()).into());
        }
        if evm.ctx.cfg().is_fee_charge_disabled() {
            return Ok(());
        }
        evm.ctx.journal_mut().balance_incr(beneficiary, total_fee).map_err(EVMError::Database)
    }
}

// ---------------------------------------------------------------------------------------
// Workloads (`workloads.zig` `specFor`).
// ---------------------------------------------------------------------------------------

struct Setup {
    sender: Address,
    to: Address,
    input: Vec<u8>,
}

struct Workload {
    name: &'static str,
    /// `false` only for the workload whose transaction must revert.
    expect_success: bool,
    sender: Address,
    to: Address,
    value: U256,
    gas_limit: u64,
    input: Vec<u8>,
    code: &'static [u8],
    setup: Option<Setup>,
    watch: Address,
    watch_prefund: U256,
    probe_address: Address,
    probe_slot: U256,
}

impl Workload {
    fn new(name: &'static str, to: Address) -> Self {
        Self {
            name,
            expect_success: true,
            sender: SENDER,
            to,
            value: U256::ZERO,
            gas_limit: DEFAULT_GAS_LIMIT,
            input: Vec::new(),
            code: &[],
            setup: None,
            watch: RECIPIENT,
            watch_prefund: U256::ZERO,
            probe_address: CONTRACT,
            probe_slot: U256::ZERO,
        }
    }
}

const COMPUTE_CLZ_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60,
    0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00,
    0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61, 0x03, 0xe8, 0x61,
    0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01, 0x90, 0x04, 0x91, 0x50, 0x50, 0x90,
    0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const P256_VECTOR_HEX: &str = concat!(
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d",
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac",
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60",
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3",
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e",
);

fn calldata(selector: [u8; 4], words: &[U256]) -> Vec<u8> {
    let mut out = selector.to_vec();
    out.extend_from_slice(&word_bytes(words));
    out
}

fn address_word(address: Address) -> U256 {
    U256::from_be_bytes(address.into_word().0)
}

/// Storage slot of `allowed[owner][spender]` in the USDC proxy.
fn allowance_slot(owner: Address, spender: Address) -> U256 {
    let inner = mapping_slot(owner.into_word(), ALLOWED_MAPPING_SLOT);
    let mut preimage = [0u8; 64];
    preimage[..32].copy_from_slice(spender.into_word().as_slice());
    preimage[32..].copy_from_slice(&inner.to_be_bytes::<32>());
    U256::from_be_bytes(keccak256(preimage).0)
}

fn workloads() -> Vec<Workload> {
    let one_usdc = U256::from(ONE_USDC_NATIVE);
    let allowance = allowance_slot(SENDER, SPENDER);
    let approve = calldata(SEL_ERC20_APPROVE, &[address_word(SPENDER), U256::from(5_000_000u64)]);
    vec![
        Workload {
            value: one_usdc,
            gas_limit: 100_000,
            watch_prefund: one_usdc,
            ..Workload::new("native_usdc_transfer_18dec", RECIPIENT)
        },
        Workload {
            input: calldata(SEL_ERC20_TRANSFER, &[address_word(RECIPIENT), U256::from(2_288_228u64)]),
            watch_prefund: one_usdc,
            ..Workload::new("usdc_erc20_transfer_6dec", NATIVE_FIAT_TOKEN)
        },
        Workload {
            input: calldata(SEL_ERC20_TRANSFER, &[address_word(FRESH), U256::from(1_000_000u64)]),
            watch: FRESH,
            ..Workload::new("usdc_erc20_transfer_new_account", NATIVE_FIAT_TOKEN)
        },
        Workload {
            input: approve.clone(),
            probe_address: NATIVE_FIAT_TOKEN,
            probe_slot: allowance,
            ..Workload::new("usdc_erc20_approve", NATIVE_FIAT_TOKEN)
        },
        Workload {
            sender: SPENDER,
            input: calldata(
                SEL_ERC20_TRANSFER_FROM,
                &[address_word(SENDER), address_word(RECIPIENT), U256::from(2_500_000u64)],
            ),
            setup: Some(Setup { sender: SENDER, to: NATIVE_FIAT_TOKEN, input: approve }),
            watch_prefund: one_usdc,
            probe_address: NATIVE_FIAT_TOKEN,
            probe_slot: allowance,
            ..Workload::new("usdc_erc20_transfer_from", NATIVE_FIAT_TOKEN)
        },
        Workload {
            input: calldata(SEL_ERC20_BALANCE_OF, &[address_word(RECIPIENT)]),
            watch_prefund: U256::from(5 * ONE_USDC_NATIVE + 1_999_999_999_999),
            ..Workload::new("usdc_erc20_balance_of_6dec", NATIVE_FIAT_TOKEN)
        },
        Workload {
            expect_success: false,
            input: calldata(SEL_ERC20_TRANSFER, &[address_word(RECIPIENT), U256::from(1_000_000_000_000u64)]),
            ..Workload::new("usdc_erc20_transfer_reverts", NATIVE_FIAT_TOKEN)
        },
        Workload { gas_limit: 1_000_000, code: COMPUTE_CLZ_CODE, ..Workload::new("compute_clz_loop_200", CONTRACT) },
        Workload { gas_limit: 1_000_000, code: KECCAK_MAPPING_CODE, ..Workload::new("keccak_mapping_slot_64", CONTRACT) },
        Workload { gas_limit: 1_000_000, code: AMM_QUOTE_CODE, ..Workload::new("amm_constant_product_64", CONTRACT) },
        Workload {
            input: hex::decode(P256_VECTOR_HEX).expect("P256 vector is valid hex"),
            ..Workload::new("p256_verify_eip7951", P256_VERIFY)
        },
    ]
}

/// Fail fast if a hand-written selector, topic or genesis blob is wrong.
fn check_abi_constants() {
    let selectors: [(&str, [u8; 4]); 13] = [
        ("mint(address,uint256)", SEL_MINT),
        ("burn(address,uint256)", SEL_BURN),
        ("transfer(address,address,uint256)", SEL_NATIVE_TRANSFER),
        ("totalSupply()", SEL_TOTAL_SUPPLY),
        ("blocklist(address)", SEL_BLOCKLIST),
        ("isBlocklisted(address)", SEL_IS_BLOCKLISTED),
        ("unBlocklist(address)", SEL_UNBLOCKLIST),
        ("storeGasValues(uint64,(uint64,uint64,uint64))", SEL_STORE_GAS_VALUES),
        ("getGasValues(uint64)", SEL_GET_GAS_VALUES),
        ("transfer(address,uint256)", SEL_ERC20_TRANSFER),
        ("transferFrom(address,address,uint256)", SEL_ERC20_TRANSFER_FROM),
        ("approve(address,uint256)", SEL_ERC20_APPROVE),
        ("balanceOf(address)", SEL_ERC20_BALANCE_OF),
    ];
    for (signature, selector) in selectors {
        assert_eq!(keccak256(signature)[..4], selector, "selector of {signature}");
    }
    assert_eq!(keccak256("Transfer(address,address,uint256)"), TRANSFER_TOPIC);
    assert_eq!(keccak256("Blocklisted(address)"), BLOCKLISTED_TOPIC);
    assert_eq!(keccak256("UnBlocklisted(address)"), UNBLOCKLISTED_TOPIC);
    // Sizes pinned by `genesis.zig`'s arc-node v0.9.0 genesis test.
    assert_eq!(
        [USDC_PROXY_CODE.len(), USDC_IMPL_CODE.len(), PROTOCOL_CONFIG_PROXY_CODE.len(), PROTOCOL_CONFIG_IMPL_CODE.len()],
        [1_798, 23_659, 1_494, 5_030],
        "Arc genesis bytecode sizes"
    );
}

// ---------------------------------------------------------------------------------------
// revm execution.
// ---------------------------------------------------------------------------------------

fn bytecode(code: &[u8], preanalyze: bool) -> Bytecode {
    let bytes = Bytes::copy_from_slice(code);
    if preanalyze { Bytecode::new_legacy(bytes) } else { Bytecode::new_raw(bytes) }
}

fn install(db: &mut ArcDb, address: Address, info: AccountInfo, storage: &[(U256, U256)]) {
    db.insert_account_info(address, info);
    for &(slot, value) in storage {
        db.insert_account_storage(address, slot, value).unwrap_or_else(|e| match e {});
    }
}

fn contract_info(code: &[u8], nonce: u64, preanalyze: bool) -> AccountInfo {
    let code = bytecode(code, preanalyze);
    AccountInfo { balance: U256::ZERO, nonce, code_hash: code.hash_slow(), code: Some(code), ..Default::default() }
}

fn eoa_info(balance: U256) -> AccountInfo {
    AccountInfo { balance, ..Default::default() }
}

fn parse_table(table: &[(&str, &str)]) -> Vec<(U256, U256)> {
    table.iter().map(|&(slot, value)| (hex_word(slot), hex_word(value))).collect()
}

/// Arc Mainnet genesis (`installMainnetGenesis`) plus the workload's funded accounts and code.
fn workload_db(wl: &Workload, preanalyze: bool) -> ArcDb {
    let mut db = CacheDB::new(EmptyDB::default());
    let genesis: [(Address, &[u8], Vec<(U256, U256)>); 4] = [
        (NATIVE_FIAT_TOKEN, USDC_PROXY_CODE, parse_table(USDC_PROXY_STORAGE)),
        (FIAT_TOKEN_IMPL, USDC_IMPL_CODE, Vec::new()),
        (PROTOCOL_CONFIG, PROTOCOL_CONFIG_PROXY_CODE, parse_table(PROTOCOL_CONFIG_STORAGE)),
        (PROTOCOL_CONFIG_IMPL, PROTOCOL_CONFIG_IMPL_CODE, Vec::new()),
    ];
    for (address, code, storage) in &genesis {
        install(&mut db, *address, contract_info(code, GENESIS_NONCE, preanalyze), storage);
    }
    for index in 0..=u8::MAX {
        let mut bytes = NATIVE_COIN_AUTHORITY.0.0;
        bytes[19] = index;
        let storage = match Address::from(bytes) {
            NATIVE_COIN_AUTHORITY => vec![(TOTAL_SUPPLY_SLOT, U256::from(GENESIS_TOTAL_SUPPLY))],
            NATIVE_COIN_CONTROL => vec![(hex_word(GENESIS_BLOCKLIST_SLOT), U256::ONE)],
            _ => Vec::new(),
        };
        let info = contract_info(PRECOMPILE_PLACEHOLDER_CODE, GENESIS_NONCE, preanalyze);
        install(&mut db, Address::from(bytes), info, &storage);
    }
    install(&mut db, SENDER, eoa_info(U256::from(FUNDED_BALANCE)), &[]);
    install(&mut db, SPENDER, eoa_info(U256::from(FUNDED_BALANCE)), &[]);
    if !wl.watch_prefund.is_zero() {
        install(&mut db, wl.watch, eoa_info(wl.watch_prefund), &[]);
    }
    if !wl.code.is_empty() {
        install(&mut db, wl.to, contract_info(wl.code, 1, preanalyze), &[]);
    }
    db
}

fn build_evm(db: ArcDb) -> ArcEvm {
    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(BLOCK_NUMBER),
        beneficiary: VALIDATOR,
        timestamp: U256::from(BLOCK_TIMESTAMP),
        gas_limit: BLOCK_GAS_LIMIT,
        basefee: BASE_FEE,
        prevrandao: Some(B256::ZERO),
        ..Default::default()
    };
    Evm {
        ctx: Context::mainnet().with_db(db).with_cfg(cfg).with_block(block),
        inspector: (),
        instruction: EthInstructions::new_mainnet_with_spec(SpecId::OSAKA),
        precompiles: ArcPrecompiles { eth: EthPrecompiles::new(SpecId::OSAKA) },
        frame_stack: FrameStack::new_prealloc(8),
    }
}

fn eip1559_tx(sender: Address, to: Address, value: U256, input: &[u8], nonce: u64, gas_limit: u64) -> TxEnv {
    TxEnv::builder()
        .tx_type(Some(EIP1559_TX_TYPE))
        .caller(sender)
        .kind(TxKind::Call(to))
        .nonce(nonce)
        .gas_limit(gas_limit)
        .gas_price(u128::from(MAX_FEE))
        .gas_priority_fee(Some(u128::from(PRIORITY_FEE)))
        .value(value)
        .data(Bytes::copy_from_slice(input))
        .chain_id(Some(CHAIN_ID))
        .build()
        .expect("well-formed EIP-1559 TxEnv")
}

/// `transact_commit` through [`ArcHandler`].
fn execute(evm: &mut ArcEvm, tx: TxEnv, what: &str) -> ExecutionResult {
    evm.ctx.set_tx(tx);
    let result = ArcHandler.run(evm);
    let state = evm.ctx.journal_mut().finalize();
    let result = result.unwrap_or_else(|e| panic!("revm rejected the {what} transaction: {e:?}"));
    evm.ctx.db_mut().commit(state);
    result
}

fn nonce_of(db: &ArcDb, address: Address) -> u64 {
    let info = db.basic_ref(address).unwrap_or_else(|e| match e {});
    info.expect("transaction sender exists").nonce
}

fn balance_of(db: &ArcDb, address: Address) -> U256 {
    db.basic_ref(address).unwrap_or_else(|e| match e {}).map_or(U256::ZERO, |info| info.balance)
}

fn storage_of(db: &ArcDb, address: Address, slot: U256) -> U256 {
    db.storage_ref(address, slot).unwrap_or_else(|e| match e {})
}

/// Arc genesis for `wl` with its setup transaction committed: the state every measured
/// iteration starts from.
fn start_state(wl: &Workload, preanalyze: bool) -> ArcDb {
    let db = workload_db(wl, preanalyze);
    let Some(setup) = &wl.setup else {
        return db;
    };
    let nonce = nonce_of(&db, setup.sender);
    let tx = eip1559_tx(setup.sender, setup.to, U256::ZERO, &setup.input, nonce, wl.gas_limit);
    let mut evm = build_evm(db);
    let result = execute(&mut evm, tx, "setup");
    assert!(result.is_success(), "{}: setup transaction failed on revm: {result:?}", wl.name);
    evm.ctx.journaled_state.database
}

/// `keccak256` over every log as `address ++ topic count ++ topics ++ u32 data length ++ data`.
fn hash_logs(logs: &[Log]) -> B256 {
    let mut buf = Vec::new();
    for log in logs {
        buf.extend_from_slice(log.address.as_slice());
        buf.push(u8::try_from(log.data.topics().len()).expect("at most 4 topics"));
        for topic in log.data.topics() {
            buf.extend_from_slice(topic.as_slice());
        }
        let len = u32::try_from(log.data.data.len()).expect("log data under 4 GiB");
        buf.extend_from_slice(&len.to_be_bytes());
        buf.extend_from_slice(&log.data.data);
    }
    keccak256(buf)
}

/// Everything consensus-relevant a run produces (`workloads.zig` `Digest`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Digest {
    success: bool,
    gas_used: u64,
    fee_paid: U256,
    sender_balance: U256,
    watch_balance: U256,
    validator_balance: U256,
    probe_value: U256,
    total_supply: U256,
    output_hash: B256,
    log_count: u32,
    logs_hash: B256,
}

fn revm_digest(wl: &Workload, db: &ArcDb, result: &ExecutionResult, gas_price: u128) -> Digest {
    let gas_used = result.tx_gas_used();
    let output = result.output().map_or(&[][..], |bytes| bytes.as_ref());
    Digest {
        success: result.is_success(),
        gas_used,
        fee_paid: U256::from(gas_price) * U256::from(gas_used),
        sender_balance: balance_of(db, wl.sender),
        watch_balance: balance_of(db, wl.watch),
        validator_balance: balance_of(db, VALIDATOR),
        probe_value: storage_of(db, wl.probe_address, wl.probe_slot),
        total_supply: storage_of(db, NATIVE_COIN_AUTHORITY, TOTAL_SUPPLY_SLOT),
        output_hash: keccak256(output),
        log_count: u32::try_from(result.logs().len()).expect("log count fits u32"),
        logs_hash: hash_logs(result.logs()),
    }
}

fn median(mut samples: Vec<u128>) -> f64 {
    samples.sort_unstable();
    let n = samples.len();
    if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 }
}

/// Run `wl` `WARMUP + ITERS` times from the same start state. `tuned` keeps one EVM and
/// pre-analyzed bytecode; otherwise every iteration builds a fresh EVM (timed) over raw
/// bytecode. Timing covers EVM construction (default only), execution and commit.
fn bench_revm(wl: &Workload, tuned: bool) -> (Digest, f64) {
    let start = start_state(wl, tuned);
    let nonce = nonce_of(&start, wl.sender);
    let tx = eip1559_tx(wl.sender, wl.to, wl.value, &wl.input, nonce, wl.gas_limit);
    let gas_price = tx.effective_gas_price(u128::from(BASE_FEE));
    let validator_before = balance_of(&start, VALIDATOR);
    let mut persistent = build_evm(start.clone());
    let mut samples = Vec::with_capacity(ITERS as usize);
    let mut last = None;
    for i in 0..WARMUP + ITERS {
        let (db, tx) = (start.clone(), tx.clone());
        let mut fresh;
        let (evm, result, dt) = if tuned {
            persistent.ctx.journaled_state.database = db;
            let t0 = Instant::now();
            let result = execute(&mut persistent, tx, "measured");
            (&persistent, result, t0.elapsed().as_nanos())
        } else {
            let t0 = Instant::now();
            fresh = build_evm(db);
            let result = execute(&mut fresh, tx, "measured");
            (&fresh, result, t0.elapsed().as_nanos())
        };
        let digest = revm_digest(wl, &evm.ctx.journaled_state.database, &result, gas_price);
        // Arc credits the whole fee to the beneficiary: nothing is burned.
        assert_eq!(
            digest.validator_balance,
            validator_before + digest.fee_paid,
            "{}: revm validator credit differs from the fee paid",
            wl.name
        );
        if let Some(previous) = last {
            assert_eq!(previous, digest, "{}: revm digest changed between iterations", wl.name);
        }
        last = Some(digest);
        if i >= WARMUP {
            samples.push(dt);
        }
    }
    (last.expect("at least one iteration"), median(samples))
}

// ---------------------------------------------------------------------------------------
// Guillotine bridge.
// ---------------------------------------------------------------------------------------

fn load_bridge() -> BenchFn {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_arc_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_arc_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_ARC_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Arc bridge at {lib_path}; build it with `zig build bench-chain-arc-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path.as_str()).expect("library path has no NUL byte");
    let symbol = CString::new("garc_bench_tx").expect("symbol name has no NUL byte");
    // SAFETY: `dlopen`/`dlsym` receive valid NUL-terminated strings; the symbol is the
    // `garc_bench_tx` export whose C signature `BenchFn` mirrors.
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen {lib_path} failed");
        let ptr = libc::dlsym(handle, symbol.as_ptr());
        assert!(!ptr.is_null(), "dlsym garc_bench_tx failed in {lib_path}");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

fn slice_ptr(bytes: &[u8]) -> *const u8 {
    if bytes.is_empty() { std::ptr::null() } else { bytes.as_ptr() }
}

fn bench_guillotine(bridge: BenchFn, wl: &Workload, profile_id: u8) -> (Digest, f64) {
    let (setup_sender, setup_to, setup_input) = match &wl.setup {
        Some(setup) => (setup.sender, setup.to, setup.input.as_slice()),
        None => (Address::ZERO, Address::ZERO, &[][..]),
    };
    let req = ArcTxInput {
        profile_id,
        tx_type: EIP1559_TX_TYPE,
        has_setup: u8::from(wl.setup.is_some()),
        reserved: 0,
        warmup: WARMUP,
        iters: ITERS,
        gas_limit: wl.gas_limit,
        value: wl.value.to_be_bytes(),
        sender: wl.sender.0.0,
        to: wl.to.0.0,
        input_ptr: slice_ptr(&wl.input),
        input_len: wl.input.len(),
        code_ptr: slice_ptr(wl.code),
        code_len: wl.code.len(),
        setup_sender: setup_sender.0.0,
        setup_to: setup_to.0.0,
        setup_input_ptr: slice_ptr(setup_input),
        setup_input_len: setup_input.len(),
        watch: wl.watch.0.0,
        watch_prefund: wl.watch_prefund.to_be_bytes(),
        probe_address: wl.probe_address.0.0,
        probe_slot: wl.probe_slot.to_be_bytes(),
    };
    let mut out = ArcBenchOutcome::default();
    // SAFETY: `req` and every buffer it points to outlive the call; `out` is a valid,
    // writable `ArcBenchOutcome` with the bridge's `extern struct` layout.
    let rc = unsafe { bridge(&req, &mut out) };
    assert_eq!(rc, 0, "{}: garc_bench_tx returned {rc} for {}", wl.name, PROFILES[usize::from(profile_id)]);
    let digest = Digest {
        success: out.success != 0,
        gas_used: out.gas_used,
        fee_paid: U256::from_be_bytes(out.fee_paid),
        sender_balance: U256::from_be_bytes(out.sender_balance),
        watch_balance: U256::from_be_bytes(out.watch_balance),
        validator_balance: U256::from_be_bytes(out.validator_balance),
        probe_value: U256::from_be_bytes(out.probe_value),
        total_supply: U256::from_be_bytes(out.total_supply),
        output_hash: B256::from(out.output_hash),
        log_count: out.log_count,
        logs_hash: B256::from(out.logs_hash),
    };
    (digest, out.median_ns)
}

/// Zero-tolerance gate: every digest field of `actual` must equal `reference`.
fn assert_parity(workload: &str, engine: &str, reference: &Digest, actual: &Digest) {
    let fields: [(&str, String, String); 11] = [
        ("success", reference.success.to_string(), actual.success.to_string()),
        ("gas_used", reference.gas_used.to_string(), actual.gas_used.to_string()),
        ("fee_paid", reference.fee_paid.to_string(), actual.fee_paid.to_string()),
        ("sender_balance", reference.sender_balance.to_string(), actual.sender_balance.to_string()),
        ("watch_balance", reference.watch_balance.to_string(), actual.watch_balance.to_string()),
        ("validator_balance", reference.validator_balance.to_string(), actual.validator_balance.to_string()),
        ("probe_value", reference.probe_value.to_string(), actual.probe_value.to_string()),
        ("total_supply", reference.total_supply.to_string(), actual.total_supply.to_string()),
        ("output_hash", reference.output_hash.to_string(), actual.output_hash.to_string()),
        ("log_count", reference.log_count.to_string(), actual.log_count.to_string()),
        ("logs_hash", reference.logs_hash.to_string(), actual.logs_hash.to_string()),
    ];
    for (field, want, got) in fields {
        assert_eq!(got, want, "{workload}: {field} mismatch: {engine} = {got}, revm-tuned = {want}");
    }
}

fn main() {
    check_abi_constants();
    let bridge = load_bridge();
    let workloads = workloads();
    let mut rows = Vec::with_capacity(workloads.len());
    for wl in &workloads {
        let (default_digest, default_ns) = bench_revm(wl, false);
        let (tuned, tuned_ns) = bench_revm(wl, true);
        assert_parity(wl.name, "revm-default", &tuned, &default_digest);
        assert_eq!(tuned.success, wl.expect_success, "{}: unexpected revm outcome {tuned:?}", wl.name);
        let mut guillotine_ns = [0.0f64; 4];
        for (profile_id, ns) in (0u8..).zip(guillotine_ns.iter_mut()) {
            let (digest, median_ns) = bench_guillotine(bridge, wl, profile_id);
            assert_parity(wl.name, PROFILES[usize::from(profile_id)], &tuned, &digest);
            *ns = median_ns;
        }
        let best = guillotine_ns.iter().copied().fold(f64::INFINITY, f64::min);
        rows.push(format!(
            "| `{}` | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            tuned.gas_used,
            default_ns,
            tuned_ns,
            guillotine_ns[0],
            guillotine_ns[1],
            guillotine_ns[2],
            guillotine_ns[3],
            tuned_ns / best,
        ));
    }

    println!("# Cross-EVM Arc (Circle) (`5042`, `zero8`) Benchmark: Guillotine vs Arc-tuned revm\n");
    println!(
        "Parity: all 11 digest fields (success, gas, fee, sender/watch/validator balances, probe slot, total \
         supply, output hash, log count, logs hash) match with zero tolerance across revm-default, revm-tuned and \
         4 Guillotine profiles on all {} workloads.\n",
        rows.len()
    );
    println!(
        "| Workload | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | \
         guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |"
    );
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");
    for row in rows {
        println!("{row}");
    }
}
