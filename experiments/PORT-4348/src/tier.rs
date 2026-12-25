//! Tiering policy and the compiler thread.
use crate::{
    exec::{Native, Raw, Session, run},
    slice::{Coverage, slice},
    workload::Workload,
};
use revm::{
    context::TxEnv,
    primitives::{B256, Bytes, hardfork::SpecId, map::B256Map},
};
use revmc::{EvmCompiler, OptimizationLevel};
use revmc_context::RawEvmCompilerFn;
use std::{
    sync::mpsc::{Receiver, Sender, channel},
    time::Instant,
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Arm {
    /// revm's interpreter only.
    Interp,
    /// Today's runner: compile every account's code, then run.
    Eager,
    /// Best use of the current stack: interpret first, compile executed contracts in full.
    Full,
    /// Candidate: interpret first, compile only executed blocks, deopt outside them.
    Sliced,
}

pub struct Policy {
    pub arm: Arm,
    pub opt: OptimizationLevel,
    /// Wait for the compiler after each request (one-core model, and deterministic tests).
    pub blocking: bool,
    /// Slices per contract before giving up and compiling it in full.
    pub max_slices: u32,
    /// Test only: never widen, so every uncovered input exercises the guard.
    pub frozen: bool,
    /// Negative control only: ignore exceptional halts inside slices.
    pub no_guard: bool,
}

/// A slice keeping more than this share of the code is not worth it: compile in full.
const MAX_KEPT_PERCENT: usize = 75;

struct Job {
    hash: B256,
    code: Vec<u8>,
    sliced: bool,
    kept_bytes: usize,
    kept_blocks: Option<(usize, usize)>,
}

pub struct Compiled {
    pub hash: B256,
    pub sliced: bool,
    pub bytes: usize,
    pub kept_bytes: usize,
    /// Blocks kept and blocks in the contract, for slices.
    pub kept_blocks: Option<(usize, usize)>,
    pub ns: u64,
    pub error: Option<String>,
    f: Option<RawEvmCompilerFn>,
}

struct Unit {
    code: Bytes,
    submitted: Option<Coverage>,
    slices: u32,
    pending: bool,
    /// Full code requested, or the compiler rejected this contract. No more profiling value.
    settled: bool,
}

pub struct Engine<'w> {
    w: &'w Workload,
    p: Policy,
    units: B256Map<Unit>,
    native: B256Map<Native>,
    coverage: B256Map<Coverage>,
    jobs: Sender<Job>,
    done: Receiver<Compiled>,
    pub compiled: Vec<Compiled>,
    pub deopts: u64,
}

pub struct Call {
    pub raw: Raw,
    /// Every frame of a known contract ran native code, with no re-execution.
    pub native: bool,
    pub deopt: bool,
}

fn compiler_thread(spec: SpecId, opt: OptimizationLevel, jobs: Receiver<Job>, done: Sender<Compiled>, ready: Sender<Result<(), String>>) {
    let mut c = match EvmCompiler::new_llvm(false) {
        Ok(c) => c,
        Err(e) => return drop(ready.send(Err(format!("{e:?}")))),
    };
    c.set_opt_level(opt);
    if ready.send(Ok(())).is_err() {
        return;
    }
    for (id, j) in jobs.into_iter().enumerate() {
        let t = Instant::now();
        // SAFETY: this thread keeps the compiler, and so the code, alive until the engine drops
        // its job sender, which happens after the last session has ended.
        let r = unsafe { c.jit(&format!("p{id}_{:x}", j.hash), &j.code[..], spec) };
        let cleared = c.clear_ir();
        let ns = t.elapsed().as_nanos() as u64;
        let (f, error) = match (r, cleared) {
            (Ok(f), Ok(())) => (Some(f.into_inner()), None),
            (Err(e), _) | (_, Err(e)) => (None, Some(format!("{e:?}"))),
        };
        if done.send(Compiled { hash: j.hash, sliced: j.sliced, bytes: j.code.len(), kept_bytes: j.kept_bytes, kept_blocks: j.kept_blocks, ns, error, f }).is_err() {
            return;
        }
    }
}

impl<'w> Engine<'w> {
    pub fn new(w: &'w Workload, p: Policy) -> Result<Self, String> {
        let (jobs, job_rx) = channel();
        let (done_tx, done) = channel();
        if p.arm != Arm::Interp {
            let (ready_tx, ready) = channel();
            let (spec, opt) = (w.spec, p.opt);
            std::thread::Builder::new()
                .stack_size(64 << 20)
                .spawn(move || compiler_thread(spec, opt, job_rx, done_tx, ready_tx))
                .map_err(|e| e.to_string())?;
            ready.recv().map_err(|e| e.to_string())??;
        }
        let units = w
            .codes
            .iter()
            .map(|(h, c)| (*h, Unit { code: c.clone(), submitted: None, slices: 0, pending: false, settled: false }))
            .collect();
        Ok(Self {
            w,
            p,
            units,
            native: Default::default(),
            coverage: Default::default(),
            jobs,
            done,
            compiled: Vec::new(),
            deopts: 0,
        })
    }

