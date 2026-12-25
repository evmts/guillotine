//! The question a user asks: a set of edits to history, written as text.

use crate::bundle::{self, Bundle};
use revm::{
    context_interface::cfg::gas_params::GasId,
    primitives::{Address, B256, Bytes, HashMap, U256},
    state::Bytecode,
};
use serde_json::{Value, json};

#[derive(Clone, Debug)]
pub enum StateEdit {
    Slot(Address, U256, U256),
    Balance(Address, U256),
    Code(Address, B256),
}

#[derive(Clone, Debug)]
pub enum TxEdit {
    Drop,
    Input(Bytes),
}

#[derive(Clone, Debug, Default)]
pub struct Edits {
    /// Applied at the start of the given block (index into the bundle), in order.
    pub state: Vec<(usize, StateEdit)>,
    pub txs: HashMap<(usize, usize), TxEdit>,
    pub gas: Vec<(GasId, u64)>,
    pub codes: HashMap<B256, Bytecode>,
}

pub const SYNTAX: &str = "\
  slot ADDRESS SLOT VALUE [@BLOCK]    storage value from the start of a block (default @0)
  balance ADDRESS WEI [@BLOCK]        balance, in hex
  code ADDRESS HEX [@BLOCK]           replace contract code
  input BLOCK TX HEX                  replace a transaction's calldata
  drop BLOCK TX                       remove a transaction
  gas NAME VALUE                      change a gas parameter everywhere, e.g. gas cold_storage_cost 4200
BLOCK and TX are indexes in the bundle. Join several edits with ';'.";

impl Edits {
    pub fn parse(line: &str, bundle: &Bundle) -> Result<Self, String> {
        let mut edits = Self::default();
        for part in line.split(';').map(str::trim).filter(|p| !p.is_empty()) {
            edits.push(part, bundle).map_err(|e| format!("{part:.60}: {e}"))?;
        }
        Ok(edits)
    }

    fn push(&mut self, part: &str, bundle: &Bundle) -> Result<(), String> {
        let mut words: Vec<&str> = part.split_whitespace().collect();
        let at = match words.last().and_then(|w| w.strip_prefix('@')) {
            Some(n) => {
                words.pop();
                n.parse().map_err(|_| "bad block index")?
            }
            None => 0,
        };
        if at >= bundle.blocks.len() {
            return Err("block index out of range".into());
        }
        let number = |s: &str| s.parse::<usize>().map_err(|_| format!("bad index {s:?}"));
        match words[..] {
            ["slot", a, k, v] => {
                self.state.push((at, StateEdit::Slot(bundle::addr(a)?, bundle::word(k)?, bundle::word(v)?)));
            }
            ["balance", a, v] => self.state.push((at, StateEdit::Balance(bundle::addr(a)?, bundle::word(v)?))),
            ["code", a, c] => {
                let (hash, code) = bundle::code(bundle::bytes(c)?)?;
                self.codes.insert(hash, code);
                self.state.push((at, StateEdit::Code(bundle::addr(a)?, hash)));
            }
            ["input", b, t, data] => {
                let at = (number(b)?, number(t)?);
                self.tx(at, TxEdit::Input(bundle::bytes(data)?), bundle)?;
            }
            ["drop", b, t] => self.tx((number(b)?, number(t)?), TxEdit::Drop, bundle)?,
            ["gas", name, v] => {
                let id = GasId::from_name(name).ok_or("unknown gas parameter")?;
                self.gas.push((id, v.parse().map_err(|_| "bad gas value")?));
            }
            _ => return Err("unknown edit".into()),
        }
        Ok(())
    }

    fn tx(&mut self, at: (usize, usize), edit: TxEdit, bundle: &Bundle) -> Result<(), String> {
        if bundle.blocks.get(at.0).is_none_or(|b| at.1 >= b.txs.len()) {
            return Err("no such transaction".into());
        }
        self.txs.insert(at, edit);
        Ok(())
    }

    /// Writes the edits into bundle JSON so the shipped runner can replay the same question.
    pub fn write_into(&self, json: &mut Value) -> Result<(), String> {
        if !self.gas.is_empty() {
            return Err("the bundle format cannot express gas edits".into());
        }
        for (at, edit) in &self.state {
            if *at != 0 {
                return Err("the bundle format cannot express edits after the first block".into());
            }
            let (address, code) = match edit {
                StateEdit::Slot(a, ..) | StateEdit::Balance(a, _) => (a, None),
                StateEdit::Code(a, h) => (a, Some(self.codes[h].original_bytes())),
            };
            let code_id = code.map(|c| {
                let codes = json["codes"].as_array_mut().expect("codes");
                codes.push(json!(c.to_string()));
                codes.len() - 1
            });
            let account = json["accounts"]
                .as_array_mut()
                .expect("accounts")
                .iter_mut()
                .find(|a| a["address"].as_str().and_then(|s| bundle::addr(s).ok()) == Some(*address))
                .ok_or("edited account is not in the bundle")?;
            match edit {
                StateEdit::Balance(_, wei) => account["balance"] = json!(format!("{wei:#x}")),
                StateEdit::Code(..) => account["code_id"] = json!(code_id),
                StateEdit::Slot(_, slot, val) => {
                    let storage = account["storage"].as_array_mut().expect("storage");
                    storage.retain(|s| s[0].as_str().and_then(|s| bundle::word(s).ok()) != Some(*slot));
                    storage.push(json!([format!("{slot:#x}"), format!("{val:#x}"), 0, 0]));
                }
            }
        }
        for ((b, t), edit) in &self.txs {
            match edit {
                TxEdit::Input(data) => json["blocks"][b]["transactions"][t]["input"] = json!(data.to_string()),
                TxEdit::Drop => return Err("dropping shifts indexes; not exported".into()),
            }
        }
        Ok(())
    }
}
