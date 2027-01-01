package main

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rlp"
)

// Account is the canonical account value. An empty account (EIP-161) is the
// same as an absent one, so every engine is compared on one representation.
type Account struct {
	Addr     common.Address
	Nonce    uint64
	Balance  Word
	CodeHash common.Hash // zero for no code
}

func (a Account) absent() bool {
	return a.Nonce == 0 && a.Balance.IsZero() && a.CodeHash == (common.Hash{})
}
func (a Account) same(b Account) bool {
	return a.Nonce == b.Nonce && a.Balance.equal(b.Balance) && a.CodeHash == b.CodeHash
}

// codeHash maps both spellings of "no code" to zero.
func codeHash(h common.Hash) common.Hash {
	if h == types.EmptyCodeHash {
		return common.Hash{}
	}
	return h
}

type SlotID struct {
	Addr common.Address
	Key  common.Hash
}

type Slot struct {
	SlotID
	Value common.Hash
}

type BlockHash struct {
	Number uint64
	Hash   common.Hash
}

type Log struct {
	Addr   common.Address
	Topics []common.Hash
	Data   []byte
}

func (l Log) same(m Log) bool {
	return l.Addr == m.Addr && slices.Equal(l.Topics, m.Topics) && bytes.Equal(l.Data, m.Data)
}

// Effects is everything a step does that a user of the chain can observe.
type Effects struct {
	Status   bool
	Gas      uint64
	Output   []byte // return or revert data; EL requests for the block epilogue
	Logs     []Log
	Accounts []Account // accounts whose value changed, sorted
	Slots    []Slot    // slots whose value changed, sorted
}

const (
	kindOpen  = iota // EIP-4788 and EIP-2935 system calls
	kindTx           // one transaction
	kindClose        // withdrawals, EIP-7002 and EIP-7251 system calls
)

// Step is a capsule: the exact state one step reads, and what geth says it does.
type Step struct {
	Block    uint64 // index into Archive.Envs
	Index    uint64 // transaction index
	Kind     uint8
	Tx       *Tx       `rlp:"nil"`
	Accounts []Account // pre-state, sorted
	Slots    []Slot    // pre-state, sorted
	Hashes   []BlockHash
	Want     Effects
	Ops      [32]byte // opcodes executed, one bit each
}

func (s *Step) has(op byte) bool { return s.Ops[op/8]&(1<<(op%8)) != 0 }

func byAccount(a, b Account) int { return a.Addr.Cmp(b.Addr) }
func bySlot(a, b Slot) int {
	return cmp.Or(a.Addr.Cmp(b.Addr), a.Key.Cmp(b.Key))
}

func (s *Step) Account(addr common.Address) (Account, bool) {
	i, ok := slices.BinarySearchFunc(s.Accounts, Account{Addr: addr}, byAccount)
	if !ok {
		return Account{Addr: addr}, false
	}
	return s.Accounts[i], true
}

func (s *Step) Slot(id SlotID) (common.Hash, bool) {
	i, ok := slices.BinarySearchFunc(s.Slots, Slot{SlotID: id}, bySlot)
	if !ok {
		return common.Hash{}, false
	}
	return s.Slots[i].Value, true
}

func (s *Step) BlockHash(n uint64) (common.Hash, bool) {
	for _, h := range s.Hashes {
		if h.Number == n {
			return h.Hash, true
		}
	}
	return common.Hash{}, false
}

// Source supplies pre-state. The flag is false when the value is not known.
type Source interface {
	Account(common.Address) (Account, bool)
	Slot(SlotID) (common.Hash, bool)
	BlockHash(uint64) (common.Hash, bool)
}

type Diff struct {
	Field string `json:"field"`
	Where string `json:"where,omitempty"`
	Want  string `json:"want"`
	Got   string `json:"got"`
}

// receiptVisible reports whether a status-and-gas check would notice the diffs.
func receiptVisible(diffs []Diff) bool {
	return slices.ContainsFunc(diffs, func(d Diff) bool { return d.Field == "status" || d.Field == "gas" })
}

