//! Re-executes capsules and compares receipts, logs and state.

use crate::{
    Result,
    capsule::{Capsule, Footprint, Outcome, Reader, Write},
    engine::Evm2,
    link,
    state::{CapsuleView, CodeTable, Fault, Tap, World, WorldView},
};
use serde::Serialize;
use std::{
    cell::RefCell,
    rc::Rc,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Instant,
};

pub struct Options {
    pub threads: usize,
    pub revm: bool,
    pub in_order: bool,
    pub link: bool,
    pub only: Option<usize>,
    pub select: Option<Footprint>,
    pub fault: Option<Fault>,
}

#[derive(Serialize)]
pub struct Divergence {
    #[serde(skip)]
    index: usize,
    pub capsule: String,
    /// Status or gas differ, so a receipt-only replay would notice.
    pub receipt_visible: bool,
    pub detail: String,
}

#[derive(Serialize)]
pub struct Report {
    pub capsules: usize,
    pub checked: usize,
    pub threads: usize,
    pub linked: bool,
    pub wall_ms: f64,
    pub link_ms: f64,
    pub gas: u64,
    pub receipt_visible: usize,
    pub divergent: Vec<Divergence>,
}

impl Report {
    pub fn print(&self, show: usize) {
        println!(
            "checked {} of {} capsules, {} gas, {} thread(s), {:.1} ms, {}",
            self.checked,
            self.capsules,
            self.gas,
            self.threads,
            self.wall_ms,
            if self.linked {
                "chain linked"
            } else {
                "linkage not checked"
            },
        );
        println!(
            "{} divergent, {} of them visible in receipts",
            self.divergent.len(),
            self.receipt_visible
        );
        for d in self.divergent.iter().take(show) {
            println!("  {}: {}", d.capsule, d.detail);
        }
    }
}

pub fn run(reader: &Reader, opts: &Options) -> Result<Report> {
    let started = Instant::now();
    let picked: Vec<usize> = match (opts.only, &opts.select) {
        (Some(index), _) => vec![index],
        (None, Some(select)) => (0..reader.entries.len())
            .filter(|&i| reader.entries[i].footprint.intersects(select))
            .collect(),
        (None, None) => (0..reader.entries.len()).collect(),
    };
    let codes = Arc::new(CodeTable::new(reader, opts.fault));
    let mut link_ms = 0.0;
    let results = if opts.in_order {
        let start = link::check(reader)?;
        link_ms = ms(started);
        in_order(reader, &codes, start)?
    } else {
        let next = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            let mut handles = Vec::new();
            for worker in 0..opts.threads {
                let (picked, codes, next) = (&picked, &codes, &next);
                handles.push(scope.spawn(move || {
                    let mut link_ms = 0.0;
                    if worker == 0 && opts.link {
                        let started = Instant::now();
                        link::check(reader).map_err(|e| e.to_string())?;
                        link_ms = ms(started);
                    }
                    let part = work(reader, codes, picked, next, opts.revm);
                    part.map(|p| (p, link_ms)).map_err(|e| e.to_string())
                }));
            }
            let mut all = Part::default();
            for handle in handles {
                let (part, ms) = handle.join().map_err(|_| "worker panicked")??;
                all.gas += part.gas;
                all.divergent.extend(part.divergent);
                link_ms += ms;
            }
            Ok::<_, Box<dyn std::error::Error>>(all)
        })?
    };
    let Part { gas, mut divergent } = results;
    divergent.sort_by_key(|d| d.index);
    Ok(Report {
        capsules: reader.entries.len(),
        checked: picked.len(),
        threads: opts.threads,
        linked: opts.link || opts.in_order,
        wall_ms: ms(started),
        link_ms,
        gas,
        receipt_visible: divergent.iter().filter(|d| d.receipt_visible).count(),
        divergent,
    })
}

fn ms(since: Instant) -> f64 {
    since.elapsed().as_secs_f64() * 1e3
}

#[derive(Default)]
struct Part {
    gas: u64,
    divergent: Vec<Divergence>,
}

impl Part {
    fn judge(&mut self, reader: &Reader, index: usize, want: &Outcome, got: Result<Outcome>) {
        if reader.entries[index].tx != u32::MAX {
            self.gas += want.gas;
        }
        if let Some((receipt_visible, detail)) = compare(want, got) {
            let capsule = reader.name(index);
            self.divergent.push(Divergence {
                index,
                capsule,
                receipt_visible,
                detail,
            });
        }
    }
}