    /// Today's behaviour: block until every account's code is compiled in full.
    pub fn compile_everything(&mut self) -> Result<(), String> {
        for (h, _) in &self.w.codes {
            self.submit(*h, false)?;
        }
        self.wait()?;
        match self.compiled.iter().find_map(|c| c.error.clone()) {
            Some(e) => Err(e),
            None => Ok(()),
        }
    }

    fn submit(&mut self, hash: B256, sliced: bool) -> Result<(), String> {
        let Some(u) = self.units.get_mut(&hash) else { return Ok(()) };
        let mut job = Job { hash, code: u.code.to_vec(), sliced, kept_bytes: u.code.len(), kept_blocks: None };
        if sliced {
            let Some(seen) = self.coverage.get(&hash) else { return Ok(()) };
            let s = slice(&u.code, seen);
            // `frozen` exists to stress the guard, so it always slices.
            if s.hot_bytes * 100 > u.code.len() * MAX_KEPT_PERCENT && !self.p.frozen {
                return self.submit(hash, false);
            }
            job.kept_bytes = s.hot_bytes;
            job.kept_blocks = Some((s.hot_blocks, s.blocks));
            job.code = s.code;
            u.submitted = Some(seen.clone());
            u.slices += 1;
        } else {
            u.settled = true;
        }
        u.pending = true;
        self.jobs.send(job).map_err(|_| "compiler thread stopped".to_string())
    }

    fn install(&mut self, c: Compiled) -> Result<(), String> {
        let hash = c.hash;
        let u = self.units.get_mut(&hash).ok_or("unknown contract compiled")?;
        u.pending = false;
        match c.f {
            Some(f) => {
                self.native.insert(hash, Native { f, sliced: c.sliced && !self.p.no_guard });
            }
            // A contract the compiler rejects stays on the interpreter.
            None => {
                u.settled = true;
                self.native.remove(&hash);
            }
        }
        self.compiled.push(c);
        // Paths learned while this compile was in flight.
        self.consider(hash)
    }

    fn wait(&mut self) -> Result<(), String> {
        while self.units.values().any(|u| u.pending) {
            let c = self.done.recv().map_err(|_| "compiler thread died")?;
            self.install(c)?;
        }
        Ok(())
    }

    /// Requests code for an executed contract if there is something new to compile.
    fn consider(&mut self, hash: B256) -> Result<(), String> {
        let Some(u) = self.units.get(&hash) else { return Ok(()) };
        if u.pending || u.settled {
            return Ok(());
        }
        match self.p.arm {
            Arm::Full => self.submit(hash, false),
            Arm::Sliced => {
                if u.submitted.as_ref() == self.coverage.get(&hash) || (self.p.frozen && u.slices > 0) {
                    return Ok(());
                }
                self.submit(hash, u.slices < self.p.max_slices)
            }
            Arm::Interp | Arm::Eager => Ok(()),
        }
    }

    pub fn call(&mut self, tx: &TxEnv) -> Result<Call, String> {
        while let Ok(c) = self.done.try_recv() {
            self.install(c)?;
        }
        let profile = self.p.arm == Arm::Sliced;
        let mut s = Session::new(&self.native, profile.then_some(&mut self.coverage));
        let mut raw = run(self.w, tx, &mut s);
        let (mut seen, deopt, ran_native) = (s.interpreted, s.deopt, s.ran_native);
        if let Some(hash) = deopt {
            // Nothing was committed. Drop the result and take the interpreter's answer.
            self.deopts += 1;
            let none = B256Map::default();
            let mut s = Session::new(&none, Some(&mut self.coverage));
            raw = run(self.w, tx, &mut s);
            seen = s.interpreted;
            if !self.p.frozen {
                // Interpret this contract until its replacement arrives, so a contract costs at
                // most one re-execution per compile.
                self.native.remove(&hash);
                let u = self.units.get(&hash).ok_or("deopt in unknown contract")?;
                if u.submitted.as_ref() == self.coverage.get(&hash) && !u.pending && !u.settled {
                    // The original halts here too: slicing cannot help this contract.
                    self.submit(hash, false)?;
                }
            }
        }
        let native = ran_native && deopt.is_none() && !seen.iter().any(|h| self.units.contains_key(h));
        for h in seen {
            self.consider(h)?;
        }
        if self.p.blocking {
            self.wait()?;
        }
        Ok(Call { raw, native, deopt: deopt.is_some() })
    }
}