func short(b []byte) string {
	if len(b) <= 40 {
		return fmt.Sprintf("0x%x", b)
	}
	return fmt.Sprintf("0x%x… (%d bytes, keccak %x)", b[:16], len(b), crypto.Keccak256(b)[:6])
}

func compare(want, got *Effects) []Diff {
	var d []Diff
	add := func(field, where, w, g string) { d = append(d, Diff{field, where, w, g}) }
	if want.Status != got.Status {
		add("status", "", fmt.Sprint(want.Status), fmt.Sprint(got.Status))
	}
	if want.Gas != got.Gas {
		add("gas", "", fmt.Sprint(want.Gas), fmt.Sprint(got.Gas))
	}
	if !bytes.Equal(want.Output, got.Output) {
		add("output", "", short(want.Output), short(got.Output))
	}
	for i := range max(len(want.Logs), len(got.Logs)) {
		if i < len(want.Logs) && i < len(got.Logs) && want.Logs[i].same(got.Logs[i]) {
			continue
		}
		text := func(logs []Log) string {
			if i >= len(logs) {
				return "no log"
			}
			return fmt.Sprintf("%s topics %x data %s", logs[i].Addr, logs[i].Topics, short(logs[i].Data))
		}
		add("log", fmt.Sprint(i), text(want.Logs), text(got.Logs))
	}
	const same = "unchanged"
	merge(want.Accounts, got.Accounts, byAccount, func(w, g *Account) {
		if w != nil && g != nil && w.same(*g) {
			return
		}
		text := func(a *Account) string {
			if a == nil {
				return same
			}
			return fmt.Sprintf("nonce %d balance %s code %x", a.Nonce, a.Balance.Dec(), a.CodeHash[:4])
		}
		add("account", cmp.Or(w, g).Addr.Hex(), text(w), text(g))
	})
	merge(want.Slots, got.Slots, bySlot, func(w, g *Slot) {
		if w != nil && g != nil && w.Value == g.Value {
			return
		}
		text := func(s *Slot) string {
			if s == nil {
				return same
			}
			return s.Value.Hex()
		}
		id := cmp.Or(w, g).SlotID
		add("storage", id.Addr.Hex()+"["+id.Key.Hex()+"]", text(w), text(g))
	})
	return d
}

// merge walks two sorted lists and visits each key once.
func merge[T any](a, b []T, order func(T, T) int, visit func(a, b *T)) {
	for len(a) > 0 || len(b) > 0 {
		c := 0
		switch {
		case len(a) == 0:
			c = 1
		case len(b) == 0:
			c = -1
		default:
			c = order(a[0], b[0])
		}
		switch {
		case c < 0:
			visit(&a[0], nil)
			a = a[1:]
		case c > 0:
			visit(nil, &b[0])
			b = b[1:]
		default:
			visit(&a[0], &b[0])
			a, b = a[1:], b[1:]
		}
	}
}

type Archive struct {
	Envs  []Env
	Codes map[common.Hash][]byte
	Steps []Step
}

func (a *Archive) name(i int) string {
	s := &a.Steps[i]
	return stepName(a.Envs[s.Block].Number, s.Kind, s.Index)
}

func stepName(block uint64, kind uint8, index uint64) string {
	switch kind {
	case kindOpen:
		return fmt.Sprintf("%d:open", block)
	case kindClose:
		return fmt.Sprintf("%d:close", block)
	}
	return fmt.Sprintf("%d:%d", block, index)
}

// File layout: magic, records, RLP index, index offset (8 bytes), index SHA-256.
// The index lets a reader open one step without touching the others.
const magic = "EVMCAPS1"

type span struct {
	Off, Len uint64
	Sum      common.Hash
}

type stepRef struct {
	At           span // named: RLP skips embedded unexported structs
	Block, Index uint64
	Kind         uint8
	Ops          [32]byte
}

type index struct {
	Envs  []Env
	Codes []span // Sum is the code hash
	Steps []stepRef
}

