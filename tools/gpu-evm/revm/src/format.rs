//! The batch file format. Text, one record per line, fields separated by one space. Numbers of accounts and
//! transactions that can exceed 64 bits are hexadecimal without prefix, all others are decimal. Bytes are
//! hexadecimal, `-` stands for no bytes, no address or no recipient. Empty lines and lines that start with `#`
//! are ignored.
//!
//! Input:
//!
//! ```text
//! fork cancun|prague|osaka
//! account ADDRESS NONCE BALANCE CODE            an account of the pre-state
//! slot KEY VALUE                                a storage slot of the last account
//! block NUMBER TIMESTAMP GAS_LIMIT BASE_FEE BLOB_BASE_FEE PREVRANDAO CHAIN_ID COINBASE
//! hash HASH                                     hash of block NUMBER - 1, then NUMBER - 2, ...
//! tx KIND FROM TO NONCE GAS_LIMIT MAX_FEE PRIORITY_FEE VALUE DATA
//! access ADDRESS                                an access list entry of the last transaction
//! key KEY                                       a storage key of the last access list entry
//! run                                           executes the transactions since the last run
//! ```
//!
//! Output, for every `run` the receipts, and once at the end the state:
//!
//! ```text
//! receipt STATUS GAS_USED GAS_REFUND CREATED OUTPUT
//! log ADDRESS DATA TOPIC...                     a log of the last receipt
//! ran TRANSACTIONS GAS NANOSECONDS
//! account ADDRESS NONCE BALANCE CODE
//! slot KEY VALUE
//! ```

use crate::executor::{Account, BlockInput, Executor, Receipt, Tx};
use revm::primitives::{Address, B256, U256};
use std::fmt::Write;
use std::str::{FromStr, SplitAsciiWhitespace};

/// Reads a whole input, runs it and returns the output.
pub fn run(input: &str) -> Result<String, String> {
    let mut reader = Reader::default();
    for (index, line) in input.lines().enumerate() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        reader.line(line).map_err(|error| format!("line {}: {error}", index + 1))?;
    }
    reader.finish()
}

#[derive(Default)]
struct Reader {
    fork: Option<u32>,
    executor: Option<Executor>,
    accounts: Vec<Account>,
    block: BlockInput,
    txs: Vec<Tx>,
    out: String,
}

impl Reader {
    fn line(&mut self, line: &str) -> Result<(), String> {
        let mut fields = line.split_ascii_whitespace();
        let record = fields.next().ok_or("empty record")?;
        match record {
            "fork" => self.fork = Some(fork(next(&mut fields)?)?),
            "account" => self.accounts.push(Account {
                address: address(next(&mut fields)?)?,
                nonce: decimal(&mut fields)?,
                balance: word(&mut fields)?,
                code: bytes(next(&mut fields)?)?,
                storage: Vec::new(),
            }),
            "slot" => {
                let slot = (word(&mut fields)?, word(&mut fields)?);
                self.accounts.last_mut().ok_or("slot without account")?.storage.push(slot);
            }
            "block" => {
                self.block = BlockInput {
                    number: decimal(&mut fields)?,
                    timestamp: decimal(&mut fields)?,
                    gas_limit: decimal(&mut fields)?,
                    base_fee: word(&mut fields)?,
                    blob_base_fee: word(&mut fields)?,
                    prevrandao: word(&mut fields)?,
                    chain_id: decimal(&mut fields)?,
                    coinbase: address(next(&mut fields)?)?,
                    hashes: Vec::new(),
                }
            }
            "hash" => self.block.hashes.push(B256::from(word(&mut fields)?.to_be_bytes())),
            "tx" => self.txs.push(transaction(&mut fields)?),
            "access" => {
                let entry = (address(next(&mut fields)?)?, Vec::new());
                self.txs.last_mut().ok_or("access without tx")?.access_list.push(entry);
            }
            "key" => {
                let key = word(&mut fields)?;
                let tx = self.txs.last_mut().ok_or("key without tx")?;
                tx.access_list.last_mut().ok_or("key without access")?.1.push(key);
            }
            "run" => self.execute()?,
            other => return Err(format!("unknown record {other}")),
        }
        match fields.next() {
            Some(extra) => Err(format!("unexpected field {extra}")),
            None => Ok(()),
        }
    }

    /// The executor, made from the accounts read so far on first use.
    fn executor(&mut self) -> Result<&mut Executor, String> {
        if self.executor.is_none() {
            let mut executor = Executor::new(self.fork.ok_or("no fork")?)?;
            executor.load(std::mem::take(&mut self.accounts))?;
            self.executor = Some(executor);
        }
        if !self.accounts.is_empty() {
            return Err("account after the first run".into());
        }
        self.executor.as_mut().ok_or_else(|| "no executor".into())
    }

    fn execute(&mut self) -> Result<(), String> {
        let txs = std::mem::take(&mut self.txs);
        let block = self.block.clone();
        let executor = self.executor()?;
        let receipts = executor.execute(txs, &block)?;
        let ns = executor.last_ns;
        for receipt in &receipts {
            write_receipt(&mut self.out, receipt).map_err(|e| e.to_string())?;
        }
        let gas: u64 = receipts.iter().map(|receipt| receipt.gas_used).sum();
        writeln!(self.out, "ran {} {gas} {ns}", receipts.len()).map_err(|e| e.to_string())
    }

