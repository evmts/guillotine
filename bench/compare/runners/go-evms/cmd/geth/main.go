package main

import (
	"flag"
	"fmt"
	"math/big"
	"time"

	gethcommon "github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/rawdb"
	gethstate "github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"
	"github.com/ethereum/go-ethereum/triedb"
	"github.com/holiman/uint256"

	"guillotine-compare-go/common"
)

func gethChainConfig(fork string, chainID *big.Int) (*params.ChainConfig, bool) {
	zero := uint64(0)
	order := map[string]int{
		"FRONTIER": 0, "HOMESTEAD": 1, "DAO": 2, "TANGERINE_WHISTLE": 3, "TANGERINE": 3,
		"SPURIOUS_DRAGON": 4, "BYZANTIUM": 5, "CONSTANTINOPLE": 6, "PETERSBURG": 7,
		"ISTANBUL": 8, "MUIR_GLACIER": 9, "BERLIN": 10, "LONDON": 11,
		"ARROW_GLACIER": 12, "GRAY_GLACIER": 13, "MERGE": 14, "PARIS": 14,
		"SHANGHAI": 15, "CANCUN": 16, "PRAGUE": 17, "OSAKA": 18,
		"AMSTERDAM": 19, "GLAMSTERDAM": 19, "BOGOTA": 20, "HEGOTA": 20,
	}
	lvl, ok := order[fork]
	if !ok {
		return nil, false
	}
	cfg := &params.ChainConfig{ChainID: chainID}
	if lvl >= 1 { cfg.HomesteadBlock = big.NewInt(0) }
	if lvl >= 2 { cfg.DAOForkBlock = big.NewInt(0); cfg.DAOForkSupport = true }
	if lvl >= 3 { cfg.EIP150Block = big.NewInt(0) }
	if lvl >= 4 { cfg.EIP155Block = big.NewInt(0); cfg.EIP158Block = big.NewInt(0) }
	if lvl >= 5 { cfg.ByzantiumBlock = big.NewInt(0) }
	if lvl >= 6 { cfg.ConstantinopleBlock = big.NewInt(0) }
	if lvl >= 7 { cfg.PetersburgBlock = big.NewInt(0) }
	if lvl >= 8 { cfg.IstanbulBlock = big.NewInt(0) }
	if lvl >= 9 { cfg.MuirGlacierBlock = big.NewInt(0) }
	if lvl >= 10 { cfg.BerlinBlock = big.NewInt(0) }
	if lvl >= 11 { cfg.LondonBlock = big.NewInt(0) }
	if lvl >= 12 { cfg.ArrowGlacierBlock = big.NewInt(0) }
	if lvl >= 13 { cfg.GrayGlacierBlock = big.NewInt(0) }
	if lvl >= 14 { cfg.TerminalTotalDifficulty = big.NewInt(0) }
	if lvl >= 15 { cfg.ShanghaiTime = &zero }
	if lvl >= 16 { cfg.CancunTime = &zero }
	if lvl >= 17 { cfg.PragueTime = &zero }
	if lvl >= 18 { cfg.OsakaTime = &zero }
	if lvl >= 19 { cfg.AmsterdamTime = &zero }
	if lvl >= 20 { cfg.BogotaTime = &zero }
	return cfg, true
}

func buildGethState(w *common.JsonWorkload, chainCfg *params.ChainConfig) *gethstate.StateDB {
	memdb := rawdb.NewMemoryDatabase()
	tdb := triedb.NewDatabase(memdb, nil)
	sdb := gethstate.NewDatabase(tdb, nil)
	st, err := gethstate.New(gethcommon.Hash{}, sdb)
	if err != nil {
		panic(err)
	}
	for _, acc := range w.Accounts {
		addr := gethcommon.HexToAddress(acc.Address)
		st.CreateAccount(addr)
		bal := common.ParseHexU256(acc.Balance)
		st.SetBalance(addr, &bal, tracing.BalanceChangeUnspecified)
		st.SetNonce(addr, acc.Nonce, tracing.NonceChangeUnspecified)
		code := common.ParseHexBytes(acc.Code)
		if len(code) > 0 {
			st.SetCode(addr, code, tracing.CodeChangeUnspecified)
		}
		for _, kv := range acc.Storage {
			st.SetState(addr, gethcommon.HexToHash(kv[0]), gethcommon.HexToHash(kv[1]))
		}
	}
	isMerge := chainCfg.TerminalTotalDifficulty != nil
	rules := chainCfg.Rules(big.NewInt(0), isMerge, 0)
	root, err := st.Commit(rules, 0)
	if err != nil {
		panic(err)
	}
	fresh, err := gethstate.New(root, sdb)
	if err != nil {
		panic(err)
	}
	return fresh
}

