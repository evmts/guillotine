//! Break-even arithmetic for tiered EVM execution.
//!
//! The input is what a user can observe: how long each of the first calls of a
//! transaction took in a fresh engine. Everything here is pure, so the same
//! recorded timings always give the same decision.

pub mod curve;
pub mod parity;
pub mod plan;
pub mod probe;
pub mod record;
pub mod score;
pub mod stats;

/// Two totals closer than this are a tie. `bench/site/METHODOLOGY.md` section 5
/// uses the same 5% band.
pub const TIE: f64 = 0.05;
