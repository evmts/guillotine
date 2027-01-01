package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/rlp"
	"github.com/holiman/uint256"
)

// Word is a 256-bit integer: 0x-hex in a bundle, an RLP integer in an archive.
type Word struct{ uint256.Int }

func (w Word) MarshalJSON() ([]byte, error) { return json.Marshal(w.Int.Hex()) }

func (w *Word) UnmarshalJSON(data []byte) error {
	var s string
	if err := json.Unmarshal(data, &s); err != nil {
		return err
	}
	digits := strings.TrimLeft(strings.TrimPrefix(strings.ToLower(s), "0x"), "0")
	if digits == "" {
		w.Clear()
		return nil
	}
	return w.SetFromHex("0x" + digits)
}

func (w Word) EncodeRLP(out io.Writer) error  { return rlp.Encode(out, &w.Int) }
func (w *Word) DecodeRLP(s *rlp.Stream) error { return s.ReadUint256(&w.Int) }
func (w Word) Hash() common.Hash              { return w.Bytes32() }
func wordOf(h common.Hash) (w Word)           { w.SetBytes32(h[:]); return w }
func small(n uint64) (w Word)                 { w.SetUint64(n); return w }
func (w Word) equal(other Word) bool          { return w.Eq(&other.Int) }

// Target is a transaction recipient; the bundle writes "" for a creation.
type Target struct {
	Addr *common.Address `rlp:"nil"`
}

func (t Target) MarshalJSON() ([]byte, error) {
	if t.Addr == nil {
		return []byte(`""`), nil
	}
	return json.Marshal(t.Addr)
}

func (t *Target) UnmarshalJSON(data []byte) error {
	t.Addr = nil
	if string(data) == `""` {
		return nil
	}
	return json.Unmarshal(data, &t.Addr)
}

type Auth struct {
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

type Tx struct {
	Type      uint8          `json:"type"`
	From      common.Address `json:"from"`
	To        Target         `json:"to"`
	Nonce     uint64         `json:"nonce"`
	Gas       uint64         `json:"gas"`
	GasPrice  Word           `json:"gas_price"`
	FeeCap    Word           `json:"max_fee_per_gas"`
	TipCap    Word           `json:"max_priority_fee_per_gas"`
	BlobCap   Word           `json:"max_fee_per_blob_gas"`
	Value     Word           `json:"value"`
	Input     hexutil.Bytes  `json:"input"`
	Access    []Access       `json:"access_list"`
	Blobs     []common.Hash  `json:"blob_versioned_hashes"`
	Auths     []Auth         `json:"authorization_list"`
	WantGas   uint64         `json:"expected_gas_used"`
	WantState bool           `json:"expected_status"`
}

type Withdrawal struct {
	Address common.Address `json:"address"`
	Gwei    uint64         `json:"amount_gwei"`
}

// Env is everything a transaction can observe about its block.
type Env struct {
	Number     uint64         `json:"number"`
	Hash       common.Hash    `json:"hash"`
	ParentHash common.Hash    `json:"parent_hash"`
	Timestamp  uint64         `json:"timestamp"`
	Coinbase   common.Address `json:"coinbase"`
	GasLimit   uint64         `json:"gas_limit"`
	GasUsed    uint64         `json:"gas_used"`
	BaseFee    Word           `json:"base_fee"`
	Random     common.Hash    `json:"prev_randao"`
	ExcessBlob uint64         `json:"excess_blob_gas"`
	BeaconRoot common.Hash    `json:"parent_beacon_block_root"`
	Withdraws  []Withdrawal   `json:"withdrawals"`
}

type BundleBlock struct {
	Env
	Txs []Tx `json:"transactions"`
}

// BundleSlot is [key, value, first_block, first_tx] in the bundle.
type BundleSlot struct {
	Key, Value Word
	Block, Tx  int
}

func (s BundleSlot) MarshalJSON() ([]byte, error) {
	return json.Marshal([]any{s.Key.Hash(), s.Value.Hash(), s.Block, s.Tx})
}

func (s *BundleSlot) UnmarshalJSON(data []byte) error {
	var raw []json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	if len(raw) != 4 {
		return fmt.Errorf("storage entry has %d fields, want 4", len(raw))
	}
	for i, dst := range []any{&s.Key, &s.Value, &s.Block, &s.Tx} {
		if err := json.Unmarshal(raw[i], dst); err != nil {
			return err
		}
	}
	return nil
}

type BundleAccount struct {
	Address common.Address `json:"address"`
	Balance Word           `json:"balance"`
	Nonce   uint64         `json:"nonce"`
	CodeID  int            `json:"code_id"`
	Block   int            `json:"first_block"`
	Tx      int            `json:"first_tx"`
	Exact   bool           `json:"exact_pre_start"`
	Storage []BundleSlot   `json:"storage"`
}

// Bundle is the guillotine-mainnet-blocks-v2 schema written by bench/blocks/fetch.mjs.
type Bundle struct {
	Schema   string                 `json:"schema"`
	ChainID  uint64                 `json:"chain_id"`
	Hardfork string                 `json:"hardfork"`
	Start    uint64                 `json:"start_block"`
	End      uint64                 `json:"end_block"`
	Count    int                    `json:"block_count"`
	TotalTxs int                    `json:"total_transactions"`
	TotalGas uint64                 `json:"total_gas_used"`
	Hashes   map[uint64]common.Hash `json:"ancestor_hashes"`
	Codes    []hexutil.Bytes        `json:"codes"`
	Accounts []BundleAccount        `json:"accounts"`
	Blocks   []BundleBlock          `json:"blocks"`
}

func (b *Bundle) check() error {
	if b.ChainID != 1 || b.Hardfork != "OSAKA" {
		return fmt.Errorf("want an Osaka mainnet bundle, got chain %d %s", b.ChainID, b.Hardfork)
	}
	if len(b.Blocks) == 0 || len(b.Blocks) != b.Count || b.Hashes == nil {
		return fmt.Errorf("bundle has %d blocks, header says %d", len(b.Blocks), b.Count)
	}
	for i := range b.Blocks {
		if b.Blocks[i].Number != b.Start+uint64(i) {
			return fmt.Errorf("block %d is not contiguous", b.Blocks[i].Number)
		}
		if i > 0 && b.Blocks[i].ParentHash != b.Blocks[i-1].Hash {
			return fmt.Errorf("block %d does not extend its predecessor", b.Blocks[i].Number)
		}
		b.Hashes[b.Blocks[i].Number-1] = b.Blocks[i].ParentHash
	}
	for i := range b.Accounts {
		if id := b.Accounts[i].CodeID; id < 0 || id >= len(b.Codes) {
			return fmt.Errorf("account %s has code id %d", b.Accounts[i].Address, id)
		}
	}
	return nil
}

func loadBundle(path string) (*Bundle, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	b := new(Bundle)
	if err := json.Unmarshal(data, b); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return b, b.check()
}