func main() {
	workloadPath := flag.String("workload", "", "path to canonical workload JSON")
	_ = flag.String("engine", "geth", "engine")
	mode := flag.String("mode", "warm", "mode: warm or cold")
	warmup := flag.Int("warmup", 20, "warmup iterations")
	minSamples := flag.Int("min-samples", 15, "min samples")
	maxSamples := flag.Int("max-samples", 200, "max samples")
	targetMs := flag.Int64("target-ms", 1500, "target measurement ms")
	flag.Parse()

	w := common.LoadWorkload(*workloadPath)
	chainCfg, ok := gethChainConfig(w.Hardfork, common.ParseHexBig(w.Block.ChainID))
	if !ok {
		fmt.Printf("{\"engine\":\"geth\",\"workload\":\"%s\",\"mode\":\"%s\",\"status\":\"unsupported_hardfork\",\"hardfork\":\"%s\",\"success\":false,\"gas_used\":0,\"reason\":\"unsupported hardfork\"}\n", w.Name, *mode, w.Hardfork)
		return
	}
	prev := gethcommon.HexToHash(w.Block.Prevrandao)
	var randPtr *gethcommon.Hash
	if chainCfg.TerminalTotalDifficulty != nil {
		randPtr = &prev
	}
	blockCtx := vm.BlockContext{
		CanTransfer: core.CanTransfer,
		Transfer:    core.Transfer,
		GetHash:     func(u uint64) gethcommon.Hash { return crypto.Keccak256Hash([]byte(fmt.Sprintf("%d", u))) },
		Coinbase:    gethcommon.HexToAddress(w.Block.Coinbase),
		GasLimit:    common.ParseHexU64(w.Block.GasLimit),
		BlockNumber: common.ParseHexBig(w.Block.Number),
		Time:        common.ParseHexU64(w.Block.Timestamp),
		Difficulty:  big.NewInt(0),
		BaseFee:     common.ParseHexBig(w.Block.Basefee),
		BlobBaseFee: big.NewInt(1),
		Random:      randPtr,
	}
	to := gethcommon.HexToAddress(w.Tx.To)
	val := common.ParseHexU256(w.Tx.Value)
	gp := common.ParseHexU256(w.Tx.GasPrice)
	gpCopy := gp
	tip := uint256.NewInt(0)
	msg := &core.Message{
		To:        &to,
		From:      gethcommon.HexToAddress(w.Tx.Caller),
		Nonce:     w.Tx.Nonce,
		Value:     &val,
		GasLimit:  common.ParseHexU64(w.Tx.GasLimit),
		GasPrice:  &gp,
		GasFeeCap: &gpCopy,
		GasTipCap: tip,
		Data:      common.ParseHexBytes(w.Tx.Input),
	}

	baseState := buildGethState(w, chainCfg)
	isCold := *mode == "cold"
	isInit := *mode == "init"

	runOnce := func() (bool, uint64, []byte, int64, string) {
		var st *gethstate.StateDB
		if isCold || isInit {
			st = buildGethState(w, chainCfg)
		} else {
			st = baseState.Copy()
		}
		if isInit {
			start := time.Now()
			evm := vm.NewEVM(blockCtx, st, chainCfg, vm.Config{})
			dt := time.Since(start).Nanoseconds()
			_ = evm
			return true, 0, nil, dt, ""
		}
		gasPool := core.NewGasPool(blockCtx.GasLimit)
		var start time.Time
		if isCold {
			start = time.Now()
		}
		evm := vm.NewEVM(blockCtx, st, chainCfg, vm.Config{})
		if !isCold {
			start = time.Now()
		}
		res, err := core.ApplyMessage(evm, msg, gasPool)
		dt := time.Since(start).Nanoseconds()
		if err != nil {
			return false, 0, nil, dt, err.Error()
		}
		if res.Err != nil {
			return false, res.UsedGas, res.ReturnData, dt, res.Err.Error()
		}
		return true, res.UsedGas, res.ReturnData, dt, ""
	}

	common.MeasureAndEmit("geth", w, *mode, *warmup, *minSamples, *maxSamples, *targetMs, runOnce)
}
