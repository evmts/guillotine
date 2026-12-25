package main

import (
	"fmt"
	"math/big"
	"slices"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/consensus/misc/eip4844"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/params"
)

// Engine runs one step on the state in src. Implementations are not shared
// between goroutines.
type Engine interface {
	Run(src Source, env *Env, s *Step) (*Result, error)
}

type Result struct {
	Effects
	Misses   []string // state the engine read that src does not know
	accounts []Account
	slots    []Slot
	created  map[common.Hash][]byte
}

// recorder adapts a Source to geth and keeps every value geth asks for.
type recorder struct {
	src      Source
	codes    map[common.Hash][]byte
	accounts []Account
	slots    []Slot
	misses   []string
}

func (r *recorder) Account(addr common.Address) (*types.StateAccount, error) {
	acc, ok := r.src.Account(addr)
	if !ok {
		r.misses = append(r.misses, "account "+addr.Hex())
	}
	r.accounts = append(r.accounts, acc)
	if acc.absent() {
		return nil, nil
	}
	hash := acc.CodeHash
	if hash == (common.Hash{}) {
		hash = types.EmptyCodeHash
	}
	return &types.StateAccount{Nonce: acc.Nonce, Balance: acc.Balance.Clone(), Root: types.EmptyRootHash, CodeHash: hash[:]}, nil
}

func (r *recorder) Storage(addr common.Address, key common.Hash) (common.Hash, error) {
	id := SlotID{addr, key}
	value, ok := r.src.Slot(id)
	if !ok {
		r.misses = append(r.misses, fmt.Sprintf("slot %s[%s]", addr, key))
	}
	r.slots = append(r.slots, Slot{id, value})
	return value, nil
}

func (r *recorder) Has(_ common.Address, h common.Hash) bool     { _, ok := r.codes[h]; return ok }
func (r *recorder) Code(_ common.Address, h common.Hash) []byte  { return r.codes[h] }
func (r *recorder) CodeSize(_ common.Address, h common.Hash) int { return len(r.codes[h]) }

type jumps map[common.Hash]vm.BitVec

func (j jumps) Load(h common.Hash) (vm.BitVec, bool) { v, ok := j[h]; return v, ok }
func (j jumps) Store(h common.Hash, v vm.BitVec)     { j[h] = v }

type Geth struct {
	codes  map[common.Hash][]byte
	db     state.Database
	jumps  jumps
	tracer *tracing.Hooks
}

func newGeth(codes map[common.Hash][]byte) *Geth {
	return &Geth{codes: codes, db: state.NewDatabaseForTesting(), jumps: make(jumps)}
}

func checkFork(env *Env) error {
	n := new(big.Int).SetUint64(env.Number)
	rules := params.MainnetChainConfig.Rules(n, true, env.Timestamp)
	if !rules.IsOsaka || rules.IsAmsterdam || !params.MainnetChainConfig.IsBPO2(n, env.Timestamp) {
		return fmt.Errorf("block %d is outside Osaka/BPO2", env.Number)
	}
	return nil
}

func blockContext(env *Env, hash func(uint64) common.Hash) vm.BlockContext {
	return vm.BlockContext{
		CanTransfer: core.CanTransfer, Transfer: core.Transfer, GetHash: hash,
		Coinbase: env.Coinbase, GasLimit: env.GasLimit, BlockNumber: new(big.Int).SetUint64(env.Number),
		Time: env.Timestamp, Difficulty: new(big.Int), BaseFee: env.BaseFee.ToBig(), Random: &env.Random,
		BlobBaseFee: eip4844.CalcBlobFee(params.MainnetChainConfig, &types.Header{Time: env.Timestamp, ExcessBlobGas: &env.ExcessBlob}),
	}
}

func gethMessage(tx *Tx) *core.Message {
	m := &core.Message{
		To: tx.To.Addr, From: tx.From, Nonce: tx.Nonce, Value: &tx.Value.Int, GasLimit: tx.Gas,
		GasPrice: &tx.GasPrice.Int, GasFeeCap: &tx.GasPrice.Int, GasTipCap: &tx.GasPrice.Int, Data: tx.Input,
	}
	if tx.Type >= types.DynamicFeeTxType {
		m.GasFeeCap, m.GasTipCap = &tx.FeeCap.Int, &tx.TipCap.Int
	}
	for _, a := range tx.Access {
		m.AccessList = append(m.AccessList, types.AccessTuple{Address: a.Address, StorageKeys: a.StorageKeys})
	}
	if tx.Type == types.BlobTxType {
		m.BlobGasFeeCap, m.BlobHashes = &tx.BlobCap.Int, tx.Blobs
	}
	if tx.Type == types.SetCodeTxType {
		m.SetCodeAuthorizations = make([]types.SetCodeAuthorization, 0, len(tx.Auths))
		for _, a := range tx.Auths {
			m.SetCodeAuthorizations = append(m.SetCodeAuthorizations, types.SetCodeAuthorization{
				ChainID: a.ChainID.Int, Address: a.Address, Nonce: a.Nonce, V: a.YParity, R: a.R.Int, S: a.S.Int,
			})
		}
	}
	return m
}

