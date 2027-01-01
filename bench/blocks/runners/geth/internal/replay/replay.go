package replay

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/holiman/uint256"
)

const BundlePath = ".cache/mainnet-blocks/26498000-26498099.json"

type Word struct{ uint256.Int }

func (w *Word) UnmarshalJSON(data []byte) error {
	var hex string
	if err := json.Unmarshal(data, &hex); err != nil {
		return err
	}
	if hex == "" {
		w.Clear()
		return nil
	}
	// Storage keys may be padded to 32 bytes in the bundle.
	if len(hex) > 2 && (hex[:2] == "0x" || hex[:2] == "0X") {
		digits := strings.TrimLeft(hex[2:], "0")
		if digits == "" {
			digits = "0"
		}
		hex = "0x" + digits
	}
	return w.SetFromHex(hex)
}

type Destination struct{ *common.Address }

func (d *Destination) UnmarshalJSON(data []byte) error {
	if string(data) == `""` {
		d.Address = nil
		return nil
	}
	return json.Unmarshal(data, &d.Address)
}

type Authorization struct {
	ChainID Word           `json:"chain_id"`
	Address common.Address `json:"address"`
	Nonce   uint64         `json:"nonce"`
	YParity uint8          `json:"y_parity"`
	R       Word           `json:"r"`
	S       Word           `json:"s"`
}

type Access struct {
	Address     common.Address `json:"address"`
	StorageKeys []common.Hash  `json:"storage_keys"`
}

type Transaction struct {
	Type                 uint8           `json:"type"`
	From                 common.Address  `json:"from"`
	To                   Destination     `json:"to"`
	Nonce                uint64          `json:"nonce"`
	Gas                  uint64          `json:"gas"`
	GasPrice             Word            `json:"gas_price"`
	MaxFeePerGas         Word            `json:"max_fee_per_gas"`
	MaxPriorityFeePerGas Word            `json:"max_priority_fee_per_gas"`
	MaxFeePerBlobGas     Word            `json:"max_fee_per_blob_gas"`
	Value                Word            `json:"value"`
	Input                hexutil.Bytes   `json:"input"`
	AccessList           []Access        `json:"access_list"`
	BlobVersionedHashes  []common.Hash   `json:"blob_versioned_hashes"`
	AuthorizationList    []Authorization `json:"authorization_list"`
	ExpectedGas          uint64          `json:"expected_gas_used"`
	ExpectedStatus       bool            `json:"expected_status"`
}

type Withdrawal struct {
	Address common.Address `json:"address"`
	Amount  uint64         `json:"amount_gwei"`
}

type Block struct {
	Number        uint64         `json:"number"`
	Hash          common.Hash    `json:"hash"`
	ParentHash    common.Hash    `json:"parent_hash"`
	Timestamp     uint64         `json:"timestamp"`
	Coinbase      common.Address `json:"coinbase"`
	GasLimit      uint64         `json:"gas_limit"`
	GasUsed       uint64         `json:"gas_used"`
	BaseFee       Word           `json:"base_fee"`
	Random        common.Hash    `json:"prev_randao"`
	ExcessBlobGas uint64         `json:"excess_blob_gas"`
	BeaconRoot    common.Hash    `json:"parent_beacon_block_root"`
	Transactions  []Transaction  `json:"transactions"`
	Withdrawals   []Withdrawal   `json:"withdrawals"`
}

type Coordinates struct{ Block, Tx int }

type Slot struct {
	Address common.Address
	Key     common.Hash
	Value   common.Hash
	First   Coordinates
}

func (s *Slot) UnmarshalJSON(data []byte) error {
	var fields []json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	if len(fields) != 4 {
		return fmt.Errorf("storage entry must have key, value, first block and first transaction")
	}
	var key, value Word
	for i, dest := range []any{&key, &value, &s.First.Block, &s.First.Tx} {
		if err := json.Unmarshal(fields[i], dest); err != nil {
			return err
		}
	}
	s.Key, s.Value = key.Bytes32(), value.Bytes32()
	return nil
}

type Account struct {
	Address       common.Address `json:"address"`
	Balance       Word           `json:"balance"`
	Nonce         uint64         `json:"nonce"`
	CodeID        int            `json:"code_id"`
	FirstBlock    int            `json:"first_block"`
	FirstTx       int            `json:"first_tx"`
	ExactPreStart bool           `json:"exact_pre_start"`
	Storage       []Slot         `json:"storage"`
}

type Bundle struct {
	ChainID    uint64                 `json:"chain_id"`
	Hardfork   string                 `json:"hardfork"`
	StartBlock uint64                 `json:"start_block"`
	EndBlock   uint64                 `json:"end_block"`
	BlockCount int                    `json:"block_count"`
	TotalTxs   int                    `json:"total_transactions"`
	TotalGas   uint64                 `json:"total_gas_used"`
	Blocks     []Block                `json:"blocks"`
	Accounts   []Account              `json:"accounts"`
	Codes      []hexutil.Bytes        `json:"codes"`
	Hashes     map[uint64]common.Hash `json:"ancestor_hashes"`
}

