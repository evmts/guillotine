//! Inputs. `comparator()` rebuilds the six Base fixtures of
//! `bench/chains/builtins/workloads.zig` without a Zig toolchain; the
//! `comparator_inputs_are_identical` test checks them byte for byte against the bridge.
use crate::reference::{Account, CHAIN_ID, Case, RECIPIENT, SENDER};
use crate::surface::FeeState;
use op_revm::constants::{L1_BLOCK_CONTRACT, L1_FEE_RECIPIENT};
use op_revm::revm::primitives::{Address, Bytes, U256, address, keccak256};
use std::path::{Path, PathBuf};

const CONTRACT: Address = address!("000000000000000000000000000000000000c0de");
const TOKEN0: Address = address!("0000000000000000000000000000000000010001");
const TOKEN1: Address = address!("0000000000000000000000000000000000010002");
const FUNDED: u128 = 1_000_000_000_000_000_000_000;
const ETHER: u128 = 1_000_000_000_000_000_000;

/// The comparator's only fee state (`op_peer.rs`, `opInfo` in `bench_builtins.zig`).
pub const COMPARATOR_STATE: FeeState = FeeState {
    base_fee: 1_000_000,
    l1_base_fee: 1_000_000_000,
    blob_base_fee: 2_000_000_000,
    operator_constant: 10_000,
    l1_base_fee_scalar: 1_368,
    blob_base_fee_scalar: 810_949,
    operator_scalar: 500,
};

fn repo(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(path)
}

