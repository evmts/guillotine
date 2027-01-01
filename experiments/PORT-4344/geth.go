package main

import (
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"
	"github.com/ethereum/go-ethereum/triedb"
	"github.com/holiman/uint256"
)

// Fork names in activation order; PARIS is the first proof-of-stake fork.
var gethForks = []string{"FRONTIER", "HOMESTEAD", "DAO", "TANGERINE", "SPURIOUS_DRAGON", "BYZANTIUM",
	"CONSTANTINOPLE", "PETERSBURG", "ISTANBUL", "MUIR_GLACIER", "BERLIN", "LONDON", "ARROW_GLACIER",
	"GRAY_GLACIER", "PARIS", "SHANGHAI", "CANCUN", "PRAGUE", "OSAKA"}

func canonicalFork(name string) string {
	switch name {
	case "TANGERINE_WHISTLE":
		return "TANGERINE"
	case "MERGE":
		return "PARIS"
	}
	return name
}

func gethConfig(fork string, chainID *big.Int) (*params.ChainConfig, error) {
	level := -1
	for i, f := range gethForks {
		if f == canonicalFork(fork) {
			level = i
		}
	}
	if level < 0 {
		return nil, fmt.Errorf("unsupported hardfork %q", fork)
	}
	c := &params.ChainConfig{ChainID: chainID}
	blocks := []**big.Int{nil, &c.HomesteadBlock, &c.DAOForkBlock, &c.EIP150Block, &c.EIP158Block, &c.ByzantiumBlock,
		&c.ConstantinopleBlock, &c.PetersburgBlock, &c.IstanbulBlock, &c.MuirGlacierBlock, &c.BerlinBlock, &c.LondonBlock,
		&c.ArrowGlacierBlock, &c.GrayGlacierBlock, &c.TerminalTotalDifficulty}
	times := []**uint64{&c.ShanghaiTime, &c.CancunTime, &c.PragueTime, &c.OsakaTime}
	for i := 1; i <= level; i++ {
		if i < len(blocks) {
			*blocks[i] = new(big.Int)
		} else {
			*times[i-len(blocks)] = new(uint64)
		}
	}
	c.EIP155Block, c.DAOForkSupport = c.EIP158Block, level >= 2
	return c, nil
}

func gethState(in *input, rules params.Rules) (*state.StateDB, error) {
	db := state.NewDatabase(triedb.NewDatabase(rawdb.NewMemoryDatabase(), nil), nil)
	st, err := state.New(common.Hash{}, db)
	if err != nil {
		return nil, err
	}
	for i := range in.accounts {
		a := &in.accounts[i]
		addr := common.Address(a.addr)
		st.CreateAccount(addr)
		st.SetBalance(addr, new(uint256.Int).Set(&a.balance), tracing.BalanceChangeUnspecified)
		st.SetNonce(addr, a.nonce, tracing.NonceChangeUnspecified)
		if len(a.code) > 0 {
			st.SetCode(addr, a.code, tracing.CodeChangeUnspecified)
		}
		for _, kv := range a.storage {
			st.SetState(addr, kv[0].Bytes32(), kv[1].Bytes32())
		}
	}
	root, err := st.Commit(rules, 0)
	if err != nil {
		return nil, err
	}
	return state.New(root, db)
}

