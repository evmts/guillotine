package main

import (
	"fmt"
	"maps"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/crypto"
)

// world is the full state at one point of the sequence.
type world struct {
	accounts map[common.Address]Account
	slots    map[SlotID]common.Hash
	hashes   map[uint64]common.Hash
	seen     map[common.Address]bool
	asked    []BlockHash
}

func newWorld(hashes map[uint64]common.Hash) *world {
	return &world{
		accounts: make(map[common.Address]Account), slots: make(map[SlotID]common.Hash),
		hashes: hashes, seen: make(map[common.Address]bool),
	}
}

func (w *world) Account(addr common.Address) (Account, bool) {
	w.seen[addr] = true
	acc := w.accounts[addr]
	acc.Addr = addr
	return acc, true
}

func (w *world) Slot(id SlotID) (common.Hash, bool) { return w.slots[id], true }

func (w *world) BlockHash(n uint64) (common.Hash, bool) {
	h, ok := w.hashes[n]
	w.asked = append(w.asked, BlockHash{n, h})
	return h, ok
}

func (w *world) apply(e *Effects) {
	for _, acc := range e.Accounts {
		w.accounts[acc.Addr] = acc
	}
	for _, slot := range e.Slots {
		w.slots[slot.SlotID] = slot.Value
	}
}

type place struct{ Block, Tx int }

type seeds struct {
	accounts []Account
	slots    []Slot
}

// prestate splits the bundle's state into what held before the first block and
// what the tracer first saw later, which may have been created inside the range.
func prestate(b *Bundle) (*world, map[place]*seeds, map[common.Hash][]byte, error) {
	w, later := newWorld(b.Hashes), make(map[place]*seeds)
	codes, ids := make(map[common.Hash][]byte), make([]common.Hash, len(b.Codes))
	for i, code := range b.Codes {
		if len(code) > 0 {
			ids[i] = crypto.Keccak256Hash(code)
			codes[ids[i]] = code
		}
	}
	at := func(p place) (*seeds, error) {
		if p.Block < 0 || p.Block >= len(b.Blocks) || p.Tx < 0 || p.Tx >= len(b.Blocks[p.Block].Txs) {
			return nil, fmt.Errorf("first touch %+v is outside the bundle", p)
		}
		if later[p] == nil {
			later[p] = new(seeds)
		}
		return later[p], nil
	}
	for i := range b.Accounts {
		in := &b.Accounts[i]
		acc := Account{in.Address, in.Nonce, in.Balance, ids[in.CodeID]}
		if p := (place{in.Block, in.Tx}); in.Exact || p == (place{}) {
			w.accounts[acc.Addr] = acc
		} else if !acc.absent() {
			s, err := at(p)
			if err != nil {
				return nil, nil, nil, err
			}
			s.accounts = append(s.accounts, acc)
		}
		for _, in := range in.Storage {
			slot := Slot{SlotID{acc.Addr, in.Key.Hash()}, in.Value.Hash()}
			if p := (place{in.Block, in.Tx}); p == (place{}) {
				w.slots[slot.SlotID] = slot.Value
			} else if slot.Value != (common.Hash{}) {
				s, err := at(p)
				if err != nil {
					return nil, nil, nil, err
				}
				s.slots = append(s.slots, slot)
			}
		}
	}
	return w, later, codes, nil
}

func eachStep(b *Bundle, visit func(*Env, *Step) error) error {
	for bi := range b.Blocks {
		block := &b.Blocks[bi]
		steps := []Step{{Block: uint64(bi), Kind: kindOpen}}
		for ti := range block.Txs {
			steps = append(steps, Step{Block: uint64(bi), Index: uint64(ti), Kind: kindTx, Tx: &block.Txs[ti]})
		}
		for _, s := range append(steps, Step{Block: uint64(bi), Kind: kindClose}) {
			if err := visit(&block.Env, &s); err != nil {
				return fmt.Errorf("%s: %w", stepName(block.Number, s.Kind, s.Index), err)
			}
		}
	}
	return nil
}

