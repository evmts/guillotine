//! Turns one real `op-revm` execution into a `Surface`, or refuses.
//!
//! A surface is only valid if execution cannot observe the fee state. In the pinned
//! block, that state can reach a contract through exactly these channels:
//!   * BASEFEE and GASPRICE;
//!   * storage of the L1Block predeploy (GasPriceOracle reads it by calling L1Block);
//!   * the sender's own balance, which was debited for fees before the first opcode:
//!     BALANCE(sender), or SELFBALANCE / value transfer / SELFDESTRUCT run by the sender.
//!
//! Fee vaults are credited after execution, so reading them is safe. The tracer watches
//! every executed instruction for these channels; one hit means `Refused`.
use crate::reference::{Case, Outcome, Vm, execute};
use crate::surface::{FeeState, Surface};
use op_revm::constants::L1_BLOCK_CONTRACT;
use op_revm::estimate_tx_compressed_size;
use op_revm::revm::{
    bytecode::opcode,
    inspector::Inspector,
    interpreter::{
        CallInputs, CallOutcome, CreateInputs, CreateOutcome, Interpreter,
        interpreter::EthInterpreter,
        interpreter_types::{InputsTr, Jumps},
    },
    primitives::{Address, U256},
};
use std::collections::BTreeSet;

#[derive(Default)]
pub struct Taint {
    sender: Address,
    depth: usize,
    pub channels: BTreeSet<&'static str>,
}

impl Taint {
    pub fn new(sender: Address) -> Self {
        Self {
            sender,
            ..Default::default()
        }
    }

    fn enter(&mut self, caller: Address, value: U256) {
        // Depth 0 is the transaction's own transfer; validation already guarantees it.
        if self.depth > 0 && caller == self.sender && !value.is_zero() {
            self.channels.insert("value sent from sender account");
        }
        self.depth += 1;
    }
}

impl<CTX> Inspector<CTX, EthInterpreter> for Taint {
    fn step(&mut self, interp: &mut Interpreter<EthInterpreter>, _: &mut CTX) {
        let this = interp.input.target_address();
        let hit = match interp.bytecode.opcode() {
            opcode::BASEFEE => Some("BASEFEE"),
            opcode::GASPRICE => Some("GASPRICE"),
            opcode::SLOAD if this == L1_BLOCK_CONTRACT => Some("L1Block storage"),
            opcode::SELFBALANCE if this == self.sender => Some("SELFBALANCE of sender"),
            opcode::SELFDESTRUCT if this == self.sender => Some("SELFDESTRUCT of sender"),
            opcode::BALANCE => interp
                .stack
                .data()
                .last()
                .is_some_and(|top| Address::from_word((*top).into()) == self.sender)
                .then_some("BALANCE of sender"),
            _ => None,
        };
        self.channels.extend(hit);
    }

    fn call(&mut self, _: &mut CTX, inputs: &mut CallInputs) -> Option<CallOutcome> {
        self.enter(inputs.caller, inputs.value.transfer().unwrap_or_default());
        None
    }

    fn call_end(&mut self, _: &mut CTX, _: &CallInputs, _: &mut CallOutcome) {
        self.depth -= 1;
    }

    fn create(&mut self, _: &mut CTX, inputs: &mut CreateInputs) -> Option<CreateOutcome> {
        self.enter(inputs.caller(), inputs.value());
        None
    }

    fn create_end(&mut self, _: &mut CTX, _: &CreateInputs, _: &mut CreateOutcome) {
        self.depth -= 1;
    }
}

#[derive(Debug)]
pub enum LiftError {
    /// Execution observed the fee state. Fall back to per-state execution.
    Refused(BTreeSet<&'static str>),
    /// The probe transaction itself was rejected.
    Probe(String),
    /// The probe's settlement disagrees with the formulas. Never ignored.
    Mismatch(String),
}

/// Surface plus the fee-independent part of the outcome.
#[derive(Debug, Clone)]
pub struct Lifted {
    pub surface: Surface,
    probe: Outcome,
    probe_cost: crate::surface::Split,
}

impl Lifted {
    /// The complete observable result at `state`: what a full execution would return.
    pub fn outcome(&self, state: &FeeState) -> Result<Outcome, crate::surface::Reject> {
        let cost = self.surface.cost(state)?;
        let (old, mut out) = (&self.probe_cost, self.probe.clone());
        let shift =
            |balance: U256, add: u128, sub: u128| balance + U256::from(add) - U256::from(sub);
        out.sender = shift(out.sender, old.total()?, cost.total()?);
        out.beneficiary = shift(out.beneficiary, cost.priority, old.priority);
        out.base_vault = shift(out.base_vault, cost.base, old.base);
        out.l1_vault = shift(out.l1_vault, cost.l1, old.l1);
        out.operator_vault = shift(out.operator_vault, cost.operator, old.operator);
        Ok(out)
    }
}

pub fn lift(case: &Case, probe: &FeeState) -> Result<Lifted, LiftError> {
    let (lifted, channels) = lift_unchecked(case, probe)?;
    if channels.is_empty() {
        Ok(lifted)
    } else {
        Err(LiftError::Refused(channels))
    }
}

/// Lifts without honouring the taint result. Only the negative controls call this directly.
pub fn lift_unchecked(
    case: &Case,
    probe: &FeeState,
) -> Result<(Lifted, BTreeSet<&'static str>), LiftError> {
    let mut vm = Vm::with_inspector(case, Taint::new(case.sender));
    let outcome = execute(&mut vm, case, probe, true).map_err(LiftError::Probe)?;
    let surface = Surface::new(
        outcome.gas,
        case.gas_limit,
        case.max_fee,
        case.tip,
        case.value,
        case.balance,
        estimate_tx_compressed_size(&case.envelope),
    )
    .ok_or_else(|| LiftError::Mismatch("size estimate or gas outside the model".into()))?;
    let cost = surface
        .cost(probe)
        .map_err(|e| LiftError::Mismatch(format!("{e:?}")))?;
    let seen = (outcome.l1_vault, outcome.base_vault, outcome.operator_vault);
    let want = (
        U256::from(cost.l1),
        U256::from(cost.base),
        U256::from(cost.operator),
    );
    if seen != want {
        return Err(LiftError::Mismatch(format!("vaults {seen:?} != {want:?}")));
    }
    Ok((
        Lifted {
            surface,
            probe: outcome,
            probe_cost: cost,
        },
        vm.into_inspector().channels,
    ))
}
