package main

import (
	"bytes"
	"fmt"
	"sort"
	"strings"

	"github.com/holiman/uint256"
)

// engine is one side of a comparison.
type engine struct {
	name  string // geth or gevm
	fork  string // empty: the workload's fork
	env   string // aligned or runner, see environment
	fault *fault // test-only corruption, nil in normal use
}

// environment supplies the block values the workload format does not carry.
//
// "runner" reproduces what bench/compare/runners/go-evms does today, where the two
// binaries disagree: geth answers BLOCKHASH(n) with keccak256(decimal n) and
// BLOBBASEFEE with 1; gevm answers both with 0. "aligned" gives both engines the
// values the evmone and clever runners document: BLOCKHASH 0 and BLOBBASEFEE 1.
type environment struct {
	hashOfNumber bool
	blobBaseFee  uint64
}

func (e engine) environment() environment {
	if e.env != "runner" {
		return environment{blobBaseFee: 1}
	}
	if e.name == "geth" {
		return environment{hashOfNumber: true, blobBaseFee: 1}
	}
	return environment{}
}

func (e engine) label() string {
	if e.fork != "" {
		return e.name + "@" + e.fork
	}
	return e.name
}

type key32 [32]byte

type acct struct {
	Balance  string `json:"balance"`
	Nonce    uint64 `json:"nonce"`
	CodeHash string `json:"code_hash"`
}

type logEntry struct {
	addr   addr20
	topics []key32
	data   []byte
}

func (l logEntry) String() string {
	t := make([]string, len(l.topics))
	for i, k := range l.topics {
		t[i] = hexBytes(k[:])
	}
	return fmt.Sprintf("%s [%s] %s", hexBytes(l.addr), strings.Join(t, " "), clip(hexBytes(l.data)))
}

// outcome is everything a transaction leaves behind.
type outcome struct {
	status string // success, revert, halt, rejected or crash
	detail string
	gas    uint64
	output []byte
	steps  uint64

	// The remaining fields are absent for a trace read from a file.
	hasState bool
	logs     []logEntry
	touched  map[addr20]map[key32]struct{}
	account  func(addr20) acct
	slot     func(addr20, key32) key32

	root string // geth's state root, only under fault injection
}

func touch(m map[addr20]map[key32]struct{}, a addr20) map[key32]struct{} {
	s := m[a]
	if s == nil {
		s = map[key32]struct{}{}
		m[a] = s
	}
	return s
}

func clip(s string) string {
	if len(s) > 140 {
		return fmt.Sprintf("%s...(%d chars)", s[:140], len(s))
	}
	return s
}

// Difference is one disagreement between two outcomes.
type Difference struct {
	What string `json:"what"`
	A    string `json:"a"`
	B    string `json:"b"`
}

func diffOutcomes(a, b *outcome, isTrace bool) (d []Difference) {
	add := func(what, x, y string) {
		if x != y {
			d = append(d, Difference{what, clip(x), clip(y)})
		}
	}
	if !bytes.Equal(a.output, b.output) {
		// Compare the full bytes; the report clips them.
		d = append(d, Difference{"output", clip(hexBytes(a.output)), clip(hexBytes(b.output))})
	}
	if isTrace {
		return
	}
	add("status", a.status, b.status)
	add("gas_used", fmt.Sprint(a.gas), fmt.Sprint(b.gas))
	if !a.hasState || !b.hasState {
		return
	}
	add("log count", fmt.Sprint(len(a.logs)), fmt.Sprint(len(b.logs)))
	for i := 0; i < min(len(a.logs), len(b.logs)); i++ {
		x, y := a.logs[i], b.logs[i]
		same := x.addr == y.addr && len(x.topics) == len(y.topics) && bytes.Equal(x.data, y.data)
		for j := 0; same && j < len(x.topics); j++ {
			same = x.topics[j] == y.topics[j]
		}
		if !same {
			d = append(d, Difference{fmt.Sprintf("log %d", i), x.String(), y.String()})
		}
	}
	// Either engine may have touched an account or slot the other one did not.
	union := map[addr20]map[key32]struct{}{}
	for _, m := range []map[addr20]map[key32]struct{}{a.touched, b.touched} {
		for addr, slots := range m {
			u := touch(union, addr)
			for k := range slots {
				u[k] = struct{}{}
			}
		}
	}
	addrs := make([]addr20, 0, len(union))
	for x := range union {
		addrs = append(addrs, x)
	}
	sort.Slice(addrs, func(i, j int) bool { return bytes.Compare(addrs[i][:], addrs[j][:]) < 0 })
	for _, addr := range addrs {
		h := hexBytes(addr)
		x, y := a.account(addr), b.account(addr)
		add("balance "+h, x.Balance, y.Balance)
		add("nonce "+h, fmt.Sprint(x.Nonce), fmt.Sprint(y.Nonce))
		add("code "+h, x.CodeHash, y.CodeHash)
		keys := make([]key32, 0, len(union[addr]))
		for k := range union[addr] {
			keys = append(keys, k)
		}
		sort.Slice(keys, func(i, j int) bool { return bytes.Compare(keys[i][:], keys[j][:]) < 0 })
		for _, k := range keys {
			p, q := a.slot(addr, k), b.slot(addr, k)
			if p != q {
				add("storage "+h+" "+new(uint256.Int).SetBytes(k[:]).Hex(), hexBytes(p[:]), hexBytes(q[:]))
			}
		}
	}
	return
}

// run executes the workload. With a sink, every step is recorded through the
// engine's tracing loop; without one, the engine takes the untraced path the
// benchmark runners time. The two loops are different code in both engines.
//
// An engine that panics is a finding about that engine, not a failure of the
// comparison: the steps it completed are kept and its status is "crash".
func (e engine) run(in *input, s *sink) (out *outcome, err error) {
	defer func() {
		switch p := recover(); p {
		case nil:
		case errStopped, errRunaway:
			panic(p)
		default:
			out, err = &outcome{status: "crash", detail: fmt.Sprint(p)}, nil
		}
	}()
	switch e.name {
	case "geth":
		return runGeth(in, e, s)
	case "gevm":
		return runGevm(in, e, s)
	}
	return nil, fmt.Errorf("unknown engine %q (geth or gevm)", e.name)
}

func (e engine) forkFor(in *input) string {
	if e.fork != "" {
		return e.fork
	}
	return in.fork
}
