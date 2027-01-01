package main

import (
	"bytes"
	"fmt"
	"io"
	"math/rand/v2"
)

// study corrupts one engine at random known points and asks, for every fault, whether
// the benchmark's gate (success, gas_used, output) and evmscope see it. A fault that
// neither changes a step nor anything the transaction leaves behind is "masked":
// for example, a flipped byte that is overwritten before it is read. For the storage
// faults geth's state root, which evmscope does not use, must confirm that.
//
// Stack and memory faults go into gevm, whose hook runs before an instruction is
// metered. geth's runs after, where a changed operand would contradict the gas and
// memory already accounted for. Storage faults go through geth's state interface.
func study(files []string, perKind int, seed, maxSteps uint64, w io.Writer) (int, error) {
	kinds := []string{"stack", "memory", "sload", "sstore"}
	type tally struct{ fired, gate, seen, missedByScope, near, masked int }
	total := map[string]*tally{}
	for _, k := range kinds {
		total[k] = &tally{}
	}
	used := 0
	rng := rand.New(rand.NewPCG(seed, 0))
	for _, f := range files {
		in, err := loadInput(f)
		if err != nil {
			return 2, err
		}
		clean, err := engine{name: "geth", fault: &fault{}}.runCounted(in, maxSteps)
		if err != nil {
			fmt.Fprintf(w, "skip %s: %v\n", in.name, err)
			continue
		}
		if clean.status != "success" || clean.steps == 0 {
			fmt.Fprintf(w, "skip %s: %s, %d steps\n", in.name, clean.status, clean.steps)
			continue
		}
		used++
		for _, kind := range kinds {
			bad, ref := "gevm", "geth"
			if kind == "sload" || kind == "sstore" {
				bad, ref = ref, bad
			}
			for i := 0; i < perKind; i++ {
				// Draw every fault so results do not depend on which ones fire.
				at, bit, pos := rng.Uint64(), uint(rng.Uint64()%256), rng.Uint64()
				if kind == "sload" || kind == "sstore" {
					at %= 1 + clean.steps/64
					if i < 4 {
						at = uint64(i) // short transactions make few accesses
					}
				} else {
					at %= clean.steps
				}
				mk := func() *fault { return &fault{kind: kind, at: at, bit: bit, pos: pos} }

				ff := mk()
				ff.steps = 4*clean.steps + 100_000
				got, err := engine{name: bad, fault: ff}.runCounted(in, 0)
				if !ff.fired {
					continue
				}
				t := total[kind]
				t.fired++
				gate := err != nil || got.status != "success" || got.gas != clean.gas || !bytes.Equal(got.output, clean.output)
				if err != nil && err != errRunaway {
					return 2, err
				}
				lf := mk()
				r, err := compare(in.name, engine{name: bad, fault: lf}.source(in), engine{name: ref}.source(in))
				if err != nil {
					return 2, err
				}
				if gate {
					t.gate++
				}
				switch {
				case !r.Agree:
					t.seen++
					if r.Divergence != nil && r.Divergence.Step-lf.hit <= 1 {
						t.near++
					}
				case gate, got.root != "" && got.root != clean.root:
					t.missedByScope++
				default:
					t.masked++
				}
			}
		}
	}
	fmt.Fprintf(w, "%d workloads, seed %d\n", used, seed)
	fmt.Fprintf(w, "%-8s %6s %10s %10s %22s %8s %22s\n", "fault", "fired", "gate sees", "scope sees", "located within 1 step", "masked", "missed (must be 0)")
	code := 0
	for _, k := range kinds {
		t := total[k]
		fmt.Fprintf(w, "%-8s %6d %10d %10d %22d %8d %22d\n", k, t.fired, t.gate, t.seen, t.near, t.masked, t.missedByScope)
		if t.missedByScope > 0 {
			code = 1
		}
	}
	return code, nil
}

// runCounted runs with the tracing loop but without recording, so faults apply and
// steps are counted. A limit of 0 leaves the fault's own limit in place.
func (e engine) runCounted(in *input, limit uint64) (out *outcome, err error) {
	if limit > 0 {
		e.fault.steps = limit
	}
	defer func() {
		if p := recover(); p != nil {
			if p != any(errRunaway) {
				panic(p)
			}
			err = errRunaway
		}
	}()
	return e.run(in, &sink{raw: func(uint64, byte, uint64, int, []word) {}})
}
