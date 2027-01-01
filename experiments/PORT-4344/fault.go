package main

import (
	"errors"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/holiman/uint256"
)

// fault corrupts one engine at a known point. It is the negative control: the tool
// is only believable if it finds errors whose position is known beforehand.
type fault struct {
	kind string // stack, memory, sload, sstore or crash
	at   uint64 // step (stack, memory) or access number (sload, sstore)
	bit  uint   // bit to flip in the word or byte
	pos  uint64 // memory: byte position, reduced modulo the memory size

	steps uint64 // give up after this many steps, 0 for no limit
	seen  uint64
	step  uint64
	fired bool
	hit   uint64 // step at which it fired
}

var errRunaway = errors.New("step limit reached")

func (f *fault) onStep(n uint64, stack []uint256.Int, mem []byte) {
	f.step = n
	if f.steps != 0 && n > f.steps {
		panic(errRunaway)
	}
	if f.fired || n < f.at {
		return
	}
	switch {
	case f.kind == "crash":
		panic("injected crash")
	case f.kind == "stack" && len(stack) > 0:
		stack[len(stack)-1][f.bit/64%4] ^= 1 << (f.bit % 64)
	case f.kind == "memory" && len(mem) > 0:
		mem[f.pos%uint64(len(mem))] ^= 1 << (f.bit % 8)
	default:
		return
	}
	f.fired, f.hit = true, n
}

func (f *fault) onWord(kind string, h common.Hash) common.Hash {
	if f.kind != kind || f.fired {
		return h
	}
	if f.seen++; f.seen <= f.at {
		return h
	}
	f.fired, f.hit = true, f.step
	h[31-f.bit/8%32] ^= 1 << (f.bit % 8)
	return h
}

// faultyState corrupts a storage value on its way into or out of geth's state.
type faultyState struct {
	vm.StateDB
	f *fault
}

func (s *faultyState) GetState(a common.Address, k common.Hash) common.Hash {
	return s.f.onWord("sload", s.StateDB.GetState(a, k))
}

func (s *faultyState) SetState(a common.Address, k, v common.Hash) common.Hash {
	return s.StateDB.SetState(a, k, s.f.onWord("sstore", v))
}
