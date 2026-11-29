package main

import (
	"fmt"
	"os"

	"github.com/Giulio2002/gevm/host"
	"github.com/Giulio2002/gevm/spec"
	"github.com/Giulio2002/gevm/state"
	"github.com/Giulio2002/gevm/types"
	"github.com/Giulio2002/gevm/vm"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/params"
	"github.com/holiman/uint256"

	"guillotine-blocks-go/internal/replay"
)

type database struct {
	accounts map[types.Address]state.AccountInfo
	storage  map[types.Address]map[uint256.Int]uint256.Int
	codes    map[types.B256][]byte
	hashes   map[uint64]common.Hash
}

func (d *database) Basic(addr types.Address) (state.AccountInfo, bool, error) {
	info, ok := d.accounts[addr]
	return info, ok, nil
}

func (d *database) CodeByHash(hash types.B256) (types.Bytes, error) {
	return d.codes[hash], nil
}

func (d *database) Code(addr types.Address) (types.Bytes, error) {
	return d.accounts[addr].Code, nil
}

func (d *database) Storage(addr types.Address, key uint256.Int) (uint256.Int, error) {
	return d.storage[addr][key], nil
}

func (d *database) HasStorage(addr types.Address) (bool, error) {
	return len(d.storage[addr]) > 0, nil
}

func (d *database) BlockHash(number uint64) (types.B256, error) {
	hash, ok := d.hashes[number]
	if !ok {
		return types.B256{}, fmt.Errorf("missing block hash %d", number)
	}
	return types.B256(hash), nil
}

func (d *database) seedSlot(slot replay.Slot) {
	addr := types.Address(slot.Address)
	if d.storage[addr] == nil {
		d.storage[addr] = make(map[uint256.Int]uint256.Int)
	}
	d.storage[addr][word(slot.Key)] = word(slot.Value)
}

func word(hash common.Hash) uint256.Int {
	var value uint256.Int
	value.SetBytes32(hash[:])
	return value
}

func transaction(tx *replay.Transaction) (host.Transaction, error) {
	if tx.Type > uint8(host.TxTypeEIP7702) {
		return host.Transaction{}, fmt.Errorf("unsupported transaction type %d", tx.Type)
	}
	result := host.Transaction{
		Kind: host.TxKindCreate, TxType: host.TxType(tx.Type),
		Caller: types.Address(tx.From), Value: tx.Value.Int, Input: types.Bytes(tx.Input),
		GasLimit: tx.Gas, GasPrice: tx.GasPrice.Int, Nonce: tx.Nonce,
		MaxFeePerGas: tx.MaxFeePerGas.Int, MaxPriorityFeePerGas: tx.MaxPriorityFeePerGas.Int,
		MaxFeePerBlobGas: tx.MaxFeePerBlobGas.Int,
	}
	if tx.To.Address != nil {
		result.Kind, result.To = host.TxKindCall, types.Address(*tx.To.Address)
	}
	for _, entry := range tx.AccessList {
		access := host.AccessListItem{Address: types.Address(entry.Address)}
		for _, key := range entry.StorageKeys {
			access.StorageKeys = append(access.StorageKeys, word(key))
		}
		result.AccessList = append(result.AccessList, access)
	}
	for _, hash := range tx.BlobVersionedHashes {
		result.BlobHashes = append(result.BlobHashes, word(hash))
	}
	for _, auth := range tx.AuthorizationList {
		result.AuthorizationList = append(result.AuthorizationList, host.Authorization{
			ChainId: auth.ChainID.Int, Address: types.Address(auth.Address), Nonce: auth.Nonce,
			YParity: auth.YParity, R: auth.R.Bytes32(), S: auth.S.Bytes32(),
		})
	}
	return result, nil
}

type preparedBlock struct {
	env          host.BlockEnv
	block        *replay.Block
	transactions []host.Transaction
}

