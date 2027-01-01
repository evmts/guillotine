//! What the measuring loops need from an engine.

use suite_core::{EvmBackend, ExecOutput, PreparedWorkload, Workload};

#[derive(Debug, Default, Clone, Copy)]
pub struct Counters {
    pub compiles: u64,
    pub failures: u64,
    pub native: u64,
    pub interpreted: u64,
}

pub trait Engine {
    fn name(&self) -> &'static str;
    /// A cold engine with the time its construction took.
    fn open(&self, w: &Workload) -> Result<(u64, Box<dyn Session>), String>;
}

pub trait Session {
    /// Restores the starting state outside the timer, then runs the transaction.
    fn run(&mut self) -> Result<(u64, ExecOutput), String>;
    fn counters(&self) -> Counters;
}

/// An engine as a cold or warm row of the existing suite's report.
pub struct Row<E> {
    pub id: &'static str,
    pub engine: E,
    pub cold: bool,
}

struct ColdRow<E> {
    engine: E,
    workload: Workload,
}

struct WarmRow(Box<dyn Session>);

impl<E: Engine + Clone + 'static> EvmBackend for Row<E> {
    fn id(&self) -> &str {
        self.id
    }

    fn config_group(&self) -> &str {
        if self.cold { "cold" } else { "warm" }
    }

    fn keccak_cache(&self) -> bool {
        false
    }

    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        if self.cold {
            return Ok(Box::new(ColdRow { engine: self.engine.clone(), workload: w.clone() }));
        }
        let mut session = self.engine.open(w)?.1;
        session.run()?;
        Ok(Box::new(WarmRow(session)))
    }
}

impl<E: Engine> PreparedWorkload for ColdRow<E> {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        self.engine.open(&self.workload)?.1.run()
    }
}

impl PreparedWorkload for WarmRow {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        self.0.run()
    }
}
