//! Shrink a diverging scenario while the same field keeps diverging.

use crate::{
    engine::Divergence,
    scenario::{Scenario, Stmt, compile},
};
use op_revm::revm::primitives::U256;

pub fn size(sc: &Scenario) -> usize {
    let code: usize = sc.accts.iter().map(|a| compile(&a.code).len()).sum();
    code + sc.txs.iter().map(|t| t.input.len()).sum::<usize>()
}

fn smaller_code(code: &[Stmt]) -> Vec<Vec<Stmt>> {
    let mut out = vec![];
    if code.is_empty() {
        return out;
    }
    out.push(vec![]);
    for i in 0..code.len() {
        let mut c = code.to_vec();
        c.remove(i);
        out.push(c);
        if let Stmt::Loop(n, body) = &code[i] {
            let mut c = code.to_vec();
            c.splice(i..=i, body.clone());
            out.push(c);
            for b in smaller_code(body) {
                let mut c = code.to_vec();
                c[i] = Stmt::Loop(*n, b);
                out.push(c);
            }
            if *n > 1 {
                let mut c = code.to_vec();
                c[i] = Stmt::Loop(n / 2, body.clone());
                out.push(c);
            }
        }
    }
    out
}

/// Every one-step simplification, most aggressive first.
fn candidates(sc: &Scenario) -> Vec<Scenario> {
    let mut out = Vec::new();
    let mut edit = |f: &dyn Fn(&mut Scenario)| {
        let mut c = sc.clone();
        f(&mut c);
        if c != *sc {
            out.push(c);
        }
    };
    for i in (0..sc.txs.len()).rev() {
        edit(&|c| {
            // Later nonces of the same sender close the gap.
            let gone = c.txs.remove(i);
            for t in &mut c.txs[i..] {
                if t.from == gone.from && t.kind != 0x7E && gone.kind != 0x7E && t.nonce > 0 {
                    t.nonce -= 1;
                }
            }
        });
        edit(&|c| {
            c.txs.remove(i);
        });
    }
    for i in 0..sc.accts.len() {
        edit(&|c| {
            c.accts.remove(i);
        });
        for code in smaller_code(&sc.accts[i].code) {
            edit(&|c| c.accts[i].code = code.clone());
        }
        for j in 0..sc.accts[i].slots.len() {
            edit(&|c| {
                c.accts[i].slots.remove(j);
            });
        }
    }
    for i in 0..sc.txs.len() {
        let n = sc.txs[i].input.len();
        for keep in [0, n / 2, n.saturating_sub(32), n.saturating_sub(1)] {
            edit(&|c| c.txs[i].input.truncate(keep));
        }
        edit(&|c| c.txs[i].input.fill(0));
        edit(&|c| c.txs[i].value = U256::ZERO);
        edit(&|c| c.txs[i].mint = c.txs[i].mint.min(1));
        edit(&|c| c.txs[i].tip = 0);
        edit(&|c| c.txs[i].access.clear());
        edit(&|c| c.txs[i].max_fee = c.txs[i].max_fee.min(sc.base_fee));
        if sc.txs[i].kind != 0x7E {
            edit(&|c| (c.txs[i].kind, c.txs[i].tip) = (0, 0));
        }
        for j in 0..sc.txs[i].access.len() {
            edit(&|c| {
                c.txs[i].access.remove(j);
            });
        }
    }
    out
}

/// Returns the reduced scenario, its divergence and how many candidates were executed.
pub fn reduce(mut sc: Scenario, mut found: Divergence, check: &dyn Fn(&Scenario) -> Option<Divergence>) -> (Scenario, Divergence, usize) {
    let mut runs = 0;
    'again: while runs < 20_000 {
        for c in candidates(&sc) {
            runs += 1;
            if let Some(d) = check(&c).filter(|d| d.field == found.field) {
                (sc, found) = (c, d);
                continue 'again;
            }
        }
        break;
    }
    (sc, found, runs)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_only_what_the_failure_needs() {
        let sc = crate::generate::block(3, 5);
        let from = sc.txs[0].from;
        let check = |c: &Scenario| {
            c.txs.iter().any(|t| t.from == from).then(|| Divergence { tx: 0, field: "gas", detail: String::new() })
        };
        let (small, _, _) = reduce(sc.clone(), check(&sc).unwrap(), &check);
        assert_eq!((small.txs.len(), small.accts.len(), size(&small)), (1, 0, 0));
    }
}