func load(path string) (*Bundle, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var bundle Bundle
	if err := json.Unmarshal(data, &bundle); err != nil {
		return nil, err
	}
	if bundle.ChainID != 1 || bundle.Hardfork != "OSAKA" {
		return nil, fmt.Errorf("expected an Osaka mainnet bundle")
	}
	if bundle.Hashes == nil {
		return nil, fmt.Errorf("bundle has no ancestor hashes")
	}
	blocks := bundle.Blocks
	if len(blocks) == 0 || len(blocks) != bundle.BlockCount || blocks[0].Number != bundle.StartBlock || blocks[len(blocks)-1].Number != bundle.EndBlock {
		return nil, fmt.Errorf("bundle block range is inconsistent")
	}
	for i := range blocks {
		if i > 0 && (blocks[i].Number != blocks[i-1].Number+1 || blocks[i].ParentHash != blocks[i-1].Hash) {
			return nil, fmt.Errorf("noncontiguous block %d", blocks[i].Number)
		}
		bundle.Hashes[blocks[i].Number-1] = blocks[i].ParentHash
		bundle.Hashes[blocks[i].Number] = blocks[i].Hash
	}
	for i := range bundle.Accounts {
		account := &bundle.Accounts[i]
		if account.CodeID < 0 || account.CodeID >= len(bundle.Codes) {
			return nil, fmt.Errorf("invalid code ID for account %s", account.Address)
		}
		for j := range account.Storage {
			account.Storage[j].Address = account.Address
		}
	}
	return &bundle, nil
}

type Seeds struct {
	Accounts []*Account
	Slots    []Slot
}

func (b *Bundle) partitionSeeds() (Seeds, map[Coordinates]*Seeds, error) {
	initial := Seeds{}
	later := make(map[Coordinates]*Seeds)
	at := func(first Coordinates) (*Seeds, error) {
		if first == (Coordinates{}) {
			return &initial, nil
		}
		if first.Block < 0 || first.Block >= len(b.Blocks) || first.Tx < 0 || first.Tx >= len(b.Blocks[first.Block].Transactions) {
			return nil, fmt.Errorf("invalid first-touch coordinates %+v", first)
		}
		if later[first] == nil {
			later[first] = &Seeds{}
		}
		return later[first], nil
	}
	for i := range b.Accounts {
		account := &b.Accounts[i]
		if !account.Balance.IsZero() || account.Nonce > 0 || account.CodeID > 0 {
			first := Coordinates{account.FirstBlock, account.FirstTx}
			if account.ExactPreStart {
				first = Coordinates{}
			}
			seeds, err := at(first)
			if err != nil {
				return Seeds{}, nil, err
			}
			seeds.Accounts = append(seeds.Accounts, account)
		}
		for _, slot := range account.Storage {
			if slot.Value == (common.Hash{}) {
				continue
			}
			seeds, err := at(slot.First)
			if err != nil {
				return Seeds{}, nil, err
			}
			seeds.Slots = append(seeds.Slots, slot)
		}
	}
	return initial, later, nil
}

type Engine interface {
	SeedAccount(*Account)
	SeedSlot(Slot) error
	HasSeenAccount(common.Address) bool
	SlotValue(Slot) (common.Hash, error)
	StartBlock(index int) error
	Transact(index int) (bool, uint64, error)
	FinishBlock() error
	Close()
}

type Build func(initial Seeds, discovery bool) (Engine, error)

func discover(engine Engine, bundle *Bundle, initial *Seeds, later map[Coordinates]*Seeds) error {
	for bi, block := range bundle.Blocks {
		if err := engine.StartBlock(bi); err != nil {
			return fmt.Errorf("start block %d: %w", block.Number, err)
		}
		for ti := range block.Transactions {
			if seeds := later[Coordinates{bi, ti}]; seeds != nil {
				for _, account := range seeds.Accounts {
					if !engine.HasSeenAccount(account.Address) {
						engine.SeedAccount(account)
						initial.Accounts = append(initial.Accounts, account)
					}
				}
				for _, slot := range seeds.Slots {
					value, err := engine.SlotValue(slot)
					if err != nil {
						return err
					}
					if value == (common.Hash{}) {
						if err := engine.SeedSlot(slot); err != nil {
							return err
						}
						initial.Slots = append(initial.Slots, slot)
					}
				}
			}
			if _, _, err := engine.Transact(ti); err != nil {
				return fmt.Errorf("discovery block %d tx %d: %w", block.Number, ti, err)
			}
		}
		if err := engine.FinishBlock(); err != nil {
			return fmt.Errorf("finish block %d: %w", block.Number, err)
		}
	}
	return nil
}

