package main

import (
	"encoding/binary"
	"fmt"
	"math/big"
	"os"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/consensus/misc/eip4844"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"

	"guillotine-blocks-go/internal/replay"
)

type reader struct {
	accounts map[common.Address]*types.StateAccount
	storage  map[common.Address]map[common.Hash]common.Hash
	codes    map[common.Hash][]byte
}

func (r *reader) Account(addr common.Address) (*types.StateAccount, error) {
	if account := r.accounts[addr]; account != nil {
		return account.Copy(), nil
	}
	return nil, nil
}

func (r *reader) Storage(addr common.Address, key common.Hash) (common.Hash, error) {
	return r.storage[addr][key], nil
}

func (r *reader) Has(_ common.Address, hash common.Hash) bool {
	_, ok := r.codes[hash]
	return ok
}

func (r *reader) Code(_ common.Address, hash common.Hash) []byte  { return r.codes[hash] }
func (r *reader) CodeSize(_ common.Address, hash common.Hash) int { return len(r.codes[hash]) }

func (r *reader) seedSlot(slot replay.Slot) {
	if r.storage[slot.Address] == nil {
		r.storage[slot.Address] = make(map[common.Hash]common.Hash)
	}
	r.storage[slot.Address][slot.Key] = slot.Value
}

type jumpCache map[common.Hash]vm.BitVec

func (j jumpCache) Load(hash common.Hash) (vm.BitVec, bool) {
	code, ok := j[hash]
	return code, ok
}
func (j jumpCache) Store(hash common.Hash, code vm.BitVec) { j[hash] = code }

type preparedBlock struct {
	context     vm.BlockContext
	messages    []core.Message
	withdrawals types.Withdrawals
	beaconRoot  common.Hash
	parentHash  common.Hash
}

func prepareBlock(block *replay.Block) (preparedBlock, error) {
	cfg := params.MainnetChainConfig
	number := new(big.Int).SetUint64(block.Number)
	rules := cfg.Rules(number, true, block.Timestamp)
	if !rules.IsOsaka || rules.IsAmsterdam || !cfg.IsBPO2(number, block.Timestamp) {
		return preparedBlock{}, fmt.Errorf("block %d is outside Osaka/BPO2", block.Number)
	}
	prepared := preparedBlock{
		context: vm.BlockContext{
			CanTransfer: core.CanTransfer,
			Transfer:    core.Transfer,
			Coinbase:    block.Coinbase, GasLimit: block.GasLimit, BlockNumber: number,
			Time: block.Timestamp, Difficulty: new(big.Int), BaseFee: block.BaseFee.ToBig(),
			BlobBaseFee: eip4844.CalcBlobFee(cfg, &types.Header{Time: block.Timestamp, ExcessBlobGas: &block.ExcessBlobGas}), Random: &block.Random,
		},
		messages:   make([]core.Message, len(block.Transactions)),
		beaconRoot: block.BeaconRoot, parentHash: block.ParentHash,
	}
	for i := range block.Transactions {
		tx := &block.Transactions[i]
		if tx.Type > types.SetCodeTxType {
			return preparedBlock{}, fmt.Errorf("unsupported transaction type %d", tx.Type)
		}
		prepared.messages[i] = message(tx)
	}
	for _, w := range block.Withdrawals {
		prepared.withdrawals = append(prepared.withdrawals, &types.Withdrawal{Address: w.Address, Amount: w.Amount})
	}
	return prepared, nil
}

func message(tx *replay.Transaction) core.Message {
	msg := core.Message{
		To: tx.To.Address, From: tx.From, Nonce: tx.Nonce, Value: &tx.Value.Int,
		GasLimit: tx.Gas, GasPrice: &tx.GasPrice.Int, Data: tx.Input,
		GasFeeCap: &tx.GasPrice.Int, GasTipCap: &tx.GasPrice.Int,
	}
	if tx.Type >= types.DynamicFeeTxType {
		msg.GasFeeCap, msg.GasTipCap = &tx.MaxFeePerGas.Int, &tx.MaxPriorityFeePerGas.Int
	}
	for _, entry := range tx.AccessList {
		msg.AccessList = append(msg.AccessList, types.AccessTuple{Address: entry.Address, StorageKeys: entry.StorageKeys})
	}
	if tx.Type == types.BlobTxType {
		msg.BlobGasFeeCap, msg.BlobHashes = &tx.MaxFeePerBlobGas.Int, tx.BlobVersionedHashes
	}
	if tx.Type == types.SetCodeTxType {
		msg.SetCodeAuthorizations = make([]types.SetCodeAuthorization, 0, len(tx.AuthorizationList))
		for _, auth := range tx.AuthorizationList {
			msg.SetCodeAuthorizations = append(msg.SetCodeAuthorizations, types.SetCodeAuthorization{
				ChainID: auth.ChainID.Int, Address: auth.Address, Nonce: auth.Nonce,
				V: auth.YParity, R: auth.R.Int, S: auth.S.Int,
			})
		}
	}
	return msg
}