// gethStep runs a step on any StateDB and returns the parts the state does not hold.
func gethStep(evm *vm.EVM, db *state.StateDB, env *Env, s *Step) (*Effects, error) {
	out := &Effects{Status: true}
	switch s.Kind {
	case kindOpen:
		core.ProcessBeaconBlockRoot(env.BeaconRoot, evm, nil)
		core.ProcessParentBlockHash(env.ParentHash, evm, nil)
	case kindTx:
		if s.Tx.Type > types.SetCodeTxType {
			return nil, fmt.Errorf("transaction type %d is not supported", s.Tx.Type)
		}
		key := common.BigToHash(new(big.Int).SetUint64(env.Number<<20 | s.Index))
		db.SetTxContext(key, int(s.Index), uint32(s.Index+1))
		res, err := core.ApplyMessage(evm, gethMessage(s.Tx), core.NewGasPool(env.GasLimit))
		if err != nil {
			return nil, err
		}
		out.Status, out.Gas = !res.Failed(), res.UsedGas
		// Engines disagree on what a creation returns; its code is in the account.
		if s.Tx.To.Addr != nil {
			out.Output = res.ReturnData
		}
		for _, l := range db.GetLogs(key, env.Number, common.Hash{}, env.Timestamp) {
			out.Logs = append(out.Logs, Log{l.Address, l.Topics, l.Data})
		}
		db.Finalise(evm.GetRules())
	case kindClose:
		var list types.Withdrawals
		for _, w := range env.Withdraws {
			list = append(list, &types.Withdrawal{Address: w.Address, Amount: w.Gwei})
		}
		core.ProcessWithdrawals(list, evm, 0, nil)
		var requests [][]byte
		if err := core.ProcessWithdrawalQueue(&requests, evm.GetRules(), evm, 0, nil); err != nil {
			return nil, err
		}
		if err := core.ProcessConsolidationQueue(&requests, evm.GetRules(), evm, 0, nil); err != nil {
			return nil, err
		}
		out.Output = slices.Concat(requests...)
		db.Finalise(evm.GetRules())
	}
	return out, db.Error()
}

func gethAccount(db *state.StateDB, addr common.Address) Account {
	return Account{addr, db.GetNonce(addr), Word{*db.GetBalance(addr)}, codeHash(db.GetCodeHash(addr))}
}

func (g *Geth) Run(src Source, env *Env, s *Step) (*Result, error) {
	r := &recorder{src: src, codes: g.codes}
	db, err := state.NewWithReader(types.EmptyRootHash, g.db, r)
	if err != nil {
		return nil, err
	}
	hash := func(n uint64) common.Hash {
		h, ok := src.BlockHash(n)
		if !ok {
			r.misses = append(r.misses, fmt.Sprintf("block hash %d", n))
		}
		return h
	}
	evm := vm.NewEVM(blockContext(env, hash), db, params.MainnetChainConfig, vm.Config{Tracer: g.tracer})
	defer evm.Release()
	evm.SetJumpDestCache(g.jumps)
	eff, err := gethStep(evm, db, env, s)
	if err != nil {
		return nil, err
	}
	// geth reads every account and slot before it writes it, so the values it
	// read are a superset of the values it changed.
	res := &Result{Effects: *eff, Misses: r.misses, accounts: unique(r.accounts, byAccount), slots: unique(r.slots, bySlot)}
	for _, pre := range res.accounts {
		post := gethAccount(db, pre.Addr)
		if post.same(pre) {
			continue
		}
		res.Accounts = append(res.Accounts, post)
		if post.CodeHash != pre.CodeHash && post.CodeHash != (common.Hash{}) {
			if res.created == nil {
				res.created = make(map[common.Hash][]byte)
			}
			res.created[post.CodeHash] = db.GetCode(pre.Addr)
		}
	}
	for _, pre := range res.slots {
		if post := db.GetState(pre.Addr, pre.Key); post != pre.Value {
			res.Slots = append(res.Slots, Slot{pre.SlotID, post})
		}
	}
	return res, db.Error()
}

func unique[T any](list []T, order func(T, T) int) []T {
	slices.SortFunc(list, order)
	return slices.Clip(slices.CompactFunc(list, func(a, b T) bool { return order(a, b) == 0 }))
}