func (a *Archive) save(path string) (int, error) {
	buf := bytes.NewBufferString(magic)
	put := func(data []byte, sum common.Hash) span {
		s := span{uint64(buf.Len()), uint64(len(data)), sum}
		buf.Write(data)
		return s
	}
	idx := index{Envs: a.Envs}
	for hash, code := range a.Codes {
		if crypto.Keccak256Hash(code) != hash {
			return 0, fmt.Errorf("code %s does not match its hash", hash)
		}
	}
	hashes := make([]common.Hash, 0, len(a.Codes))
	for hash := range a.Codes {
		hashes = append(hashes, hash)
	}
	slices.SortFunc(hashes, common.Hash.Cmp)
	for _, hash := range hashes {
		idx.Codes = append(idx.Codes, put(a.Codes[hash], hash))
	}
	for i := range a.Steps {
		s := &a.Steps[i]
		data, err := rlp.EncodeToBytes(s)
		if err != nil {
			return 0, err
		}
		idx.Steps = append(idx.Steps, stepRef{put(data, sha256.Sum256(data)), s.Block, s.Index, s.Kind, s.Ops})
	}
	data, err := rlp.EncodeToBytes(&idx)
	if err != nil {
		return 0, err
	}
	at := uint64(buf.Len())
	buf.Write(data)
	buf.Write(binary.BigEndian.AppendUint64(nil, at))
	sum := sha256.Sum256(data)
	buf.Write(sum[:])
	return buf.Len(), os.WriteFile(path, buf.Bytes(), 0o644)
}

var errCorrupt = errors.New("archive is corrupt")

type archiveFile struct {
	*os.File
	size int64
	index
}