type engine struct {
	reader     *reader
	state      *state.StateDB
	vm         *vm.EVM
	gasPool    *core.GasPool
	codeHashes []common.Hash
	blocks     []preparedBlock
	block      *preparedBlock
	jumpCache  jumpCache
	hashes     map[uint64]common.Hash
	hashErr    error
}

func (e *engine) SeedAccount(account *replay.Account) {
	hash := e.codeHashes[account.CodeID]
	e.reader.accounts[account.Address] = &types.StateAccount{
		Nonce: account.Nonce, Balance: &account.Balance.Int,
		Root: types.EmptyRootHash, CodeHash: hash[:],
	}
}

func (e *engine) SeedSlot(slot replay.Slot) error {
	if e.state.Exist(slot.Address) {
		// The discovery pass can add a slot to an already-loaded account.
		// Finalise makes the value the transaction's original storage value.
		e.state.SetState(slot.Address, slot.Key, slot.Value)
		e.state.Finalise(e.vm.GetRules())
		return e.state.Error()
	}
	e.reader.seedSlot(slot)
	return nil
}

func (e *engine) HasSeenAccount(addr common.Address) bool {
	return e.reader.accounts[addr] != nil || e.state.Exist(addr)
}

func (e *engine) SlotValue(slot replay.Slot) (common.Hash, error) {
	return e.state.GetCommittedState(slot.Address, slot.Key), e.state.Error()
}

// blockHash records a missing bundle entry, because GetHash cannot return an error.
func (e *engine) blockHash(number uint64) common.Hash {
	hash, ok := e.hashes[number]
	if !ok && e.hashErr == nil {
		e.hashErr = fmt.Errorf("missing block hash %d", number)
	}
	return hash
}

func (e *engine) err() error {
	if e.hashErr != nil {
		return e.hashErr
	}
	return e.state.Error()
}

func (e *engine) StartBlock(index int) error {
	e.block = &e.blocks[index]
	context := e.block.context
	context.GetHash = e.blockHash
	e.vm = vm.NewEVM(context, e.state, params.MainnetChainConfig, vm.Config{})
	e.vm.SetJumpDestCache(e.jumpCache)
	e.gasPool = core.NewGasPool(e.block.context.GasLimit)
	core.ProcessBeaconBlockRoot(e.block.beaconRoot, e.vm, nil)
	core.ProcessParentBlockHash(e.block.parentHash, e.vm, nil)
	return e.err()
}

func (e *engine) Transact(index int) (bool, uint64, error) {
	// The bundle provides recovered senders and receipt fields, without signed
	// transactions. Log bookkeeping only needs a unique transaction key.
	var txKey common.Hash
	binary.BigEndian.PutUint64(txKey[16:24], e.block.context.BlockNumber.Uint64())
	binary.BigEndian.PutUint64(txKey[24:], uint64(index))
	e.state.SetTxContext(txKey, index, uint32(index+1))
	result, err := core.ApplyMessage(e.vm, &e.block.messages[index], e.gasPool)
	if err != nil {
		return false, 0, err
	}
	e.state.Finalise(e.vm.GetRules())
	return !result.Failed(), result.UsedGas, e.err()
}

func (e *engine) FinishBlock() error {
	index := uint32(len(e.block.messages) + 1)
	rules := e.vm.GetRules()
	core.ProcessWithdrawals(e.block.withdrawals, e.vm, index, nil)
	var requests [][]byte
	if err := core.ProcessWithdrawalQueue(&requests, rules, e.vm, index, nil); err != nil {
		return err
	}
	if err := core.ProcessConsolidationQueue(&requests, rules, e.vm, index, nil); err != nil {
		return err
	}
	return e.err()
}

func (*engine) Close() {}

func prepare(bundle *replay.Bundle) (replay.Build, error) {
	codeHashes := make([]common.Hash, len(bundle.Codes))
	codes := make(map[common.Hash][]byte, len(bundle.Codes))
	for i, code := range bundle.Codes {
		hash := crypto.Keccak256Hash(code)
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
	warmJumpCache := make(jumpCache)
	return func(seeds replay.Seeds, discovery bool) (replay.Engine, error) {
		r := &reader{
			accounts: make(map[common.Address]*types.StateAccount, len(seeds.Accounts)),
			storage:  make(map[common.Address]map[common.Hash]common.Hash),
			codes:    codes,
		}
		cache := warmJumpCache
		if discovery {
			cache = make(jumpCache)
		}
		db, err := state.NewWithReader(types.EmptyRootHash, state.NewDatabaseForTesting(), r)
		if err != nil {
			return nil, err
		}
		e := &engine{reader: r, state: db, codeHashes: codeHashes, blocks: blocks, jumpCache: cache, hashes: bundle.Hashes}
		for _, account := range seeds.Accounts {
			e.SeedAccount(account)
		}
		for _, slot := range seeds.Slots {
			r.seedSlot(slot)
		}
		return e, nil
	}, nil
}

func main() {
	if err := replay.Run("geth", prepare); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
