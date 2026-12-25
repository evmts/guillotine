package main

import (
	"fmt"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/holiman/uint256"
)

type Finding struct {
	Step    string   `json:"step"`
	Receipt bool     `json:"visible_in_receipt"`
	Diffs   []Diff   `json:"diffs"`
	Misses  []string `json:"unrecorded_reads,omitempty"`
}

func check(e Engine, a *Archive, src Source, i int) (*Finding, *Effects) {
	s := &a.Steps[i]
	res, err := e.Run(src, &a.Envs[s.Block], s)
	if err != nil {
		return &Finding{Step: a.name(i), Receipt: true, Diffs: []Diff{{"status", "", "executes", err.Error()}}}, nil
	}
	if diffs := compare(&s.Want, &res.Effects); len(diffs) > 0 {
		return &Finding{a.name(i), receiptVisible(diffs), diffs, res.Misses}, &res.Effects
	}
	return nil, &res.Effects
}

// verify checks every capsule on its own. No capsule sees another's result, so
// one bug cannot hide or invent others and the work spreads over all workers.
func verify(a *Archive, build func() Engine, workers int) ([]Finding, time.Duration) {
	engines := make([]Engine, workers)
	for i := range engines {
		engines[i] = build()
	}
	return verifyWith(a, engines)
}

func verifyWith(a *Archive, engines []Engine) ([]Finding, time.Duration) {
	found := make([]*Finding, len(a.Steps))
	var next atomic.Int64
	var group sync.WaitGroup
	start := time.Now()
	for _, e := range engines {
		group.Go(func() {
			const batch = 16
			for {
				lo := int(next.Add(batch)) - batch
				if lo >= len(a.Steps) {
					return
				}
				for i := lo; i < min(lo+batch, len(a.Steps)); i++ {
					found[i], _ = check(e, a, &a.Steps[i], i)
				}
			}
		})
	}
	group.Wait()
	elapsed := time.Since(start)
	var out []Finding
	for _, f := range found {
		if f != nil {
			out = append(out, *f)
		}
	}
	return out, elapsed
}

// chain is the best version of today's design: one engine carries its own state
// from step to step, with the full comparison added and no stop at a mismatch.
type chain struct {
	*world
	step *Step
}

func (c *chain) Account(addr common.Address) (Account, bool) {
	if acc, ok := c.accounts[addr]; ok {
		return acc, true
	}
	return c.step.Account(addr)
}

func (c *chain) Slot(id SlotID) (common.Hash, bool) {
	if v, ok := c.slots[id]; ok {
		return v, true
	}
	return c.step.Slot(id)
}

func (c *chain) BlockHash(n uint64) (common.Hash, bool) { return c.step.BlockHash(n) }

func verifyChain(a *Archive, e Engine) ([]Finding, time.Duration) {
	c := &chain{world: newWorld(nil)}
	var out []Finding
	start := time.Now()
	for i := range a.Steps {
		c.step = &a.Steps[i]
		// Everything read here enters the state before the step can change it.
		for _, acc := range c.step.Accounts {
			if _, ok := c.accounts[acc.Addr]; !ok {
				c.accounts[acc.Addr] = acc
			}
		}
		for _, slot := range c.step.Slots {
			if _, ok := c.slots[slot.SlotID]; !ok {
				c.slots[slot.SlotID] = slot.Value
			}
		}
		f, eff := check(e, a, c, i)
		if f != nil {
			out = append(out, *f)
		}
		if eff != nil {
			c.apply(eff)
		}
	}
	return out, time.Since(start)
}

// Op is one executed instruction, before it runs. It matches EIP-3155 fields.
type Op struct {
	PC    uint64
	Op    vm.OpCode
	Gas   uint64
	Depth int
	Stack []uint256.Int
}

func trace(g *Geth, a *Archive, i int) ([]Op, error) {
	var ops []Op
	g.tracer = &tracing.Hooks{OnOpcode: func(pc uint64, op byte, gas, _ uint64, scope tracing.OpContext, _ []byte, depth int, _ error) {
		ops = append(ops, Op{pc, vm.OpCode(op), gas, depth, slices.Clone(scope.StackData())})
	}}
	defer func() { g.tracer = nil }()
	s := &a.Steps[i]
	_, err := g.Run(s, &a.Envs[s.Block], s)
	return ops, err
}

// firstSplit names the instruction whose result differs: the last one both
// engines entered with equal state. The opcode byte itself is not compared,
// because a fault under test is a changed opcode.
func firstSplit(want, got []Op) (int, string) {
	for i := range max(len(want), len(got)) {
		if i < len(want) && i < len(got) {
			w, g := &want[i], &got[i]
			if w.PC == g.PC && w.Gas == g.Gas && w.Depth == g.Depth && slices.Equal(w.Stack, g.Stack) {
				continue
			}
		}
		if i == 0 {
			return 0, "the first instruction differs"
		}
		at := want[i-1]
		text := func(ops []Op) string {
			if i >= len(ops) {
				return "execution ends"
			}
			top := "empty stack"
			if n := len(ops[i].Stack); n > 0 {
				top = "top " + ops[i].Stack[n-1].Hex()
			}
			return fmt.Sprintf("pc %d gas %d %s", ops[i].PC, ops[i].Gas, top)
		}
		return i, fmt.Sprintf("instruction %d of %d: %s at pc %d depth %d\n  geth then has:      %s\n  candidate then has: %s",
			i, len(want), at.Op, at.PC, at.Depth, text(want), text(got))
	}
	return -1, "traces are identical"
}