func openArchive(path string) (*archiveFile, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	a := &archiveFile{File: f}
	if err := a.readIndex(); err != nil {
		f.Close()
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return a, nil
}

func (a *archiveFile) readIndex() error {
	info, err := a.Stat()
	if err != nil {
		return err
	}
	a.size = info.Size()
	head, tail := make([]byte, len(magic)), make([]byte, 40)
	if a.size < int64(len(head)+len(tail)) {
		return errCorrupt
	}
	if _, err := a.ReadAt(head, 0); err != nil {
		return err
	}
	if _, err := a.ReadAt(tail, a.size-40); err != nil {
		return err
	}
	at := binary.BigEndian.Uint64(tail)
	if string(head) != magic || at > uint64(a.size-40) {
		return errCorrupt
	}
	data := make([]byte, uint64(a.size-40)-at)
	if _, err := a.ReadAt(data, int64(at)); err != nil {
		return err
	}
	if sha256.Sum256(data) != [32]byte(tail[8:]) {
		return errCorrupt
	}
	return rlp.DecodeBytes(data, &a.index)
}

func (a *archiveFile) read(s span) ([]byte, error) {
	if s.Off > uint64(a.size) || s.Len > uint64(a.size)-s.Off {
		return nil, errCorrupt
	}
	data := make([]byte, s.Len)
	_, err := a.ReadAt(data, int64(s.Off))
	if errors.Is(err, io.EOF) && s.Len == 0 {
		err = nil
	}
	return data, err
}

// load decodes the chosen steps and only the contract code they need.
func (a *archiveFile) load(keep func(*stepRef) bool) (*Archive, error) {
	out := &Archive{Envs: a.Envs, Codes: make(map[common.Hash][]byte)}
	need := make(map[common.Hash]bool)
	for i := range a.Steps {
		ref := &a.Steps[i]
		if !keep(ref) {
			continue
		}
		data, err := a.read(ref.At)
		if err != nil {
			return nil, err
		}
		if sha256.Sum256(data) != ref.At.Sum {
			return nil, fmt.Errorf("step %d: %w", i, errCorrupt)
		}
		var s Step
		if err := rlp.DecodeBytes(data, &s); err != nil {
			return nil, err
		}
		if s.Block != ref.Block || s.Block >= uint64(len(a.Envs)) || s.Kind != ref.Kind || (s.Kind == kindTx) != (s.Tx != nil) {
			return nil, fmt.Errorf("step %d: %w", i, errCorrupt)
		}
		out.Steps = append(out.Steps, s)
		for _, acc := range s.Accounts {
			need[acc.CodeHash] = true
		}
	}
	for _, c := range a.Codes {
		if !need[c.Sum] {
			continue
		}
		code, err := a.read(c)
		if err != nil {
			return nil, err
		}
		if crypto.Keccak256Hash(code) != c.Sum {
			return nil, fmt.Errorf("code %s: %w", c.Sum, errCorrupt)
		}
		out.Codes[c.Sum] = code
		delete(need, c.Sum)
	}
	delete(need, common.Hash{})
	if len(need) != 0 {
		return nil, fmt.Errorf("%d contract codes are missing: %w", len(need), errCorrupt)
	}
	return out, nil
}

// audit proves, without running any EVM, that the capsules form one chain:
// each capsule reads exactly what the capsules before it left behind. With
// that, checking every capsule alone is as strong as checking the sequence.
func audit(a *Archive) error {
	accounts, slots := make(map[common.Address]Account), make(map[SlotID]common.Hash)
	var gas uint64
	open := false
	next := uint64(0)
	block := uint64(0)
	for i := range a.Steps {
		s := &a.Steps[i]
		switch s.Kind {
		case kindOpen:
			if open || s.Block != block {
				return fmt.Errorf("%s: out of order", a.name(i))
			}
			open, gas, next = true, 0, 0
		case kindTx:
			if !open || s.Block != block || s.Index != next {
				return fmt.Errorf("%s: out of order", a.name(i))
			}
			next++
			gas += s.Want.Gas
		case kindClose:
			if !open || s.Block != block {
				return fmt.Errorf("%s: out of order", a.name(i))
			}
			if used := a.Envs[block].GasUsed; gas != used {
				return fmt.Errorf("%s: transactions use %d gas, header says %d", a.name(i), gas, used)
			}
			open = false
			block++
		}
		for _, acc := range s.Accounts {
			if prev, ok := accounts[acc.Addr]; ok && !prev.same(acc) {
				return fmt.Errorf("%s: account %s does not follow from earlier steps", a.name(i), acc.Addr)
			}
			accounts[acc.Addr] = acc
		}
		for _, slot := range s.Slots {
			if prev, ok := slots[slot.SlotID]; ok && prev != slot.Value {
				return fmt.Errorf("%s: slot %s[%s] does not follow from earlier steps", a.name(i), slot.Addr, slot.Key)
			}
			slots[slot.SlotID] = slot.Value
		}
		for _, acc := range s.Want.Accounts {
			if _, ok := accounts[acc.Addr]; !ok {
				return fmt.Errorf("%s: writes account %s without reading it", a.name(i), acc.Addr)
			}
			accounts[acc.Addr] = acc
		}
		for _, slot := range s.Want.Slots {
			if _, ok := slots[slot.SlotID]; !ok {
				return fmt.Errorf("%s: writes slot %s[%s] without reading it", a.name(i), slot.Addr, slot.Key)
			}
			slots[slot.SlotID] = slot.Value
		}
	}
	if open || block != uint64(len(a.Envs)) {
		return fmt.Errorf("archive ends inside block index %d of %d", block, len(a.Envs))
	}
	return nil
}

// swapOpcode rewrites one opcode to another of equal cost in contract code. It
// makes a correct engine behave like one whose handler for `from` is wrong.
func swapOpcode(code []byte, from, to vm.OpCode) []byte {
	out := bytes.Clone(code)
	for pc := 0; pc < len(out); pc++ {
		op := vm.OpCode(out[pc])
		if op == from {
			out[pc] = byte(to)
		}
		if op >= vm.PUSH1 && op <= vm.PUSH32 {
			pc += int(op-vm.PUSH1) + 1
		}
	}
	return out
}
