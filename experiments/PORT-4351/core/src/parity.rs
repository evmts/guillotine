//! Every run of a transaction, on any engine, must end the same way.

#[derive(Debug, Clone, PartialEq)]
pub struct Ending {
    pub success: bool,
    pub gas: u64,
    pub output: Vec<u8>,
}

/// Compares every ending with the first one seen.
#[derive(Default)]
pub struct Parity(Option<(String, Ending)>);

impl Parity {
    pub fn check(&mut self, who: &str, end: Ending) -> Result<(), String> {
        if !end.success {
            return Err(format!("{who}: the transaction failed after {} gas", end.gas));
        }
        let Some((first, expected)) = &self.0 else {
            self.0 = Some((who.into(), end));
            return Ok(());
        };
        if *expected == end {
            return Ok(());
        }
        let same = expected.output == end.output;
        Err(format!("{who} disagrees with {first}: {} gas, {} expected; same output: {same}", end.gas, expected.gas))
    }

    pub fn gas(&self) -> u64 {
        self.0.as_ref().map_or(0, |(_, e)| e.gas)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn any_difference_between_engines_is_refused() {
        let end = |success, gas, output: &[u8]| Ending { success, gas, output: output.to_vec() };
        let mut p = Parity::default();
        p.check("a", end(true, 21_000, &[1])).unwrap();
        p.check("b", end(true, 21_000, &[1])).unwrap();
        assert!(p.check("b", end(true, 21_001, &[1])).unwrap_err().contains("21001 gas, 21000 expected"));
        assert!(p.check("b", end(true, 21_000, &[2])).unwrap_err().contains("same output: false"));
        assert!(p.check("b", end(false, 21_000, &[1])).unwrap_err().contains("failed"));
        assert_eq!(p.gas(), 21_000);
    }
}
