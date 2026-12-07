export { GuillotineError, type GuillotineErrorType } from './errors.js'
export type {
	BlockExecutionOptions,
	BlockExecutionResult,
	BlockInfo,
	BlockTransactionResult,
	CreateOptions,
	ExecutionOptions,
	ExecutionParams,
	Hardfork,
	JitStats,
	ResolvedExecutionOptions,
	TransactionParams,
	FrameTransactionParams,
} from './evm/evm.js'
export { CallType, GuillotineEvm } from './evm/evm.js'
export type { LogEntry, SelfDestructRecord, StorageAccessRecord } from './evm/execution-result.js'
export { ExecutionResult } from './evm/execution-result.js'
export { LIBRARY_ENV, NAPI_ENV, resolveLibraryPath, resolveNapiPath } from './native/library.js'
export { Address, Bytes, Hash, U256 } from './primitives/index.js'
