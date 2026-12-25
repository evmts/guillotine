package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/holiman/uint256"
)

// Workload is the canonical JSON format of bench/compare/workloads.
type Workload struct {
	Name     string `json:"name"`
	Hardfork string `json:"hardfork"`
	Block    struct {
		Number     string `json:"number"`
		Timestamp  string `json:"timestamp"`
		Coinbase   string `json:"coinbase"`
		Basefee    string `json:"basefee"`
		Prevrandao string `json:"prevrandao"`
		GasLimit   string `json:"gas_limit"`
		ChainID    string `json:"chain_id"`
	} `json:"block"`
	Accounts []struct {
		Address string      `json:"address"`
		Balance string      `json:"balance"`
		Nonce   uint64      `json:"nonce"`
		Code    string      `json:"code"`
		Storage [][2]string `json:"storage"`
	} `json:"accounts"`
	Tx struct {
		Caller   string `json:"caller"`
		To       string `json:"to"`
		Value    string `json:"value"`
		Input    string `json:"input"`
		GasLimit string `json:"gas_limit"`
		GasPrice string `json:"gas_price"`
		Nonce    uint64 `json:"nonce"`
	} `json:"tx"`
}

type (
	addr20 [20]byte
	word   = uint256.Int
)

func hexBytes[T ~[]byte | addr20](b T) string {
	switch v := any(b).(type) {
	case addr20:
		return "0x" + hex.EncodeToString(v[:])
	default:
		return "0x" + hex.EncodeToString(any(b).([]byte))
	}
}

// input is a workload with every field parsed and range checked once, so that both
// engines receive the same values and a malformed file is an error, not a panic.
type input struct {
	name, fork                       string
	number, timestamp, blockGasLimit uint64
	coinbase                         addr20
	basefee, prevrandao, chainID     word
	accounts                         []account
	caller, to                       addr20
	value, gasPrice                  word
	data                             []byte
	gasLimit, nonce                  uint64
}

type account struct {
	addr    addr20
	balance word
	nonce   uint64
	code    []byte
	storage [][2]word
}

type parser struct{ err error }

func (p *parser) fail(field, s string) {
	if p.err == nil {
		if len(s) > 40 {
			s = s[:40] + "..."
		}
		p.err = fmt.Errorf("%s: bad value %q", field, s)
	}
}

func digits(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 1 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X') {
		s = s[2:]
	}
	return s
}

func (p *parser) u64(field, s string) uint64 {
	d := digits(s)
	if d == "" {
		return 0
	}
	v, err := strconv.ParseUint(d, 16, 64)
	if err != nil {
		p.fail(field, s)
	}
	return v
}

func (p *parser) bytes(field, s string) []byte {
	d := digits(s)
	if len(d)%2 == 1 {
		d = "0" + d
	}
	b, err := hex.DecodeString(d)
	if err != nil {
		p.fail(field, s)
	}
	return b
}

func (p *parser) word(field, s string) (w word) {
	b := p.bytes(field, s)
	for len(b) > 32 && b[0] == 0 {
		b = b[1:]
	}
	if len(b) > 32 {
		p.fail(field, s)
		return
	}
	w.SetBytes(b)
	return
}

func (p *parser) addr(field, s string) (a addr20) {
	b := p.bytes(field, s)
	if len(b) > 20 {
		p.fail(field, s)
		return
	}
	copy(a[20-len(b):], b)
	return
}

func loadInput(path string) (*input, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var w Workload
	if err := json.Unmarshal(data, &w); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if w.Tx.To == "" || w.Tx.Caller == "" {
		return nil, fmt.Errorf("%s: not a workload (tx.caller and tx.to are required)", path)
	}
	p := &parser{}
	in := &input{
		name: w.Name, fork: w.Hardfork,
		number: p.u64("block.number", w.Block.Number), timestamp: p.u64("block.timestamp", w.Block.Timestamp),
		blockGasLimit: p.u64("block.gas_limit", w.Block.GasLimit), coinbase: p.addr("block.coinbase", w.Block.Coinbase),
		basefee: p.word("block.basefee", w.Block.Basefee), prevrandao: p.word("block.prevrandao", w.Block.Prevrandao),
		chainID: p.word("block.chain_id", w.Block.ChainID),
		caller:  p.addr("tx.caller", w.Tx.Caller), to: p.addr("tx.to", w.Tx.To),
		value: p.word("tx.value", w.Tx.Value), gasPrice: p.word("tx.gas_price", w.Tx.GasPrice),
		data: p.bytes("tx.input", w.Tx.Input), gasLimit: p.u64("tx.gas_limit", w.Tx.GasLimit), nonce: w.Tx.Nonce,
	}
	for _, a := range w.Accounts {
		acc := account{addr: p.addr("account.address", a.Address), balance: p.word("account.balance", a.Balance),
			nonce: a.Nonce, code: p.bytes("account.code", a.Code)}
		for _, kv := range a.Storage {
			acc.storage = append(acc.storage, [2]word{p.word("storage key", kv[0]), p.word("storage value", kv[1])})
		}
		in.accounts = append(in.accounts, acc)
	}
	if p.err != nil {
		return nil, fmt.Errorf("%s: %w", path, p.err)
	}
	return in, nil
}