fn work(
    reader: &Reader,
    codes: &Arc<CodeTable>,
    picked: &[usize],
    next: &AtomicUsize,
    revm: bool,
) -> Result<Part> {
    const BATCH: usize = 16;
    let mut part = Part::default();
    let mut evm = Evm2::new(false);
    loop {
        let from = next.fetch_add(BATCH, Ordering::Relaxed);
        let Some(batch) = picked.get(from..picked.len().min(from + BATCH)) else {
            break;
        };
        if batch.is_empty() {
            break;
        }
        for &index in batch {
            let capsule = Rc::new(reader.capsule(index)?);
            let head = &reader.blocks[reader.entries[index].block as usize];
            let view = CapsuleView {
                capsule: Rc::clone(&capsule),
                codes: Arc::clone(codes),
            };
            let tap = Tap::new(view, None);
            let got = if revm {
                #[cfg(feature = "revm")]
                {
                    codes.load_revm(reader, &capsule.reads)?;
                    crate::revm_engine::run(head, &capsule.action, tap)
                }
                #[cfg(not(feature = "revm"))]
                unreachable!("rejected while parsing arguments")
            } else {
                codes.load_evm2(reader, &capsule.reads)?;
                evm.run(head, &capsule.action, tap).map(|e| e.outcome)
            };
            part.judge(reader, index, &capsule.outcome, got);
        }
    }
    Ok(part)
}

/// Continues past divergences on the state the engine under test produced, which is the best an
/// in-order replay can do.
fn in_order(reader: &Reader, codes: &CodeTable, start: World) -> Result<Part> {
    let world = Rc::new(RefCell::new(start));
    let mut part = Part::default();
    let mut evm = Evm2::new(false);
    for index in 0..reader.entries.len() {
        let Capsule {
            action,
            reads,
            outcome,
        } = reader.capsule(index)?;
        codes.load_evm2(reader, &reads)?;
        {
            let mut world = world.borrow_mut();
            for hash in reads.accounts.iter().filter_map(|r| r.1).map(|a| a.code) {
                if let Some(code) = codes.evm2(&hash) {
                    world.codes.entry(hash).or_insert(code);
                }
            }
        }
        let head = &reader.blocks[reader.entries[index].block as usize];
        let got = evm.run(head, &action, Tap::new(WorldView(Rc::clone(&world)), None));
        let got = got.map(|done| {
            let mut world = world.borrow_mut();
            world.apply(&done.outcome.writes);
            for (hash, code) in done.deployed {
                world.codes.entry(hash).or_insert(code);
            }
            done.outcome
        });
        part.judge(reader, index, &outcome, got);
    }
    Ok(part)
}

/// `None` when equal, else whether receipts show the difference, and what it is.
fn compare(want: &Outcome, got: Result<Outcome>) -> Option<(bool, String)> {
    let got = match got {
        Ok(got) if got == *want => return None,
        Ok(got) => got,
        // The engine did something else, but nothing says its receipt would differ.
        Err(e) => return Some((!e.to_string().starts_with("read outside"), e.to_string())),
    };
    let mut parts = Vec::new();
    if got.status != want.status {
        parts.push(format!("status {} expected {}", got.status, want.status));
    }
    if got.gas != want.gas {
        parts.push(format!("gas {} expected {}", got.gas, want.gas));
    }
    let receipt_visible = !parts.is_empty();
    if got.logs != want.logs {
        parts.push("logs differ".into());
    }
    if got.writes != want.writes {
        let extra = got.writes.iter().filter(|w| !want.writes.contains(w));
        let missing = want.writes.iter().filter(|w| !got.writes.contains(w));
        let (extra, missing): (Vec<_>, Vec<_>) = (extra.collect(), missing.collect());
        parts.push(format!(
            "{} state writes differ, first: got {} expected {}",
            extra.len().max(missing.len()),
            extra.first().map_or("nothing".into(), |w| show(w)),
            missing.first().map_or("nothing".into(), |w| show(w)),
        ));
    }
    Some((receipt_visible, parts.join(", ")))
}

fn show(write: &Write) -> String {
    match write {
        Write::Account(address, None) => format!("{address} deleted"),
        Write::Account(address, Some(a)) => {
            format!(
                "{address} balance {} nonce {} code {}",
                a.balance, a.nonce, a.code
            )
        }
        Write::Wipe(address) => format!("{address} storage wiped"),
        Write::Slot(address, key, value) => format!("{address}[{key:#x}]={value:#x}"),
    }
}