func prepareBlock(block *replay.Block) (preparedBlock, error) {
	cfg := params.MainnetChainConfig
	number := uint256.NewInt(block.Number)
	rules := cfg.Rules(number.ToBig(), true, block.Timestamp)
	if !rules.IsOsaka || rules.IsAmsterdam || !cfg.IsBPO2(number.ToBig(), block.Timestamp) {
		return preparedBlock{}, fmt.Errorf("block %d is outside Osaka/BPO2", block.Number)
	}
	random := word(block.Random)
	fraction := cfg.BlobScheduleConfig.BPO2.UpdateFraction
	// The upstream helper returns uint64. Keep its input within the range
	// where the exponential and its intermediate terms fit.
	if block.ExcessBlobGas > 44*fraction {
		return preparedBlock{}, fmt.Errorf("excess blob gas in block %d exceeds gevm's fee range", block.Number)
	}
	blobPrice := spec.FakeExponential(spec.MinBlobGasPrice, block.ExcessBlobGas, fraction)
	prepared := preparedBlock{
		env: host.BlockEnv{
			Number: *number, Timestamp: *uint256.NewInt(block.Timestamp),
			Beneficiary: types.Address(block.Coinbase), GasLimit: *uint256.NewInt(block.GasLimit),
			BaseFee: block.BaseFee.Int, Prevrandao: &random, BlobGasPrice: *uint256.NewInt(blobPrice),
		},
		block: block, transactions: make([]host.Transaction, len(block.Transactions)),
	}
	for i := range block.Transactions {
		tx, err := transaction(&block.Transactions[i])
		if err != nil {
			return preparedBlock{}, err
		}
		prepared.transactions[i] = tx
	}
	return prepared, nil
}

type engine struct {
	db         *database
	vm         *host.Evm
	codeHashes []types.B256
	blocks     []preparedBlock
	block      *preparedBlock
}

func (e *engine) SeedAccount(account *replay.Account) {
	hash := e.codeHashes[account.CodeID]
	addr := types.Address(account.Address)
	info := state.AccountInfo{
		Balance: account.Balance.Int, Nonce: account.Nonce, CodeHash: hash, Code: e.db.codes[hash],
	}
	e.db.accounts[addr] = info
	if cached := e.vm.Journal.State[addr]; cached != nil {
		// Discovery can encounter an absent read before the first traced touch.
		// Replace the cached absence with the pre-state just discovered.
		cached.Info = info
		cached.OriginalInfo = info
		cached.BlockOriginalInfo = info
		cached.Status &^= state.AccountStatusLoadedAsNotExist
	}
}

func (e *engine) SeedSlot(slot replay.Slot) error {
	e.db.seedSlot(slot)
	addr, key, value := types.Address(slot.Address), word(slot.Key), word(slot.Value)
	if account := e.vm.Journal.State[addr]; account != nil {
		if old := account.Storage[key]; old != nil {
			old.BlockOriginalValue = value
			old.OriginalValue = value
			old.PresentValue = value
		} else {
			account.EnsureStorage()
			account.Storage[key] = state.NewEvmStorageSlot(value, e.vm.Journal.TransactionID-1)
		}
	}
	return nil
}

func (e *engine) HasSeenAccount(addr common.Address) bool {
	account := e.vm.Journal.State[types.Address(addr)]
	return account != nil && !account.Info.IsEmpty()
}

func (e *engine) SlotValue(slot replay.Slot) (common.Hash, error) {
	addr, key := types.Address(slot.Address), word(slot.Key)
	if account := e.vm.Journal.State[addr]; account != nil {
		if cached := account.Storage[key]; cached != nil {
			return cached.PresentValue.Bytes32(), nil
		}
		if account.IsStorageCleared() || account.IsSelfdestructed() || account.IsCreated() {
			return common.Hash{}, nil
		}
	}
	value, err := e.db.Storage(addr, key)
	return value.Bytes32(), err
}

