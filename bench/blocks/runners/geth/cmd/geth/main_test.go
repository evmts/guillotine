package main

import (
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/params"
	"github.com/holiman/uint256"

	"guillotine-blocks-go/internal/replay"
)

const testBlockNumber = 26_498_000

func newTestEngine(t *testing.T, bundle *replay.Bundle, seeds replay.Seeds) *engine {
	t.Helper()
	build, err := prepare(bundle)
	if err != nil {
		t.Fatal(err)
	}
	built, err := build(seeds, true)
	if err != nil {
		t.Fatal(err)
	}
	return built.(*engine)
}

func TestAbsentReadDoesNotPreventSeeding(t *testing.T) {
	addr := common.HexToAddress("0x1001")
	e := newTestEngine(t, &replay.Bundle{Codes: []hexutil.Bytes{{}}}, replay.Seeds{})
	if e.state.Exist(addr) {
		t.Fatal("unseeded account exists")
	}
	if e.HasSeenAccount(addr) {
		t.Fatal("absent read marked the account as seen")
	}
	e.SeedAccount(&replay.Account{Address: addr, Balance: replay.Word{Int: *uint256.NewInt(7)}})
	if !e.HasSeenAccount(addr) {
		t.Fatal("seeded account is not seen")
	}
	if got := e.state.GetBalance(addr).Uint64(); got != 7 {
		t.Fatalf("balance = %d, want 7", got)
	}
}

func TestBlockHashRequiresBundleEntry(t *testing.T) {
	contract := common.HexToAddress("0x1002")
	for _, test := range []struct {
		name    string
		hashes  map[uint64]common.Hash
		wantErr bool
	}{
		{"missing", map[uint64]common.Hash{}, true},
		{"present", map[uint64]common.Hash{testBlockNumber - 2: {1}}, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			bundle := &replay.Bundle{
				// PUSH1 2, NUMBER, SUB, BLOCKHASH, STOP
				Codes:  []hexutil.Bytes{{}, {0x60, 0x02, 0x43, 0x03, 0x40, 0x00}},
				Hashes: test.hashes,
				Blocks: []replay.Block{{
					Number:    testBlockNumber,
					Timestamp: *params.MainnetChainConfig.BPO2Time,
					GasLimit:  30_000_000,
					Transactions: []replay.Transaction{{
						From: common.HexToAddress("0x1003"),
						To:   replay.Destination{Address: &contract},
						Gas:  100_000,
					}},
				}},
			}
			seeds := replay.Seeds{Accounts: []*replay.Account{{Address: contract, CodeID: 1}}}
			e := newTestEngine(t, bundle, seeds)
			if err := e.StartBlock(0); err != nil {
				t.Fatal(err)
			}
			ok, _, err := e.Transact(0)
			if test.wantErr {
				if err == nil || !strings.Contains(err.Error(), "missing block hash 26497998") {
					t.Fatalf("error = %v, want missing block hash", err)
				}
			} else if err != nil || !ok {
				t.Fatalf("success = %t, error = %v", ok, err)
			}
		})
	}
}