// record runs geth once over the bundle and seals each step into a capsule.
// With learn set it fills in the receipts instead of checking them.
func record(b *Bundle, learn bool) (*Archive, *world, error) {
	start, later, codes, err := prestate(b)
	if err != nil {
		return nil, nil, err
	}
	for i := range b.Blocks {
		if err := checkFork(&b.Blocks[i].Env); err != nil {
			return nil, nil, err
		}
	}
	clone := func() *world {
		w := newWorld(b.Hashes)
		maps.Copy(w.accounts, start.accounts)
		maps.Copy(w.slots, start.slots)
		return w
	}
	geth := newGeth(codes)
	run := func(w *world, env *Env, s *Step) (*Result, error) {
		w.asked = nil
		res, err := geth.Run(w, env, s)
		if err != nil {
			return nil, err
		}
		if len(res.Misses) > 0 {
			return nil, fmt.Errorf("bundle does not hold %s", res.Misses[0])
		}
		maps.Copy(codes, res.created)
		w.apply(&res.Effects)
		return res, nil
	}
	if len(later) > 0 {
		// Same rule as the current runner: state first seen later belongs to
		// the start unless an earlier step already created or looked for it.
		w := clone()
		err := eachStep(b, func(env *Env, s *Step) error {
			if more := later[place{int(s.Block), int(s.Index)}]; more != nil && s.Kind == kindTx {
				for _, acc := range more.accounts {
					if _, exists := w.accounts[acc.Addr]; !exists && !w.seen[acc.Addr] {
						w.accounts[acc.Addr], start.accounts[acc.Addr] = acc, acc
					}
				}
				for _, slot := range more.slots {
					if w.slots[slot.SlotID] == (common.Hash{}) {
						w.slots[slot.SlotID], start.slots[slot.SlotID] = slot.Value, slot.Value
					}
				}
			}
			_, err := run(w, env, s)
			return err
		})
		if err != nil {
			return nil, nil, fmt.Errorf("discovery: %w", err)
		}
	}

	out := &Archive{Codes: make(map[common.Hash][]byte)}
	w := clone()
	var ops [32]byte
	geth.tracer = &tracing.Hooks{OnOpcode: func(_ uint64, op byte, _, _ uint64, _ tracing.OpContext, _ []byte, _ int, _ error) {
		ops[op/8] |= 1 << (op % 8)
	}}
	var gas uint64
	err = eachStep(b, func(env *Env, s *Step) error {
		ops = [32]byte{}
		res, err := run(w, env, s)
		if err != nil {
			return err
		}
		switch {
		case s.Kind == kindOpen:
			gas = 0
		case s.Kind == kindTx && learn:
			s.Tx.WantGas, s.Tx.WantState = res.Gas, res.Status
		case s.Kind == kindTx && (s.Tx.WantGas != res.Gas || s.Tx.WantState != res.Status):
			return fmt.Errorf("receipt says status %t gas %d, geth says %t %d", s.Tx.WantState, s.Tx.WantGas, res.Status, res.Gas)
		case s.Kind == kindClose && learn:
			env.GasUsed = gas
		case s.Kind == kindClose && gas != env.GasUsed:
			return fmt.Errorf("block used %d gas, header says %d", gas, env.GasUsed)
		}
		gas += res.Gas
		s.Accounts, s.Slots, s.Hashes, s.Want, s.Ops = res.accounts, res.slots, w.asked, res.Effects, ops
		for _, acc := range s.Accounts {
			if acc.CodeHash != (common.Hash{}) {
				out.Codes[acc.CodeHash] = codes[acc.CodeHash]
			}
		}
		out.Steps = append(out.Steps, *s)
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	for i := range b.Blocks {
		out.Envs = append(out.Envs, b.Blocks[i].Env)
	}
	return out, w, audit(out)
}
