package main

import (
	"bytes"
	"fmt"
)

// Divergence is the first step at which two executions differ.
type Divergence struct {
	Step    uint64   `json:"step"`
	Fields  []string `json:"fields"`  // which parts of the record differ
	Context []Step   `json:"context"` // steps before it, identical in both
	A       *Step    `json:"a"`       // nil when A had already ended
	B       *Step    `json:"b"`
}

// Report is the result of comparing two executions of one workload.
type Report struct {
	Workload   string       `json:"workload"`
	A          string       `json:"a"`
	B          string       `json:"b"`
	Agree      bool         `json:"agree"`
	Steps      uint64       `json:"steps"` // compared
	StatusA    string       `json:"status_a,omitempty"`
	StatusB    string       `json:"status_b,omitempty"`
	DetailA    string       `json:"detail_a,omitempty"`
	DetailB    string       `json:"detail_b,omitempty"`
	GasA       uint64       `json:"gas_a,omitempty"`
	GasB       uint64       `json:"gas_b,omitempty"`
	Divergence *Divergence  `json:"divergence,omitempty"`
	Results    []Difference `json:"results,omitempty"`   // status, gas, output, logs, post-state
	FastPath   []Difference `json:"fast_path,omitempty"` // an engine's traced and untraced loops disagree
	NotChecked []string     `json:"not_checked,omitempty"`
}

// source produces records into a sink and then its outcome.
type source struct {
	label    string
	run      func(*sink) (*outcome, error)
	hasAddrs bool
	isTrace  bool
}

func (e engine) source(in *input) source {
	return source{label: e.label(), hasAddrs: true, run: func(s *sink) (*outcome, error) { return e.run(in, s) }}
}

type ended struct {
	out *outcome
	err error
}

func start(src source, s *sink) <-chan ended {
	done := make(chan ended, 1)
	go func() {
		var r ended
		defer func() {
			if p := recover(); p != nil {
				if p != any(errStopped) && p != any(errRunaway) {
					panic(p)
				}
				r.err = p.(error)
				close(s.out)
			}
			done <- r
		}()
		r.out, r.err = src.run(s)
		s.close()
	}()
	return done
}

const contextSteps = 6

// lockstep runs both sources at once and stops both at the first differing step.
// outcomes are nil when it stopped early.
func lockstep(a, b source) (d *Divergence, steps uint64, oa, ob *outcome, err error) {
	quit := make(chan struct{})
	sa, sb := newSink(quit), newSink(quit)
	da, db := start(a, sa), start(b, sb)
	addrs := a.hasAddrs && b.hasAddrs
	var prev *chunk
	for d == nil {
		ca, cb := <-sa.out, <-sb.out
		if ca == nil && cb == nil {
			break
		}
		if ca == nil || cb == nil || ca.n != cb.n || !bytes.Equal(ca.buf, cb.buf) || addrs && !sameMarks(ca, cb) {
			d = locate(prev, ca, cb, a.hasAddrs, b.hasAddrs)
			steps = d.Step
			break
		}
		steps += uint64(ca.n)
		// Hold A's chunk back one round so a divergence at the start of the next has context.
		if prev != nil {
			sa.free <- prev
		}
		prev = ca
		sb.free <- cb
	}
	close(quit)
	ra, rb := <-da, <-db
	for _, r := range []ended{ra, rb} {
		if r.err != nil && r.err != errStopped {
			return d, steps, nil, nil, r.err
		}
	}
	return d, steps, ra.out, rb.out, nil
}

func sameMarks(a, b *chunk) bool {
	if len(a.marks) != len(b.marks) || a.base != b.base {
		return false
	}
	for i := range a.marks {
		if a.marks[i] != b.marks[i] {
			return false
		}
	}
	return true
}

func locate(prev, a, b *chunk, addrsA, addrsB bool) *Divergence {
	empty := &chunk{}
	if a == nil {
		a = empty
	}
	if b == nil {
		b = empty
	}
	i, offA, offB := 0, 0, 0
	for i < a.n && i < b.n {
		ra, na := a.recAt(offA)
		rb, nb := b.recAt(offB)
		if !bytes.Equal(ra, rb) || addrsA && addrsB && a.contractAt(i) != b.contractAt(i) {
			break
		}
		i, offA, offB = i+1, na, nb
	}
	src, addrs := a, addrsA
	if i < b.n && i >= a.n || !addrsA && addrsB {
		src, addrs = b, addrsB
	}
	if src.n == 0 {
		if src = a; a.n == 0 {
			src = b
		}
		addrs = addrsA && src == a || addrsB && src == b
	}
	d := &Divergence{Step: src.first + uint64(i)}
	if i < contextSteps && prev != nil {
		d.Context = prev.decode(prev.n-(contextSteps-i), prev.n, addrsA)
	}
	d.Context = append(d.Context, src.decode(max(0, i-contextSteps), i, addrs)...)
	if s := a.decode(i, i+1, addrsA); len(s) > 0 {
		d.A = &s[0]
	}
	if s := b.decode(i, i+1, addrsB); len(s) > 0 {
		d.B = &s[0]
	}
	d.Fields = d.fields()
	return d
}

func (d *Divergence) fields() (f []string) {
	a, b := d.A, d.B
	if a == nil || b == nil {
		return []string{"length"}
	}
	add := func(name string, differs bool) {
		if differs {
			f = append(f, name)
		}
	}
	add("contract", a.Contract != b.Contract && a.Contract != "" && b.Contract != "")
	add("depth", a.Depth != b.Depth)
	add("pc", a.PC != b.PC)
	add("op", a.Op != b.Op)
	add("gas", a.Gas != b.Gas)
	add("stack length", a.StackLen != b.StackLen)
	for i := 0; i < min(len(a.Operands), len(b.Operands)); i++ {
		add(fmt.Sprintf("stack[top-%d]", i), a.Operands[i] != b.Operands[i])
	}
	return
}

// compare is the whole check: every step in lockstep, then what the transaction left
// behind, then each live engine again without tracing.
func compare(name string, a, b source, fast ...engineRun) (*Report, error) {
	r := &Report{Workload: name, A: a.label, B: b.label}
	d, steps, oa, ob, err := lockstep(a, b)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	r.Divergence, r.Steps = d, steps
	if oa != nil {
		r.StatusA, r.GasA, r.DetailA = oa.status, oa.gas, oa.detail
	}
	if ob != nil {
		r.StatusB, r.GasB, r.DetailB = ob.status, ob.gas, ob.detail
	}
	isTrace := a.isTrace || b.isTrace
	if isTrace {
		r.NotChecked = append(r.NotChecked, "status, gas used, logs and post-state (not in an EIP-3155 trace)")
	}
	if d == nil {
		r.Results = diffOutcomes(oa, ob, isTrace)
		for i, f := range fast {
			traced := []*outcome{oa, ob}[i]
			if f == nil {
				continue
			}
			o, err := f()
			if err != nil {
				return nil, err
			}
			for _, x := range diffOutcomes(traced, o, false) {
				x.What = []string{a.label, b.label}[i] + " traced vs untraced: " + x.What
				r.FastPath = append(r.FastPath, x)
			}
		}
	} else {
		r.NotChecked = append(r.NotChecked, "everything after the divergence")
	}
	r.Agree = d == nil && len(r.Results) == 0 && len(r.FastPath) == 0
	return r, nil
}

type engineRun func() (*outcome, error)