func measure(engine Engine, bundle *Bundle) (time.Duration, error) {
	defer engine.Close()
	var totalTxs int
	var totalGas uint64
	start := time.Now()
	for bi, block := range bundle.Blocks {
		if err := engine.StartBlock(bi); err != nil {
			return 0, fmt.Errorf("start block %d: %w", block.Number, err)
		}
		var blockGas uint64
		for ti, tx := range block.Transactions {
			ok, gas, err := engine.Transact(ti)
			if err != nil {
				return 0, fmt.Errorf("block %d tx %d: %w", block.Number, ti, err)
			}
			if ok != tx.ExpectedStatus || gas != tx.ExpectedGas {
				return 0, fmt.Errorf("receipt mismatch in block %d tx %d: status %t expected %t, gas %d expected %d", block.Number, ti, ok, tx.ExpectedStatus, gas, tx.ExpectedGas)
			}
			totalTxs++
			blockGas += gas
		}
		if blockGas != block.GasUsed {
			return 0, fmt.Errorf("block %d gas %d expected %d", block.Number, blockGas, block.GasUsed)
		}
		totalGas += blockGas
		if err := engine.FinishBlock(); err != nil {
			return 0, fmt.Errorf("finish block %d: %w", block.Number, err)
		}
	}
	elapsed := time.Since(start)
	if totalTxs != bundle.TotalTxs || totalGas != bundle.TotalGas {
		return 0, fmt.Errorf("replay transaction count or gas total differs from bundle metadata")
	}
	return elapsed, nil
}

type stats struct {
	Engine       string  `json:"engine"`
	ColdTotalMS  float64 `json:"cold_total_ms"`
	WarmMedianMS float64 `json:"warm_median_ms"`
	PerBlockMS   float64 `json:"warm_per_block_ms"`
	MGasPerSec   float64 `json:"warm_mgas_per_sec"`
	TxPerSec     float64 `json:"warm_tx_per_sec"`
	VerifiedTxs  int     `json:"verified_txs"`
	TotalTxs     int     `json:"total_txs"`
	TotalGas     uint64  `json:"total_gas_used"`
}

// medianDuration returns the median of a nonempty, ascending slice.
func medianDuration(sorted []time.Duration) time.Duration {
	mid := len(sorted) / 2
	if len(sorted)%2 == 0 {
		return sorted[mid-1] + (sorted[mid]-sorted[mid-1])/2
	}
	return sorted[mid]
}

func Run(name string, prepare func(*Bundle) (Build, error)) error {
	path := flag.String("bundle", BundlePath, "path to replay bundle")
	iterations := flag.Int("iterations", 5, "number of measured replays")
	warmup := flag.Int("warmup", 1, "number of warmup replays; 0 includes the cold replay in the warm figures")
	out := flag.String("json", "", "write JSON stats to this path")
	flag.Parse()
	if flag.NArg() != 0 || *iterations <= 0 || *warmup < 0 {
		return fmt.Errorf("expected flags only, a positive --iterations and a nonnegative --warmup")
	}
	bundle, err := load(*path)
	if err != nil {
		return err
	}
	build, err := prepare(bundle)
	if err != nil {
		return err
	}
	initial, later, err := bundle.partitionSeeds()
	if err != nil {
		return err
	}
	discovery, err := build(initial, true)
	if err != nil {
		return err
	}
	err = discover(discovery, bundle, &initial, later)
	discovery.Close()
	if err != nil {
		return err
	}

	samples := make([]time.Duration, 0, *iterations)
	var cold time.Duration
	for i := 0; i < *warmup+*iterations; i++ {
		engine, err := build(initial, false)
		if err != nil {
			return err
		}
		elapsed, err := measure(engine, bundle)
		if err != nil {
			return err
		}
		if i == 0 {
			cold = elapsed
		}
		if i >= *warmup {
			samples = append(samples, elapsed)
		}
	}
	slices.Sort(samples)
	median := medianDuration(samples)
	report := stats{
		Engine: name, ColdTotalMS: float64(cold) / float64(time.Millisecond),
		WarmMedianMS: float64(median) / float64(time.Millisecond),
		PerBlockMS:   float64(median) / float64(time.Millisecond) / float64(len(bundle.Blocks)),
		MGasPerSec:   float64(bundle.TotalGas) / 1e6 / median.Seconds(),
		TxPerSec:     float64(bundle.TotalTxs) / median.Seconds(),
		VerifiedTxs:  bundle.TotalTxs, TotalTxs: bundle.TotalTxs, TotalGas: bundle.TotalGas,
	}
	fmt.Printf("%s: %d/%d exact receipts, cold %.2f ms, warm median %.2f ms\n", name, report.VerifiedTxs, report.TotalTxs, report.ColdTotalMS, report.WarmMedianMS)
	if *out != "" {
		data, err := json.MarshalIndent(report, "", "  ")
		if err != nil {
			return err
		}
		return os.WriteFile(*out, append(data, '\n'), 0o644)
	}
	return nil
}
