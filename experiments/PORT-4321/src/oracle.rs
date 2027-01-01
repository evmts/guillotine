//! The maintained comparator, included unmodified, plus the thin glue that lets this crate
//! drive its private Arc handler over a stream of transactions.

#[allow(dead_code, unreachable_code, clippy::all)]
pub mod original {
    include!(concat!(env!("OUT_DIR"), "/original.rs"));

    pub mod glue {
        use super::*;

        pub const TOKEN: Address = NATIVE_FIAT_TOKEN;
        pub const AUTHORITY: Address = NATIVE_COIN_AUTHORITY;
        pub const CONTROL: Address = NATIVE_COIN_CONTROL;
        pub const LOG_SYSTEM: Address = SYSTEM_ADDRESS;
        pub const COINBASE: Address = VALIDATOR;
        pub const MAX_PRICE: u64 = MAX_FEE;
        pub const PRICE: u64 = BASE_FEE + PRIORITY_FEE;
        pub const TX_GAS_CAP: u64 = 16_777_216;

        #[derive(Clone, Debug)]
        pub struct Tx {
            pub from: Address,
            pub to: Address,
            pub nonce: u64,
            pub gas_limit: u64,
            pub value: U256,
            pub input: Vec<u8>,
        }

        impl Tx {
            pub fn env(&self) -> TxEnv {
                eip1559_tx(self.from, self.to, self.value, &self.input, self.nonce, self.gas_limit)
            }
        }

        /// Everything a receipt consumer sees. `Rejected` transactions never enter a block.
        #[derive(Clone, Debug, PartialEq, Eq)]
        pub enum Status {
            Success,
            Revert,
            Halt(String),
            Rejected(String),
        }

        #[derive(Clone, Debug, PartialEq, Eq)]
        pub struct Outcome {
            pub status: Status,
            pub gas_used: u64,
            pub output: Bytes,
            pub logs: Vec<Log>,
        }

        pub type Db = ArcDb;
        /// Accounts a transaction loaded and the storage slots it changed.
        pub type Touched = Vec<(Address, Vec<U256>)>;

        /// Mainnet genesis system contracts, as the comparator installs them.
        pub fn genesis(preanalyze: bool) -> Db {
            workload_db(&Workload::new("stream", NATIVE_FIAT_TOKEN), preanalyze)
        }

        pub fn fund(db: &mut Db, address: Address, balance: U256) {
            install(db, address, eoa_info(balance), &[]);
        }

        /// Give `address` an EIP-7702 delegation, as many live Arc senders have.
        pub fn delegate(db: &mut Db, address: Address, target: Address, nonce: u64, balance: U256) {
            let code = Bytecode::new_eip7702(target);
            let info = AccountInfo { balance, nonce, code_hash: code.hash_slow(), code: Some(code), ..Default::default() };
            install(db, address, info, &[]);
        }

        pub fn deploy(db: &mut Db, address: Address, code: &[u8]) {
            install(db, address, contract_info(code, 1, true), &[]);
        }

        pub struct Engine {
            evm: ArcEvm,
        }

        impl Engine {
            pub fn new(db: Db) -> Self {
                Self { evm: build_evm(db) }
            }

            pub fn db(&mut self) -> &mut Db {
                &mut self.evm.ctx.journaled_state.database
            }

            pub fn into_db(self) -> Db {
                self.evm.ctx.journaled_state.database
            }

            /// Run through the maintained `ArcHandler`; state stays in the journal.
            pub fn run(&mut self, tx: TxEnv) -> Result<ExecutionResult, String> {
                self.evm.ctx.set_tx(tx);
                ArcHandler.run(&mut self.evm).map_err(|e| format!("{e:?}"))
            }

            /// Move journaled state into the database (what the comparator does per transaction).
            pub fn commit(&mut self) {
                let state = self.evm.ctx.journal_mut().finalize();
                self.evm.ctx.db_mut().commit(state);
            }

            /// Commit and report every loaded account with the storage keys whose value changed.
            pub fn commit_touched(&mut self) -> Touched {
                let state = self.evm.ctx.journal_mut().finalize();
                let touched = state.iter().map(|(a, s)| (*a, s.storage.iter().filter(|(_, v)| v.is_changed()).map(|(k, _)| *k).collect())).collect();
                self.evm.ctx.db_mut().commit(state);
                touched
            }
        }

        pub fn outcome(result: Result<ExecutionResult, String>) -> Outcome {
            let result = match result {
                Ok(result) => result,
                Err(e) => {
                    return Outcome { status: Status::Rejected(e), gas_used: 0, output: Bytes::new(), logs: Vec::new() };
                }
            };
            let status = match &result {
                ExecutionResult::Success { .. } => Status::Success,
                ExecutionResult::Revert { .. } => Status::Revert,
                ExecutionResult::Halt { reason, .. } => Status::Halt(format!("{reason:?}")),
            };
            Outcome {
                status,
                gas_used: result.tx_gas_used(),
                output: result.output().cloned().unwrap_or_default(),
                logs: result.logs().to_vec(),
            }
        }

        /// One workload of the maintained comparator, timed by the maintained code.
        pub fn original_revm_ns(name: &str) -> (u64, f64, f64) {
            let all = workloads();
            let wl = all.iter().find(|w| w.name == name).expect("known workload");
            let (_, fresh) = bench_revm(wl, false);
            let (digest, tuned) = bench_revm(wl, true);
            (digest.gas_used, fresh, tuned)
        }

        pub fn check_constants() {
            check_abi_constants();
        }

        pub fn workload_codes() -> [(&'static str, &'static [u8]); 3] {
            [("compute_clz_loop_200", COMPUTE_CLZ_CODE), ("keccak_mapping_slot_64", KECCAK_MAPPING_CODE), ("amm_constant_product_64", AMM_QUOTE_CODE)]
        }

        pub fn revert_blob(msg: &str) -> Bytes {
            revert_message(msg)
        }
    }
}