func (e *engine) systemCall(target common.Address, data []byte, checked bool) error {
	// Use the bounded frame path from gevm's EEST block runner. The pinned
	// host.Evm.SystemCall uses a larger gas limit than the 30M protocol budget.
	caller := types.Address(params.SystemAddress)
	targetAddress := types.Address(target)
	context := host.NewEvmHost(e.vm.Journal, &e.vm.Block, host.TxEnv{Caller: caller}, &e.vm.Cfg)
	memory := vm.AcquireMemory()
	defer vm.ReleaseMemory(memory)
	handler := host.NewHandler(context, memory)
	handler.JumpTableCache = e.vm.JumpTableCache
	handler.Runner = vm.DefaultRunner{}
	for _, addr := range handler.Precompiles.WarmAddresses() {
		if _, err := e.vm.Journal.LoadAccount(addr); err != nil {
			return err
		}
	}
	frame := vm.NewFrameInputCall(vm.CallInputs{
		Input: data, GasLimit: 30_000_000, BytecodeAddress: targetAddress, TargetAddress: targetAddress,
		Caller: caller, Value: vm.NewCallValueTransfer(uint256.Int{}), Scheme: vm.CallSchemeCall,
	})
	result := handler.ExecuteFrame(&frame, 0, memory).Call.Result
	e.vm.Journal.CommitTx()
	if checked && !result.Result.IsOk() {
		return fmt.Errorf("system call %s failed: %s", target, result.Result)
	}
	return nil
}

func (e *engine) StartBlock(index int) error {
	e.block = &e.blocks[index]
	e.vm.Block = e.block.env
	if err := e.systemCall(params.BeaconRootsAddress, e.block.block.BeaconRoot[:], false); err != nil {
		return err
	}
	return e.systemCall(params.HistoryStorageAddress, e.block.block.ParentHash[:], false)
}

func (e *engine) Transact(index int) (bool, uint64, error) {
	result := e.vm.Transact(&e.block.transactions[index])
	if result.ValidationError {
		e.vm.Journal.DiscardTx()
		return false, 0, fmt.Errorf("transaction validation: %s", result.Reason)
	}
	if result.Reason == vm.InstructionResultFatalExternalError {
		return false, 0, fmt.Errorf("transaction database access: %s", result.Reason)
	}
	e.vm.Journal.CommitTx()
	return result.IsSuccess(), result.GasUsed, nil
}

func (e *engine) FinishBlock() error {
	for _, withdrawal := range e.block.block.Withdrawals {
		var amount uint256.Int
		amount.Mul(uint256.NewInt(withdrawal.Amount), uint256.NewInt(params.GWei))
		if err := e.vm.Journal.BalanceIncr(types.Address(withdrawal.Address), amount); err != nil {
			return err
		}
	}
	e.vm.Journal.CommitTx()
	if err := e.systemCall(params.WithdrawalQueueAddress, nil, true); err != nil {
		return err
	}
	return e.systemCall(params.ConsolidationQueueAddress, nil, true)
}

func (e *engine) Close() { e.vm.ReleaseEvm() }

func prepare(bundle *replay.Bundle) (replay.Build, error) {
	codes := make(map[types.B256][]byte, len(bundle.Codes))
	codeHashes := make([]types.B256, len(bundle.Codes))
	for i, code := range bundle.Codes {
		hash := types.Keccak256(code)
		codeHashes[i], codes[hash] = hash, code
	}
	blocks := make([]preparedBlock, len(bundle.Blocks))
	for i := range bundle.Blocks {
		block, err := prepareBlock(&bundle.Blocks[i])
		if err != nil {
			return nil, err
		}
		blocks[i] = block
	}
	warmCache := make(map[types.B256][]byte)
	return func(seeds replay.Seeds, discovery bool) (replay.Engine, error) {
		db := &database{
			accounts: make(map[types.Address]state.AccountInfo, len(seeds.Accounts)),
			storage:  make(map[types.Address]map[uint256.Int]uint256.Int),
			codes:    codes, hashes: bundle.Hashes,
		}
		evm := host.NewEvm(db, spec.Osaka, blocks[0].env, host.CfgEnv{ChainId: *uint256.NewInt(1)})
		evm.JumpTableCache = warmCache
		if discovery {
			evm.JumpTableCache = make(map[types.B256][]byte)
		}
		result := &engine{db: db, vm: evm, codeHashes: codeHashes, blocks: blocks}
		for _, account := range seeds.Accounts {
			result.SeedAccount(account)
		}
		for _, slot := range seeds.Slots {
			db.seedSlot(slot)
		}
		return result, nil
	}, nil
}

func main() {
	if err := replay.Run("gevm", prepare); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
