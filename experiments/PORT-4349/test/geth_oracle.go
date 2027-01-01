//go:build ignore

// geth_oracle runs single frames on go-ethereum and prints one result per line.
// Input lines: CODE_HEX INPUT_HEX GAS ("-" is empty). Output: STATUS GAS_LEFT OUTPUT_HEX,
// with STATUS 1 success, 2 revert, 3 any other halt. Build it with the go.mod
// that bench/compare/runners/go-evms already pins.
package main

import (
	"bufio"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"os"
	"strings"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/params"
	"github.com/ethereum/go-ethereum/triedb"
	"github.com/holiman/uint256"
)

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	zero, z := uint64(0), big.NewInt(0)
	cfg := &params.ChainConfig{ChainID: big.NewInt(1), HomesteadBlock: z, EIP150Block: z, EIP155Block: z, EIP158Block: z,
		ByzantiumBlock: z, ConstantinopleBlock: z, PetersburgBlock: z, IstanbulBlock: z, MuirGlacierBlock: z, BerlinBlock: z,
		LondonBlock: z, ArrowGlacierBlock: z, GrayGlacierBlock: z, TerminalTotalDifficulty: z,
		ShanghaiTime: &zero, CancunTime: &zero, PragueTime: &zero, OsakaTime: &zero}
	db, err := state.New(common.Hash{}, state.NewDatabase(triedb.NewDatabase(rawdb.NewMemoryDatabase(), nil), nil))
	must(err)
	random := common.Hash{}
	block := vm.BlockContext{
		CanTransfer: func(vm.StateDB, common.Address, *uint256.Int) bool { return true },
		Transfer:    func(vm.StateDB, common.Address, common.Address, *uint256.Int, *params.Rules) {},
		GetHash:     func(uint64) common.Hash { return common.Hash{} },
		GasLimit:    1 << 24, BlockNumber: z, Difficulty: z, BaseFee: z, BlobBaseFee: z, Random: &random,
	}
	at := common.HexToAddress("0x00000000000000000000000000000000000c0de5")
	db.CreateAccount(at)
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 1<<26)
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	for in.Scan() {
		f := strings.Fields(in.Text())
		code, err := hex.DecodeString(strings.TrimPrefix(f[0], "-"))
		must(err)
		input, err := hex.DecodeString(strings.TrimPrefix(f[1], "-"))
		must(err)
		var gas uint64
		_, err = fmt.Sscan(f[2], &gas)
		must(err)
		db.SetCode(at, code, tracing.CodeChangeUnspecified)
		snapshot := db.Snapshot()
		evm := vm.NewEVM(block, db, cfg, vm.Config{})
		evm.SetTxContext(vm.TxContext{GasPrice: new(uint256.Int)})
		ret, budget, err := evm.Call(common.Address{}, at, input, vm.NewGasBudget(gas, 0), new(uint256.Int))
		db.RevertToSnapshot(snapshot) // also clears transient storage between lines
		status, left := 1, budget.ExecutionGas
		if errors.Is(err, vm.ErrExecutionReverted) {
			status = 2
		} else if err != nil {
			status, left, ret = 3, 0, nil
		}
		fmt.Fprintf(out, "%d %d %s\n", status, left, "0x"+hex.EncodeToString(ret))
	}
	must(in.Err())
}