fn read(path: &str) -> String {
    let path = repo(path);
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

fn code(text: &str) -> Bytes {
    hex::decode(text).expect("hex literal").into()
}

fn slot_of(owner: Address) -> U256 {
    let key = [owner.into_word().0, U256::from(1).to_be_bytes()].concat();
    U256::from_be_bytes(keccak256(key).0)
}

/// Minimal RLP: strings and one flat list are all EIP-1559 needs here.
fn rlp(out: &mut Vec<u8>, bytes: &[u8]) {
    if let [byte @ 0..=0x7f] = bytes {
        out.push(*byte);
        return;
    }
    header(out, 0x80, bytes.len());
    out.extend_from_slice(bytes);
}

fn header(out: &mut Vec<u8>, base: u8, len: usize) {
    if len < 56 {
        out.push(base + len as u8);
        return;
    }
    let size = len.to_be_bytes();
    let size = &size[size.iter().position(|b| *b != 0).unwrap_or(size.len())..];
    out.push(base + 55 + size.len() as u8);
    out.extend_from_slice(size);
}

/// Typed envelope with the comparator's dummy signature words. Neither side recovers it.
fn envelope(case: &Case) -> Bytes {
    let mut body = Vec::new();
    let int = |out: &mut Vec<u8>, n: U256| rlp(out, &n.to_be_bytes_trimmed_vec());
    int(&mut body, U256::from(CHAIN_ID));
    int(&mut body, U256::ZERO);
    int(&mut body, U256::from(case.tip));
    int(&mut body, U256::from(case.max_fee));
    int(&mut body, U256::from(case.gas_limit));
    rlp(&mut body, case.to.as_slice());
    int(&mut body, U256::from(case.value));
    rlp(&mut body, &case.input);
    header(&mut body, 0xc0, 0);
    int(&mut body, U256::from(1));
    int(
        &mut body,
        U256::from_be_bytes(keccak256("benchmark signature r").0),
    );
    int(
        &mut body,
        U256::from_be_bytes(keccak256("benchmark signature s").0),
    );
    let mut out = vec![2];
    header(&mut out, 0xc0, body.len());
    out.extend_from_slice(&body);
    out.into()
}

impl Case {
    fn base(name: &'static str) -> Self {
        Self {
            name,
            sender: SENDER,
            to: CONTRACT,
            input: Bytes::new(),
            value: 0,
            balance: FUNDED,
            gas_limit: 350_000,
            max_fee: 2_500_000,
            tip: 500_000,
            accounts: Vec::new(),
            slots: Vec::new(),
            envelope: Bytes::new(),
        }
    }

    fn sealed(mut self) -> Self {
        self.envelope = envelope(&self);
        self
    }

    /// Same transaction under another fee cap (the envelope changes with it).
    pub fn with_max_fee(mut self, max_fee: u64) -> Self {
        self.max_fee = max_fee;
        self.sealed()
    }

    pub fn with_balance(mut self, balance: u128) -> Self {
        self.balance = balance;
        self
    }

    fn deploy(mut self, address: Address, code: Bytes) -> Self {
        self.accounts.push(Account {
            address,
            code,
            balance: 0,
        });
        self
    }

    fn slot(mut self, address: Address, key: U256, value: U256) -> Self {
        self.slots.push((address, key, value));
        self
    }

    /// A contract at `CONTRACT` whose slot 0 is part of the compared outcome.
    fn program(name: &'static str, text: &str) -> Self {
        Self::base(name)
            .deploy(CONTRACT, code(text))
            .slot(CONTRACT, U256::ZERO, U256::ZERO)
    }
}

fn call_data(selector: &str, words: &[U256]) -> Bytes {
    let mut out = hex::decode(selector).expect("hex literal");
    for word in words {
        out.extend_from_slice(&word.to_be_bytes::<32>());
    }
    out.into()
}

/// The comparator's six Base workloads.
pub fn comparator() -> Vec<Case> {
    let n = |v: u64| U256::from(v);
    let owner = |a: Address| U256::from_be_bytes(a.into_word().0);
    let pair = code(read("bench/chains/builtins/uniswap_v2_pair.hex").trim());

    let mut transfer = Case::base("eth_transfer");
    (transfer.to, transfer.value, transfer.gas_limit) = (RECIPIENT, 1_000_000_000_000_000, 21_000);

    let mut erc20 = Case::base("erc20_transfer")
        .deploy(CONTRACT, pair.clone())
        .slot(CONTRACT, slot_of(SENDER), n(1_000))
        .slot(CONTRACT, slot_of(RECIPIENT), n(40));
    erc20.input = call_data("a9059cbb", &[owner(RECIPIENT), n(23)]);

    let mut swap = Case::base("uniswap_v2_swap")
        .deploy(CONTRACT, pair.clone())
        .deploy(TOKEN0, pair.clone())
        .deploy(TOKEN1, pair)
        .slot(CONTRACT, n(6), owner(TOKEN0))
        .slot(CONTRACT, n(7), owner(TOKEN1))
        .slot(CONTRACT, n(8), n(1_000) | (n(1_000) << 112))
        .slot(CONTRACT, n(9), n(0))
        .slot(CONTRACT, n(10), n(0))
        .slot(CONTRACT, n(12), n(1))
        .slot(TOKEN0, slot_of(CONTRACT), n(1_100))
        .slot(TOKEN1, slot_of(CONTRACT), n(1_000))
        .slot(TOKEN1, slot_of(RECIPIENT), n(40));
    swap.input = call_data("022c0d9f", &[n(0), n(90), owner(RECIPIENT), n(128), n(0)]);

    let mut p256 = Case::base("p256verify");
    p256.to = address!("0000000000000000000000000000000000000100");
    p256.input = read("src/layer2/optimism/testdata/p256verify_vectors.txt")
        .lines()
        .find(|line| !line.starts_with('#'))
        .and_then(|line| line.split(' ').nth(2))
        .map(code)
        .expect("p256 vector");

    [
        transfer,
        erc20,
        swap,
        Case::program(
            "keccak_mapping",
            "600060405b80600052600260205260406000209091189060019003806004575060005500",
        ),
        Case::program(
            "compute_clz",
            "600060c85b801e81019091019060019003806004575060005500",
        ),
        p256,
    ]
    .map(Case::sealed)
    .into()
}

/// Paths the comparator never prices: the floor gas rule, incompressible and all-zero
/// calldata, failure, refunds, and balance reads that look fee-dependent but are not.
pub fn adverse() -> Vec<Case> {
    let mut rng = Rng(0x5eed);
    let mut noise = Case::base("noise_calldata_60k");
    noise.input = (0..60_000)
        .map(|_| rng.draw() as u8)
        .collect::<Vec<_>>()
        .into();
    (noise.to, noise.gas_limit) = (RECIPIENT, 3_000_000);

    let mut zeros = Case::base("zero_calldata_8k");
    zeros.input = vec![0; 8_192].into();
    zeros.to = RECIPIENT;

    let mut halt = Case::program("out_of_gas", "5b5f56");
    halt.gas_limit = 100_000;

    let mut refund = Case::program("storage_refund", "5f5f5500");
    refund.slots[0].2 = U256::from(1);

    // CALL(gas, RECIPIENT, 1 wei) from a funded contract.
    let mut pay = Case::program(
        "contract_pays_wei",
        &format!("5f5f5f5f600173{}5af15f5500", hex::encode(RECIPIENT)),
    );
    pay.accounts[0].balance = 10;

    // SELFBALANCE plus BALANCE(L1FeeVault): vaults are credited after execution.
    let mut own = Case::program(
        "reads_unrelated_balances",
        &format!("4773{}31015f5500", hex::encode(L1_FEE_RECIPIENT)),
    );
    own.accounts[0].balance = 77;

    [
        noise,
        zeros,
        Case::program("revert", "5f5ffd"),
        halt,
        refund,
        pay,
        own,
    ]
    .map(Case::sealed)
    .into()
}

/// Transactions whose execution observes the fee state. All must be refused.
pub fn fee_dependent() -> Vec<Case> {
    let delegate = |case: Case| {
        // EIP-7702: the sender's account runs CONTRACT's code.
        let designator = format!("ef0100{}", hex::encode(CONTRACT));
        let mut case = case.deploy(SENDER, code(&designator));
        case.to = SENDER;
        case.slots = vec![(SENDER, U256::ZERO, U256::ZERO)];
        case
    };
    // Sends 1 ETH - 2e12 wei out of the sender: succeeds only while fees are low.
    let mut send = delegate(Case::program(
        "sender_7702_sends_value",
        &format!(
            "5f5f5f5f67{:016x}73{}5af15f5500",
            ETHER - 2_000_000_000_000,
            hex::encode(RECIPIENT)
        ),
    ));
    (send.balance, send.gas_limit, send.max_fee) = (ETHER, 100_000, 5_000_000_000);
    [
        Case::program("stores_basefee", "485f5500"),
        Case::program("stores_gasprice", "3a5f5500"),
        // if 2_000_000 < BASEFEE { sstore(0, 1) }: gas itself changes with the state.
        Case::program("branches_on_basefee", "48621e848010600a57005b60015f5500"),
        Case::program("stores_sender_balance", "33315f5500"),
        Case::program(
            "stores_l1_base_fee",
            &format!(
                "60205f5f5f73{}5afa505f515f5500",
                hex::encode(L1_BLOCK_CONTRACT)
            ),
        )
        .deploy(L1_BLOCK_CONTRACT, code("6001545f5260205ff3")),
        delegate(Case::program("sender_7702_selfbalance", "475f5500")),
        send,
    ]
    .map(Case::sealed)
    .into()
}

/// xorshift64*: deterministic and seedable, so any failing state can be replayed.
pub struct Rng(pub u64);

impl Rng {
    pub fn draw(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    /// Log-uniform over 0..2^bits: exercises every magnitude, not just huge numbers.
    fn magnitude(&mut self, bits: u32) -> u64 {
        let width = (self.draw() % u64::from(bits + 1)) as u32;
        if width == 0 {
            0
        } else {
            self.draw() >> (64 - width)
        }
    }
}

/// Uncorrelated states over the full width of every on-chain field, corners included.
pub fn hostile_states(seed: u64, count: usize, max_fee: u64) -> Vec<FeeState> {
    let mut rng = Rng(seed);
    (0..count)
        .map(|_| {
            let mut pick = |bits: u32| match rng.draw() % 8 {
                0 => 0,
                1 => u64::MAX >> (64 - bits),
                2 => 1,
                _ => rng.magnitude(bits),
            };
            let (l1_base_fee, blob_base_fee, operator_constant) = (pick(64), pick(64), pick(64));
            let mut small = || u32::try_from(pick(32)).expect("32 bits");
            let (l1_base_fee_scalar, blob_base_fee_scalar, operator_scalar) =
                (small(), small(), small());
            // Mostly at or below the cap, so that most states execute.
            let base_fee = match pick(64) % 10 {
                0 => max_fee,
                1 => max_fee.saturating_add(1),
                2 => pick(64),
                _ => pick(64) % (max_fee + 1),
            };
            FeeState {
                base_fee,
                l1_base_fee,
                blob_base_fee,
                operator_constant,
                l1_base_fee_scalar,
                blob_base_fee_scalar,
                operator_scalar,
            }
        })
        .collect()
}

/// SYNTHETIC fee history: bounded multiplicative walks with L2 and blob spikes. It has
/// a realistic shape for load testing; it is not Base data. Use a CSV for real history.
pub fn synthetic_history(seed: u64, blocks: usize) -> Vec<FeeState> {
    let mut rng = Rng(seed);
    let mut state = COMPARATOR_STATE;
    (0..blocks)
        .map(|i| {
            let mut walk = |value: u64, parts: u64, low: u64, high: u64| {
                let step = value / parts;
                let next = value - step + rng.draw() % (2 * step + 1);
                next.clamp(low, high)
            };
            state.base_fee = walk(state.base_fee, 50, 500_000, 400_000_000);
            if i % 6 == 0 {
                state.l1_base_fee = walk(state.l1_base_fee, 8, 40_000_000, 300_000_000_000);
                state.blob_base_fee = walk(state.blob_base_fee, 8, 1, 500_000_000_000).max(100);
            }
            if rng.draw().is_multiple_of(200_000) {
                state.base_fee = (state.base_fee * 40).min(400_000_000);
                state.blob_base_fee = (state.blob_base_fee * 100).min(500_000_000_000);
            }
            state
        })
        .collect()
}

/// CSV columns, in order: base_fee, l1_base_fee, l1_base_fee_scalar, blob_base_fee,
/// blob_base_fee_scalar, operator_scalar, operator_constant. A header line is allowed.
pub fn parse_states(text: &str) -> Result<Vec<FeeState>, String> {
    let mut states = Vec::new();
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || (i == 0 && line.starts_with(|c: char| c.is_alphabetic())) {
            continue;
        }
        let fail = |what: &str| format!("line {}: {what}: {line}", i + 1);
        let cells: Vec<u64> = line
            .split(',')
            .map(|cell| {
                cell.trim()
                    .parse()
                    .map_err(|_| fail("not an unsigned integer"))
            })
            .collect::<Result<_, _>>()?;
        let [
            base_fee,
            l1_base_fee,
            l1s,
            blob_base_fee,
            bs,
            os,
            operator_constant,
        ] = cells[..]
        else {
            return Err(fail("expected 7 columns"));
        };
        let small = |n: u64| u32::try_from(n).map_err(|_| fail("scalar exceeds 32 bits"));
        states.push(FeeState {
            base_fee,
            l1_base_fee,
            blob_base_fee,
            operator_constant,
            l1_base_fee_scalar: small(l1s)?,
            blob_base_fee_scalar: small(bs)?,
            operator_scalar: small(os)?,
        });
    }
    Ok(states)
}
