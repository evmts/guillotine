package main

import (
	"fmt"

	"github.com/Giulio2002/gevm/host"
	"github.com/Giulio2002/gevm/spec"
	gstate "github.com/Giulio2002/gevm/state"
	gtypes "github.com/Giulio2002/gevm/types"
	"github.com/Giulio2002/gevm/vm"
	"github.com/holiman/uint256"
)

var gevmForks = map[string]spec.ForkID{
	"FRONTIER": spec.Frontier, "HOMESTEAD": spec.Homestead, "DAO": spec.DaoFork, "TANGERINE": spec.Tangerine,
	"SPURIOUS_DRAGON": spec.SpuriousDragon, "BYZANTIUM": spec.Byzantium, "CONSTANTINOPLE": spec.Constantinople,
	"PETERSBURG": spec.Petersburg, "ISTANBUL": spec.Istanbul, "MUIR_GLACIER": spec.MuirGlacier, "BERLIN": spec.Berlin,
	"LONDON": spec.London, "ARROW_GLACIER": spec.ArrowGlacier, "GRAY_GLACIER": spec.GrayGlacier, "PARIS": spec.Merge,
	"SHANGHAI": spec.Shanghai, "CANCUN": spec.Cancun, "PRAGUE": spec.Prague, "OSAKA": spec.Osaka,
}

// gevmDB serves the workload's pre-state.
type gevmDB struct {
	info  map[gtypes.Address]gstate.AccountInfo
	slots map[gtypes.Address]map[word]word
	code  map[gtypes.B256][]byte
}

func newGevmDB(in *input) *gevmDB {
	db := &gevmDB{map[gtypes.Address]gstate.AccountInfo{}, map[gtypes.Address]map[word]word{}, map[gtypes.B256][]byte{}}
	for i := range in.accounts {
		a := &in.accounts[i]
		h := gtypes.KeccakEmpty
		if len(a.code) > 0 {
			h = gtypes.Keccak256(a.code)
			db.code[h] = a.code
		}
		addr := gtypes.Address(a.addr)
		db.info[addr] = gstate.AccountInfo{Balance: a.balance, Nonce: a.nonce, CodeHash: h, Code: a.code}
		m := map[word]word{}
		for _, kv := range a.storage {
			m[kv[0]] = kv[1]
		}
		db.slots[addr] = m
	}
	return db
}

func (d *gevmDB) Basic(a gtypes.Address) (gstate.AccountInfo, bool, error) {
	i, ok := d.info[a]
	return i, ok, nil
}
func (d *gevmDB) CodeByHash(h gtypes.B256) (gtypes.Bytes, error) { return d.code[h], nil }
func (d *gevmDB) Code(a gtypes.Address) (gtypes.Bytes, error)    { return d.info[a].Code, nil }
func (d *gevmDB) Storage(a gtypes.Address, k word) (word, error) { return d.slots[a][k], nil }
func (d *gevmDB) HasStorage(a gtypes.Address) (bool, error)      { return len(d.slots[a]) > 0, nil }
func (d *gevmDB) BlockHash(uint64) (gtypes.B256, error)          { return gtypes.B256{}, nil }

func runGevm(in *input, e engine, s *sink) (*outcome, error) {
	fork, ok := gevmForks[canonicalFork(e.forkFor(in))]
	if !ok {
		return nil, fmt.Errorf("unsupported hardfork %q", e.forkFor(in))
	}
	db := newGevmDB(in)
	rand := in.prevrandao
	env := e.environment()
	evm := host.NewEvm(db, fork, host.BlockEnv{
		Beneficiary: gtypes.Address(in.coinbase), GasLimit: *uint256.NewInt(in.blockGasLimit), BaseFee: in.basefee,
		Number: *uint256.NewInt(in.number), Timestamp: *uint256.NewInt(in.timestamp), Prevrandao: &rand,
		BlobGasPrice: *uint256.NewInt(env.blobBaseFee),
	}, host.CfgEnv{ChainId: in.chainID})
	if s != nil {
		evm.Set(vm.NewTracingRunner(&vm.Hooks{OnOpcode: func(pc uint64, op byte, gas, _ uint64, scope vm.OpContext, _ []byte, depth int, _ error) {
			if e.fault != nil {
				e.fault.onStep(s.steps, scope.StackData(), scope.MemoryData())
			}
			if depth != s.depth {
				s.enter(depth, scope.ContractAddr())
			}
			s.step(pc, op, gas, depth, scope.StackData())
		}}, fork))
	}
	res := evm.Transact(&host.Transaction{
		Kind: host.TxKindCall, TxType: host.TxTypeLegacy, Caller: gtypes.Address(in.caller), To: gtypes.Address(in.to),
		Value: in.value, Input: in.data, GasLimit: in.gasLimit, GasPrice: in.gasPrice, Nonce: in.nonce,
	})
	out := &outcome{hasState: true, gas: res.GasUsed, output: res.Output, touched: map[addr20]map[key32]struct{}{}}
	switch {
	case res.ValidationError:
		out.status, out.detail, out.gas = "rejected", fmt.Sprint(res.Reason), 0
	case res.IsSuccess():
		out.status = "success"
	case res.IsRevert():
		out.status = "revert"
	default:
		out.status, out.detail = "halt", fmt.Sprint(res.Reason)
	}
	for i := range res.Logs {
		l := &res.Logs[i]
		le := logEntry{addr: addr20(l.Address), data: l.Data}
		for _, t := range l.TopicSlice() {
			le.topics = append(le.topics, key32(t))
		}
		out.logs = append(out.logs, le)
	}
	// Logs and output are copies, so the journal may be committed and taken. The Evm is
	// not returned to its pool: post-state is read from the journal's own accounts.
	evm.Journal.CommitTx()
	post := evm.Journal.Finalize()
	for a, acc := range post {
		m := touch(out.touched, addr20(a))
		for k := range acc.Storage {
			m[k.Bytes32()] = struct{}{}
		}
	}
	if s != nil {
		out.steps = s.steps
	}
	out.account = func(a addr20) acct {
		info, _ := db.info[gtypes.Address(a)]
		if acc := post[gtypes.Address(a)]; acc != nil {
			info = acc.Info
			if acc.IsSelfdestructed() {
				info = gstate.AccountInfo{}
			}
		}
		if info.CodeHash.IsZero() {
			info.CodeHash = gtypes.KeccakEmpty
		}
		return acct{info.Balance.Hex(), info.Nonce, hexBytes(info.CodeHash[:])}
	}
	out.slot = func(a addr20, k key32) key32 {
		var kw word
		kw.SetBytes(k[:])
		acc := post[gtypes.Address(a)]
		if acc != nil && acc.IsSelfdestructed() {
			return key32{}
		}
		if acc != nil {
			if sl := acc.Storage[kw]; sl != nil {
				return sl.PresentValue.Bytes32()
			}
		}
		v := db.slots[gtypes.Address(a)][kw]
		return v.Bytes32()
	}
	return out, nil
}
