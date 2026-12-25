package main

import (
	"fmt"
	"slices"

	"github.com/Giulio2002/gevm/host"
	"github.com/Giulio2002/gevm/spec"
	"github.com/Giulio2002/gevm/state"
	"github.com/Giulio2002/gevm/types"
	"github.com/Giulio2002/gevm/vm"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/params"
	"github.com/holiman/uint256"
)

// Gevm is the first independent engine under the referee. It shares no EVM
// code with geth and learns about a step only through Source.
type Gevm struct {
	codes map[common.Hash][]byte
	jumps map[types.B256][]byte
}

func newGevm(codes map[common.Hash][]byte) *Gevm {
	return &Gevm{codes: codes, jumps: make(map[types.B256][]byte)}
}

type gevmDB struct {
	src    Source
	codes  map[common.Hash][]byte
	misses []string
}

func (d *gevmDB) Basic(addr types.Address) (state.AccountInfo, bool, error) {
	acc, ok := d.src.Account(common.Address(addr))
	if !ok {
		d.misses = append(d.misses, "account "+common.Address(addr).Hex())
	}
	if acc.absent() {
		return state.AccountInfo{}, false, nil
	}
	info := state.AccountInfo{Balance: acc.Balance.Int, Nonce: acc.Nonce, CodeHash: types.KeccakEmpty}
	if acc.CodeHash != (common.Hash{}) {
		info.CodeHash, info.Code = types.B256(acc.CodeHash), d.codes[acc.CodeHash]
	}
	return info, true, nil
}

func (d *gevmDB) CodeByHash(h types.B256) (types.Bytes, error) { return d.codes[common.Hash(h)], nil }

func (d *gevmDB) Code(addr types.Address) (types.Bytes, error) {
	acc, _ := d.src.Account(common.Address(addr))
	return d.codes[acc.CodeHash], nil
}

func (d *gevmDB) Storage(addr types.Address, key uint256.Int) (uint256.Int, error) {
	id := SlotID{common.Address(addr), key.Bytes32()}
	value, ok := d.src.Slot(id)
	if !ok {
		d.misses = append(d.misses, fmt.Sprintf("slot %s[%s]", id.Addr, id.Key))
	}
	return wordOf(value).Int, nil
}

// Only an account with no code and no nonce but live storage would need this;
// none can exist after EIP-161.
func (d *gevmDB) HasStorage(types.Address) (bool, error) { return false, nil }

func (d *gevmDB) BlockHash(n uint64) (types.B256, error) {
	h, ok := d.src.BlockHash(n)
	if !ok {
		d.misses = append(d.misses, fmt.Sprintf("block hash %d", n))
	}
	return types.B256(h), nil
}

func gevmTx(tx *Tx) *host.Transaction {
	out := &host.Transaction{
		Kind: host.TxKindCreate, TxType: host.TxType(tx.Type), Caller: types.Address(tx.From), Nonce: tx.Nonce,
		Value: tx.Value.Int, Input: types.Bytes(tx.Input), GasLimit: tx.Gas, GasPrice: tx.GasPrice.Int,
		MaxFeePerGas: tx.FeeCap.Int, MaxPriorityFeePerGas: tx.TipCap.Int, MaxFeePerBlobGas: tx.BlobCap.Int,
	}
	if tx.To.Addr != nil {
		out.Kind, out.To = host.TxKindCall, types.Address(*tx.To.Addr)
	}
	for _, a := range tx.Access {
		item := host.AccessListItem{Address: types.Address(a.Address)}
		for _, key := range a.StorageKeys {
			item.StorageKeys = append(item.StorageKeys, wordOf(key).Int)
		}
		out.AccessList = append(out.AccessList, item)
	}
	for _, h := range tx.Blobs {
		out.BlobHashes = append(out.BlobHashes, wordOf(h).Int)
	}
	for _, a := range tx.Auths {
		out.AuthorizationList = append(out.AuthorizationList, host.Authorization{
			ChainId: a.ChainID.Int, Address: types.Address(a.Address), Nonce: a.Nonce,
			YParity: a.YParity, R: a.R.Bytes32(), S: a.S.Bytes32(),
		})
	}
	return out
}