    fn finish(mut self) -> Result<String, String> {
        if !self.txs.is_empty() {
            return Err("transactions after the last run".into());
        }
        for account in self.executor()?.dump()? {
            write_account(&mut self.out, &account).map_err(|e| e.to_string())?;
        }
        Ok(self.out)
    }
}

fn transaction(fields: &mut SplitAsciiWhitespace) -> Result<Tx, String> {
    Ok(Tx {
        kind: decimal(fields)?,
        from: address(next(fields)?)?,
        to: match next(fields)? {
            "-" => None,
            to => Some(address(to)?),
        },
        nonce: decimal(fields)?,
        gas_limit: decimal(fields)?,
        max_fee: word(fields)?,
        priority_fee: word(fields)?,
        value: word(fields)?,
        data: bytes(next(fields)?)?,
        access_list: Vec::new(),
    })
}

fn next<'a>(fields: &mut SplitAsciiWhitespace<'a>) -> Result<&'a str, String> {
    fields.next().ok_or_else(|| "missing field".to_string())
}

fn fork(name: &str) -> Result<u32, String> {
    match name {
        "cancun" => Ok(0),
        "prague" => Ok(1),
        "osaka" => Ok(2),
        other => Err(format!("unknown fork {other}")),
    }
}

fn decimal<T: FromStr>(fields: &mut SplitAsciiWhitespace) -> Result<T, String> {
    let text = next(fields)?;
    text.parse().map_err(|_| format!("not a decimal number: {text}"))
}

fn word(fields: &mut SplitAsciiWhitespace) -> Result<U256, String> {
    let text = next(fields)?;
    U256::from_str_radix(text, 16).map_err(|_| format!("not a 256-bit number: {text}"))
}

fn bytes(text: &str) -> Result<Vec<u8>, String> {
    if text == "-" {
        return Ok(Vec::new());
    }
    revm::primitives::hex::decode(text).map_err(|error| error.to_string())
}

fn address(text: &str) -> Result<Address, String> {
    let bytes = bytes(text)?;
    Address::try_from(bytes.as_slice()).map_err(|_| format!("not an address: {text}"))
}

fn hexed(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return "-".into();
    }
    revm::primitives::hex::encode(bytes)
}

fn write_receipt(out: &mut String, receipt: &Receipt) -> std::fmt::Result {
    let created = receipt.created.map_or("-".into(), |address| hexed(address.as_slice()));
    let output = hexed(&receipt.output);
    writeln!(out, "receipt {} {} {} {created} {output}", receipt.status, receipt.gas_used, receipt.gas_refund)?;
    for log in &receipt.logs {
        write!(out, "log {} {}", hexed(log.address.as_slice()), hexed(&log.data.data))?;
        for topic in log.data.topics() {
            write!(out, " {:x}", U256::from_be_bytes(topic.0))?;
        }
        writeln!(out)?;
    }
    Ok(())
}

fn write_account(out: &mut String, account: &Account) -> std::fmt::Result {
    let code = hexed(&account.code);
    writeln!(out, "account {} {} {:x} {code}", hexed(account.address.as_slice()), account.nonce, account.balance)?;
    for (key, value) in &account.storage {
        writeln!(out, "slot {key:x} {value:x}")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::run;

    #[test]
    fn a_transfer_and_a_refusal() {
        let sender = "11".repeat(20);
        let recipient = "22".repeat(20);
        let coinbase = "cc".repeat(20);
        let input = format!(
            "# test\nfork osaka\naccount {sender} 0 de0b6b3a7640000 -\nblock 1 1 60000000 7 1 0 1 {coinbase}\n\
             tx 0 {sender} {recipient} 0 21000 a 0 5 -\ntx 0 {sender} {recipient} 0 21000 a 0 5 -\nrun\n"
        );
        let output = run(&input).unwrap();
        let lines: Vec<&str> = output.lines().collect();
        assert_eq!(lines[0], "receipt 1 21000 0 - -");
        assert_eq!(lines[1], "receipt 32 0 0 - -");
        assert!(lines[2].starts_with("ran 2 21000 "));
        let balance = 10u64.pow(18) - 21_000 * 10 - 5;
        assert_eq!(lines[3], format!("account {sender} 1 {balance:x} -"));
        assert_eq!(lines[4], format!("account {recipient} 0 5 -"));
        assert_eq!(lines[5], format!("account {coinbase} 0 f618 -"));
        assert_eq!(lines.len(), 6);
    }

    #[test]
    fn errors_name_the_line() {
        assert_eq!(run("fork osaka\nslot 1 2\n").unwrap_err(), "line 2: slot without account");
        assert_eq!(run("fork x\n").unwrap_err(), "line 1: unknown fork x");
        assert_eq!(run("fork osaka extra\n").unwrap_err(), "line 1: unexpected field extra");
    }
}