func runGeth(in *input, e engine, s *sink) (*outcome, error) {
	cfg, err := gethConfig(e.forkFor(in), in.chainID.ToBig())
	if err != nil {
		return nil, err
	}
	merged := cfg.TerminalTotalDifficulty != nil
	rules := cfg.Rules(new(big.Int).SetUint64(in.number), merged, in.timestamp)
	st, err := gethState(in, rules)
	if err != nil {
		return nil, err
	}

	env := e.environment()
	ctx := vm.BlockContext{
		CanTransfer: core.CanTransfer, Transfer: core.Transfer,
		GetHash: func(n uint64) common.Hash {
			if env.hashOfNumber {
				return crypto.Keccak256Hash(fmt.Append(nil, n))
			}
			return common.Hash{}
		},
		Coinbase: common.Address(in.coinbase), GasLimit: in.blockGasLimit,
		BlockNumber: new(big.Int).SetUint64(in.number), Time: in.timestamp,
		Difficulty: new(big.Int), BaseFee: in.basefee.ToBig(),
		BlobBaseFee: new(big.Int).SetUint64(env.blobBaseFee),
	}
	if merged {
		r := common.Hash(in.prevrandao.Bytes32())
		ctx.Random = &r
	}

	out := &outcome{hasState: true, touched: map[addr20]map[key32]struct{}{}}
	hooks := &tracing.Hooks{
		OnBalanceChange: func(a common.Address, _, _ *big.Int, _ tracing.BalanceChangeReason) { touch(out.touched, addr20(a)) },
		OnNonceChange:   func(a common.Address, _, _ uint64) { touch(out.touched, addr20(a)) },
		OnCodeChange: func(a common.Address, _ common.Hash, _ []byte, _ common.Hash, _ []byte) {
			touch(out.touched, addr20(a))
		},
		OnStorageChange: func(a common.Address, k, _, _ common.Hash) { touch(out.touched, addr20(a))[key32(k)] = struct{}{} },
	}
	var db vm.StateDB = state.NewHookedState(st, hooks)
	if e.fault != nil {
		db = &faultyState{StateDB: db, f: e.fault}
	}
	vmCfg := vm.Config{}
	if s != nil {
		vmCfg.Tracer = &tracing.Hooks{OnOpcode: func(pc uint64, op byte, gas, _ uint64, scope tracing.OpContext, _ []byte, depth int, _ error) {
			if e.fault != nil {
				e.fault.onStep(s.steps, scope.StackData(), scope.MemoryData())
			}
			if depth != s.depth {
				s.enter(depth, scope.Address())
			}
			s.step(pc, op, gas, depth, scope.StackData())
		}}
	}

	to, value, price := common.Address(in.to), in.value, in.gasPrice
	res, err := core.ApplyMessage(vm.NewEVM(ctx, db, cfg, vmCfg), &core.Message{
		To: &to, From: common.Address(in.caller), Nonce: in.nonce, Value: &value, GasLimit: in.gasLimit,
		GasPrice: &price, GasFeeCap: &price, GasTipCap: &price, Data: in.data,
	}, core.NewGasPool(in.blockGasLimit))
	switch {
	case err != nil:
		out.status, out.detail, out.gas = "rejected", err.Error(), 0
	case res.Err == nil:
		out.status = "success"
	case errors.Is(res.Err, vm.ErrExecutionReverted):
		out.status = "revert"
	default:
		out.status, out.detail = "halt", res.Err.Error()
	}
	if err == nil {
		out.gas, out.output = res.UsedGas, res.ReturnData
	}
	for _, l := range st.Logs() {
		out.logs = append(out.logs, gethLog(l))
	}
	st.Finalise(rules)
	if e.fault != nil {
		out.root = st.IntermediateRoot(rules).Hex()
	}
	if s != nil {
		out.steps = s.steps
	}
	out.account = func(a addr20) acct {
		h := st.GetCodeHash(common.Address(a))
		if h == (common.Hash{}) {
			h = types.EmptyCodeHash
		}
		return acct{st.GetBalance(common.Address(a)).Hex(), st.GetNonce(common.Address(a)), h.Hex()}
	}
	out.slot = func(a addr20, k key32) key32 {
		return key32(st.GetState(common.Address(a), common.Hash(k)))
	}
	return out, nil
}

func gethLog(l *types.Log) logEntry {
	e := logEntry{addr: addr20(l.Address), data: l.Data}
	for _, t := range l.Topics {
		e.topics = append(e.topics, key32(t))
	}
	return e
}

func opName(op byte) string { return vm.OpCode(op).String() }
