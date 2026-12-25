//! The files the measuring harness writes and this crate reads.

use crate::curve::{Curve, Endpoints};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const GUILLOTINE_INTERP: &str = "guillotine-interp";
pub const GUILLOTINE_JIT: &str = "guillotine-jit";
pub const EVM2_INTERP: &str = "evm2-interp";
pub const EVM2_JIT: &str = "evm2-llvm-jit";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Measurement {
    pub host: String,
    pub workloads: Vec<Workload>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Workload {
    pub name: String,
    pub gas: u64,
    pub code_bytes: usize,
    pub arms: Vec<Arm>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Arm {
    pub name: String,
    /// Engine construction, timed apart from the calls: a process pays it once,
    /// not once per contract.
    pub start_ns: Vec<f64>,
    /// `calls_ns[s][i]`: call `i` of session `s`, each session in a fresh engine.
    pub calls_ns: Vec<Vec<f64>>,
    pub compiles: u64,
    pub native_frames: u64,
    pub interpreted_frames: u64,
}

impl Arm {
    pub fn curve(&self) -> Result<Curve, String> {
        Curve::from_sessions(&self.calls_ns).map_err(|e| format!("{}: {e}", self.name))
    }

    /// A JIT arm in which nothing ran natively measures the interpreter under
    /// another name, and must not be presented as a JIT result.
    pub fn vacuous(&self) -> bool {
        self.name.ends_with("jit") && self.native_frames == 0
    }
}

impl Workload {
    pub fn arm(&self, name: &str) -> Option<&Arm> {
        self.arms.iter().find(|a| a.name == name)
    }
}

/// The part of a `suite-core` report (`bench-jit --out`) this crate needs.
#[derive(Debug, Deserialize)]
pub struct SuiteReport {
    pub results: Vec<SuiteRow>,
}

#[derive(Debug, Deserialize)]
pub struct SuiteRow {
    pub engine: String,
    pub workload: String,
    pub median_ns: f64,
}

impl SuiteReport {
    /// Cold/warm pairs per workload and arm. `pairs` maps an arm name to its
    /// cold and warm engine ids. A pair with a missing half is left out.
    pub fn endpoints(&self, pairs: &[(&str, &str, &str)]) -> BTreeMap<String, Vec<(String, Endpoints)>> {
        let mut out: BTreeMap<String, Vec<(String, Endpoints)>> = BTreeMap::new();
        let at = |workload: &str, engine: &str| {
            self.results.iter().find(|r| r.workload == workload && r.engine == engine).map(|r| r.median_ns)
        };
        for row in &self.results {
            if out.contains_key(&row.workload) {
                continue;
            }
            let found = pairs.iter().filter_map(|&(arm, cold, warm)| {
                let pair = Endpoints { cold: at(&row.workload, cold)?, warm: at(&row.workload, warm)? };
                Some((arm.to_string(), pair))
            });
            out.insert(row.workload.clone(), found.collect());
        }
        out
    }
}

/// Which transactions run, and how often.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Trace {
    pub name: String,
    #[serde(default)]
    pub about: String,
    pub seed: u64,
    pub counts: BTreeMap<String, u64>,
}

/// When the Guillotine JIT compiles a contract.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Policy {
    Never,
    /// Compile on the `n`th call of a contract.
    Calls(u32),
    /// The engine's own default `TierPolicy`.
    Default,
    /// Compile on first use for the listed transactions only.
    Only(Vec<String>),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Plan {
    pub trace: Trace,
    pub entries: Vec<PlanEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlanEntry {
    pub label: String,
    pub policy: Policy,
    /// `None` when the curves cannot predict this policy.
    pub predicted_ns: Option<f64>,
}

/// Real runs of a plan: `rounds_ns[label][r]`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Replay {
    pub trace: String,
    pub calls: u64,
    pub rounds_ns: BTreeMap<String, Vec<f64>>,
    pub compiles: BTreeMap<String, u64>,
}
