//! Ground truth recorded by real Nitro nodes: the archived Robinhood Chain captures.
//!
//! Nitro adds each transaction's calldata units to `L1PricingState.unitsSinceUpdate`, so the
//! captured state diff says what the node itself measured, whatever price applied.
use serde_json::Value;

const ARBOS: &str = "0xa4b05fffffffffffffffffffffffffffffffffff";
const LEVEL_SLOT: &str = "0x15fed0451499512d95f3ec5a41c878b9de55f21878b5b4e190d4667ec709b407";
const UNITS_SLOT: &str = "0xa9f6f085d78d1d37c5819e5c16c9e03198bd14e08cd1f6f8191bc6207b9e9706";
const PRICE_SLOT: &str = "0xa9f6f085d78d1d37c5819e5c16c9e03198bd14e08cd1f6f8191bc6207b9e9707";

pub const CAPTURES: [&str; 4] = ["native-transfer", "stock-transfer", "arbsys", "amm-swap"];

pub struct Capture {
    pub envelope: Vec<u8>,
    /// Set for `eth_call`-style captures, whose units Nitro pads.
    pub estimate: bool,
    pub level: u32,
    pub per_unit: u128,
    /// Units the node added for this transaction.
    pub units: u64,
    /// `(gasUsedForL1, effectiveGasPrice)` for mined transactions.
    pub receipt: Option<(u64, u128)>,
}

fn int(value: &Value) -> u128 {
    let digits = value.as_str().expect("hex quantity").trim_start_matches("0x");
    u128::from_str_radix(digits, 16).expect("quantity fits 128 bits")
}

pub fn load(name: &str) -> Capture {
    let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../bench/chains/robinhood/fixtures");
    let text = std::fs::read_to_string(format!("{root}/{name}.json"))
        .expect("needs the repository's Robinhood fixtures");
    let doc: Value = serde_json::from_str(&text).unwrap();
    let before = &doc["prestate"][ARBOS]["storage"];
    let after = &doc["diff"]["post"][ARBOS]["storage"];
    let signed = doc.get("envelope");
    let hex = signed.unwrap_or(&doc["estimationEnvelope"]).as_str().unwrap();
    Capture {
        envelope: hex::decode(&hex[2..]).unwrap(),
        estimate: signed.is_none(),
        level: int(&before[LEVEL_SLOT]) as u32,
        per_unit: int(&before[PRICE_SLOT]),
        units: (int(&after[UNITS_SLOT]) - int(&before[UNITS_SLOT])) as u64,
        receipt: doc
            .get("receipt")
            .map(|r| (int(&r["gasUsedForL1"]) as u64, int(&r["effectiveGasPrice"]))),
    }
}

/// Units Nitro bills for `compressed` bytes; estimates get 16 bytes plus 1% of padding.
pub fn units(compressed: usize, estimate: bool) -> u64 {
    let units = 16 * compressed as u64;
    if estimate { (units + 256) * 10_100 / 10_000 } else { units }
}