func (g *Gevm) Run(src Source, env *Env, s *Step) (*Result, error) {
	db := &gevmDB{src: src, codes: g.codes}
	random := wordOf(env.Random).Int
	schedule := params.MainnetChainConfig.BlobScheduleConfig.BPO2
	block := host.BlockEnv{
		Number: *uint256.NewInt(env.Number), Timestamp: *uint256.NewInt(env.Timestamp),
		Beneficiary: types.Address(env.Coinbase), GasLimit: *uint256.NewInt(env.GasLimit),
		BaseFee: env.BaseFee.Int, Prevrandao: &random,
		BlobGasPrice: *uint256.NewInt(spec.FakeExponential(spec.MinBlobGasPrice, env.ExcessBlob, schedule.UpdateFraction)),
	}
	evm := host.NewEvm(db, spec.Osaka, block, host.CfgEnv{ChainId: *uint256.NewInt(1)})
	defer evm.ReleaseEvm()
	evm.JumpTableCache = g.jumps
	res := &Result{Effects: Effects{Status: true}}
	system := func(target common.Address, input []byte, checked bool) error {
		out, err := gevmSystemCall(evm, target, input)
		if err != nil {
			return err
		}
		if checked && !out.Result.IsOk() {
			return fmt.Errorf("system call %s: %s", target, out.Result)
		}
		if checked && len(out.Output) > 0 {
			kind := byte(0x01)
			if target == params.ConsolidationQueueAddress {
				kind = 0x02
			}
			res.Output = append(append(res.Output, kind), out.Output...)
		}
		return nil
	}
	switch s.Kind {
	case kindOpen:
		if err := system(params.BeaconRootsAddress, env.BeaconRoot[:], false); err != nil {
			return nil, err
		}
		if err := system(params.HistoryStorageAddress, env.ParentHash[:], false); err != nil {
			return nil, err
		}
	case kindTx:
		out := evm.Transact(gevmTx(s.Tx))
		if out.ValidationError || out.Reason == vm.InstructionResultFatalExternalError {
			return nil, fmt.Errorf("transaction rejected: %s", out.Reason)
		}
		res.Status, res.Gas = out.IsSuccess(), out.GasUsed
		if s.Tx.To.Addr != nil {
			res.Output = slices.Clone(out.Output)
		}
		for i := range out.Logs {
			l := Log{Addr: common.Address(out.Logs[i].Address), Data: slices.Clone(out.Logs[i].Data)}
			for _, topic := range out.Logs[i].TopicSlice() {
				l.Topics = append(l.Topics, common.Hash(topic))
			}
			res.Logs = append(res.Logs, l)
		}
		evm.Journal.CommitTx()
	case kindClose:
		for _, w := range env.Withdraws {
			var wei uint256.Int
			wei.Mul(uint256.NewInt(w.Gwei), uint256.NewInt(params.GWei))
			if err := evm.Journal.BalanceIncr(types.Address(w.Address), wei); err != nil {
				return nil, err
			}
		}
		evm.Journal.CommitTx()
		if err := system(params.WithdrawalQueueAddress, nil, true); err != nil {
			return nil, err
		}
		if err := system(params.ConsolidationQueueAddress, nil, true); err != nil {
			return nil, err
		}
	}
	res.Misses = db.misses
	for addr, acc := range evm.Journal.State {
		post := Account{common.Address(addr), acc.Info.Nonce, Word{acc.Info.Balance}, codeHash(common.Hash(acc.Info.CodeHash))}
		if acc.IsSelfdestructed() {
			post = Account{Addr: post.Addr}
		}
		pre, _ := src.Account(post.Addr)
		if !post.same(pre) {
			res.Accounts = append(res.Accounts, post)
		}
		for key, slot := range acc.Storage {
			id, value := SlotID{post.Addr, key.Bytes32()}, common.Hash(slot.PresentValue.Bytes32())
			if acc.IsSelfdestructed() {
				value = common.Hash{}
			}
			if old, _ := src.Slot(id); old != value {
				res.Slots = append(res.Slots, Slot{id, value})
			}
		}
	}
	slices.SortFunc(res.Accounts, byAccount)
	slices.SortFunc(res.Slots, bySlot)
	return res, nil
}

// gevmSystemCall runs a protocol call with the 30M gas budget of EIP-4788.
func gevmSystemCall(evm *host.Evm, target common.Address, input []byte) (*vm.InterpreterResult, error) {
	caller, to := types.Address(params.SystemAddress), types.Address(target)
	memory := vm.AcquireMemory()
	defer vm.ReleaseMemory(memory)
	h := host.NewHandler(host.NewEvmHost(evm.Journal, &evm.Block, host.TxEnv{Caller: caller}, &evm.Cfg), memory)
	h.JumpTableCache, h.Runner = evm.JumpTableCache, vm.DefaultRunner{}
	frame := vm.NewFrameInputCall(vm.CallInputs{
		Input: input, GasLimit: 30_000_000, BytecodeAddress: to, TargetAddress: to, Caller: caller,
		Value: vm.NewCallValueTransfer(uint256.Int{}), Scheme: vm.CallSchemeCall,
	})
	out := h.ExecuteFrame(&frame, 0, memory).Call.Result
	out.Output = slices.Clone(out.Output)
	evm.Journal.CommitTx()
	return &out, nil
}
