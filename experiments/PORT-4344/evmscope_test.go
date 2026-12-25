package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/big"
	"os"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/tracing"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/eth/tracers/logger"
	"github.com/holiman/uint256"
)

const workloads = "../../bench/compare/workloads"

var target = addr20{19: 0xcc}

func program(t *testing.T, code, fork string, gas uint64) *input {
	t.Helper()
	p := &parser{}
	in := &input{name: t.Name(), fork: fork, number: 16, timestamp: 1, blockGasLimit: 30_000_000, gasLimit: gas,
		chainID: *uint256.NewInt(1), caller: addr20{0x11}, to: target}
	in.accounts = []account{
		{addr: in.caller, balance: *uint256.NewInt(1e18)},
		{addr: target, nonce: 1, balance: *uint256.NewInt(1000), code: p.bytes("code", code)},
	}
	if p.err != nil {
		t.Fatal(p.err)
	}
	return in
}

func mustLoad(t *testing.T, path string) *input {
	t.Helper()
	in, err := loadInput(path)
	if err != nil {
		t.Fatal(err)
	}
	return in
}

func mustCompare(t *testing.T, in *input, a, b engine) *Report {
	t.Helper()
	r, err := compare(in.name, a.source(in), b.source(in),
		func() (*outcome, error) { return a.run(in, nil) }, func() (*outcome, error) { return b.run(in, nil) })
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func show(r *Report) string {
	var b bytes.Buffer
	emit(r, false, 0, &b)
	return b.String()
}

// Every transaction the benchmark times, plus the states it leaves behind.
func TestRepositoryWorkloadsAgree(t *testing.T) {
	files, err := expand([]string{workloads})
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 45 {
		t.Fatalf("%d workloads, want 45", len(files))
	}
	for _, f := range files {
		in := mustLoad(t, f)
		if testing.Short() && in.gasLimit > 20_000_000 {
			continue
		}
		r := mustCompare(t, in, engine{name: "geth"}, engine{name: "gevm"})
		if !r.Agree || r.StatusA != "success" {
			t.Errorf("%s", show(r))
		}
	}
}

// The benchmark gate only accepts successful transactions; these end otherwise.
func TestUnsuccessfulExecutionsAgree(t *testing.T) {
	for name, c := range map[string]struct{ code, status string }{
		"revert with data":   {"602a5f5260205ffd", "revert"},
		"out of gas":         {"5b5f56", "halt"},
		"bad jump":           {"600356", "halt"},
		"stack underflow":    {"6001" + "01", "halt"},
		"undefined opcode":   {"60015f0c", "halt"},
		"invalid":            {"fe", "halt"},
		"huge memory":        {"5f1951", "halt"},
		"implicit stop":      {"6001", "success"},
		"failed inner call":  {"5f5f5f5f5f305af1" + "00", "success"},
		"create, destroy":    {"6560015f5533ff5f526006601a6007f000", "success"},
		"created then empty": {"5f5f5ff000", "success"},
	} {
		t.Run(name, func(t *testing.T) {
			r := mustCompare(t, program(t, c.code, "OSAKA", 200_000), engine{name: "geth"}, engine{name: "gevm"})
			if !r.Agree || r.StatusA != c.status || r.Steps == 0 {
				t.Errorf("want %s:\n%s", c.status, show(r))
			}
		})
	}
}

func TestFaultIsLocatedExactly(t *testing.T) {
	in := mustLoad(t, workloads+"/loop_arithmetic.json")
	clean := mustCompare(t, in, engine{name: "geth"}, engine{name: "gevm"})
	if !clean.Agree {
		t.Fatal(show(clean))
	}
	last := clean.Steps - 1
	if last < 2*chunkSteps {
		t.Fatalf("only %d steps: chunk boundaries are not exercised", clean.Steps)
	}
	for _, at := range []uint64{1, 2, chunkSteps - 1, chunkSteps, chunkSteps + 1, 2 * chunkSteps, last - 1} {
		for _, faulty := range []string{"geth", "gevm"} {
			f := &fault{kind: "stack", at: at, bit: 200}
			a, b := engine{name: "geth"}, engine{name: "gevm"}
			if faulty == "geth" {
				a.fault = f
			} else {
				b.fault = f
			}
			d, _, _, _, err := lockstep(a.source(in), b.source(in))
			if err != nil {
				t.Fatal(err)
			}
			if d == nil || d.Step != f.hit || f.hit != at {
				t.Fatalf("%s at %d: hit %d, found %+v", faulty, at, f.hit, d)
			}
			if len(d.Fields) != 1 || d.Fields[0] != "stack[top-0]" {
				t.Errorf("fields %v", d.Fields)
			}
			if want := int(min(at, contextSteps)); len(d.Context) != want {
				t.Errorf("step %d: %d context steps, want %d", at, len(d.Context), want)
			}
			for i, s := range d.Context {
				if s.Index != at-uint64(len(d.Context)-i) || s.Contract == "" {
					t.Errorf("step %d: context %d is %+v", at, i, s)
				}
			}
		}
	}
}

func TestCrashIsLocated(t *testing.T) {
	in := mustLoad(t, workloads+"/loop_arithmetic.json")
	for _, at := range []uint64{3, chunkSteps, chunkSteps + 7} {
		r := mustCompare(t, in, engine{name: "geth"}, engine{name: "gevm", fault: &fault{kind: "crash", at: at}})
		if r.Agree || r.Divergence == nil || r.Divergence.Step != at || r.Divergence.A == nil || r.Divergence.B != nil {
			t.Errorf("crash at %d:\n%s", at, show(r))
		}
		if r.StatusB != "crash" || !strings.Contains(show(r), "injected crash") {
			t.Errorf("crash not reported:\n%s", show(r))
		}
	}
}

// A wrong value written to storage and never read back changes no step, no gas and no
// output, so only the post-state shows it.
func TestStorageOnlyFault(t *testing.T) {
	in := program(t, "60075f5500", "OSAKA", 100_000)
	a := engine{name: "geth", fault: &fault{kind: "sstore", bit: 3}}
	d, _, oa, ob, err := lockstep(a.source(in), engine{name: "gevm"}.source(in))
	if err != nil || d != nil {
		t.Fatal(err, d)
	}
	if oa.status != ob.status || oa.gas != ob.gas || !bytes.Equal(oa.output, ob.output) {
		t.Fatal("the benchmark gate would have seen this")
	}
	diff := diffOutcomes(oa, ob, false)
	if len(diff) != 1 || !strings.HasPrefix(diff[0].What, "storage ") {
		t.Fatalf("%+v", diff)
	}
}

// CLZ exists from Osaka on. Its record is the same in both engines; then one stops.
func TestForkDifference(t *testing.T) {
	r := mustCompare(t, program(t, "60011e5000", "OSAKA", 100_000), engine{name: "geth"}, engine{name: "gevm", fork: "PRAGUE"})
	d := r.Divergence
	if d == nil || d.Step != 2 || d.A == nil || d.B != nil || d.Context[1].Op != "CLZ" {
		t.Fatal(show(r))
	}
}

func TestRunnerEnvironmentsDisagree(t *testing.T) {
	for name, op := range map[string]string{"blockhash_to_storage": "BLOCKHASH", "blobbasefee_return": "BLOBBASEFEE"} {
		in := mustLoad(t, "fixtures/"+name+".json")
		r := mustCompare(t, in, engine{name: "geth", env: "runner"}, engine{name: "gevm", env: "runner"})
		if r.Divergence == nil || r.Divergence.Context[len(r.Divergence.Context)-1].Op != op {
			t.Errorf("want a divergence right after %s:\n%s", op, show(r))
		}
		if r := mustCompare(t, in, engine{name: "geth"}, engine{name: "gevm"}); !r.Agree {
			t.Errorf("aligned: %s", show(r))
		}
	}
}

func check(in *input, trace string) (*Report, error) {
	return compare(in.name, engine{name: "geth"}.source(in), traceSource("trace", strings.NewReader(trace)))
}

func TestTraceFromAnotherEngine(t *testing.T) {
	in := mustLoad(t, workloads+"/loop_staticcall.json")
	var buf bytes.Buffer
	if _, err := writeTrace(in, engine{name: "gevm"}, &buf); err != nil {
		t.Fatal(err)
	}
	good := buf.String()
	lines := strings.SplitAfter(good, "\n")
	lines = lines[:len(lines)-1]

	r, err := check(in, good)
	if err != nil || !r.Agree || r.Steps != uint64(len(lines)-1) {
		t.Fatalf("%v %+v", err, r)
	}
	if len(r.NotChecked) == 0 {
		t.Error("the report must say what a trace cannot show")
	}

	// Depth counted from zero, decimal gas, unknown extra fields.
	var zero strings.Builder
	for _, l := range lines {
		var m map[string]any
		dec := json.NewDecoder(strings.NewReader(l))
		dec.UseNumber()
		if err := dec.Decode(&m); err != nil {
			t.Fatal(err)
		}
		if d, ok := m["depth"]; ok {
			n, _ := d.(json.Number).Int64()
			m["depth"], m["opName"], m["memSize"] = n-1, "X", 0
			var g uint64
			fmt.Sscanf(m["gas"].(string), "0x%x", &g)
			m["gas"] = g
		}
		b, _ := json.Marshal(m)
		zero.Write(append(b, '\n'))
	}
	if r, err := check(in, zero.String()); err != nil || !r.Agree {
		t.Errorf("zero-based depth: %v %+v", err, r)
	}

	const at = 5000
	bad := append([]string(nil), lines...)
	bad[at] = strings.Replace(bad[at], `"gas":"0x`, `"gas":"0x1`, 1)
	if r, err := check(in, strings.Join(bad, "")); err != nil || r.Divergence == nil || r.Divergence.Step != at || r.Divergence.Fields[0] != "gas" {
		t.Errorf("changed gas: %v %+v", err, r)
	}
	dropped := append(append([]string(nil), lines[:at]...), lines[at+1:]...)
	if r, err := check(in, strings.Join(dropped, "")); err != nil || r.Divergence == nil || r.Divergence.Step != at {
		t.Errorf("dropped line: %v %+v", err, r)
	}
	wrongOutput := strings.Join(lines[:len(lines)-1], "") + `{"output":"0xdead","gasUsed":"0x0"}` + "\n"
	if r, err := check(in, wrongOutput); err != nil || r.Agree || r.Divergence != nil || r.Results[0].What != "output" {
		t.Errorf("wrong output: %v %+v", err, r)
	}
	// An incomplete trace is an error even though every step it has agrees.
	if _, err := check(in, strings.Join(lines[:len(lines)-1], "")); err == nil {
		t.Error("trace without its summary line was accepted")
	}
	for _, junk := range []string{"not json\n", `{"pc":1}` + "\n", `{"pc":0,"op":999,"gas":1,"depth":1,"stack":[]}` + "\n",
		`{"pc":0,"op":1,"gas":1,"depth":1,"stack":["0xzz"]}` + "\n", good + good} {
		if _, err := check(in, junk); err == nil {
			t.Errorf("accepted %.40q", junk)
		}
	}
}

// go-ethereum's own EIP-3155 writer, on a transaction with a failing inner call: the
// format as published, including the repeated line for a step that fails.
func TestReadsGethJSONLogger(t *testing.T) {
	for _, code := range []string{"5f5f5f5f5f305af100", "600356", "60010100", "602a5f5260205ffd"} {
		in := program(t, code, "OSAKA", 200_000)
		var buf bytes.Buffer
		h := logger.NewJSONLogger(&logger.Config{}, &buf)
		h.OnTxStart(&tracing.VMContext{StateDB: noRefund{}}, types.NewTx(&types.LegacyTx{Gas: in.gasLimit}), [20]byte{})
		s := &sink{}
		s.raw = func(pc uint64, op byte, gas uint64, depth int, stack []uint256.Int) {
			h.OnOpcode(pc, op, gas, 0, fakeScope{stack}, nil, depth, nil)
		}
		out, err := engine{name: "geth"}.run(in, s)
		if err != nil {
			t.Fatal(err)
		}
		if out.status == "halt" {
			// The shape geth gives a fault: the same step again with an error.
			lines := strings.SplitAfter(strings.TrimRight(buf.String(), "\n"), "\n")
			l := strings.TrimSuffix(strings.TrimSpace(lines[len(lines)-1]), "}")
			fmt.Fprintf(&buf, "%s,\"error\":\"failed\"}\n", l)
		}
		h.OnExit(0, out.output, out.gas, nil, false)
		r, err := check(in, buf.String())
		if err != nil || !r.Agree {
			t.Errorf("%s: %v %+v\n%s", code, err, r, buf.String())
		}
	}
}

type noRefund struct{ tracing.StateDB }

func (noRefund) GetRefund() uint64 { return 0 }

type fakeScope struct{ stack []uint256.Int }

func (f fakeScope) MemoryData() []byte          { return nil }
func (f fakeScope) StackData() []uint256.Int    { return f.stack }
func (f fakeScope) Caller() (a common.Address)  { return }
func (f fakeScope) Address() (a common.Address) { return }
func (f fakeScope) CallValue() *uint256.Int     { return new(uint256.Int) }
func (f fakeScope) CallInput() []byte           { return nil }
func (f fakeScope) ContractCode() []byte        { return nil }

func TestForkTable(t *testing.T) {
	for i, f := range gethForks {
		c, err := gethConfig(f, big.NewInt(1))
		if err != nil {
			t.Fatal(err)
		}
		if err := c.CheckConfigForkOrder(); err != nil && i < 14 {
			t.Errorf("%s: %v", f, err)
		}
		if _, ok := gevmForks[f]; !ok {
			t.Errorf("gevm lacks %s", f)
		}
	}
	if _, err := gethConfig("NOPE", big.NewInt(1)); err == nil {
		t.Error("unknown fork accepted")
	}
}

func TestBadInput(t *testing.T) {
	good, err := os.ReadFile("fixtures/blobbasefee_return.json")
	if err != nil {
		t.Fatal(err)
	}
	for name, s := range map[string]string{
		"empty":        "",
		"manifest":     `{"workloads":[]}`,
		"bad hex":      strings.Replace(string(good), `"0x186a0"`, `"0xzz"`, 1),
		"wide value":   strings.Replace(string(good), `"0x186a0"`, `"0x1186a0186a0186a0186a0"`, 1),
		"wide address": strings.Replace(string(good), `"to": "0x`, `"to": "0x11`, 1),
	} {
		f := t.TempDir() + "/w.json"
		if err := os.WriteFile(f, []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
		if code, err := run([]string{"verify", f}, nil, &bytes.Buffer{}); err == nil || code != 2 {
			t.Errorf("%s: code %d, err %v", name, code, err)
		}
	}
}

func TestExitStatus(t *testing.T) {
	f := "fixtures/blobbasefee_return.json"
	for env, want := range map[string]int{"aligned": 0, "runner": 1} {
		var out bytes.Buffer
		code, err := run([]string{"verify", "-json", "-env", env, f}, nil, &out)
		var r Report
		if err != nil || code != want || json.Unmarshal(out.Bytes(), &r) != nil || r.Agree != (want == 0) {
			t.Errorf("%s: code %d, err %v, %s", env, code, err, out.String())
		}
	}
}

func TestStudySmall(t *testing.T) {
	var out bytes.Buffer
	code, err := study([]string{workloads + "/curve_3pool.json", workloads + "/usdt.json"}, 5, 1, 1_000_000, &out)
	if err != nil || code != 0 {
		t.Fatalf("%d %v\n%s", code, err, out.String())
	}
}

var _ vm.StateDB = (*faultyState)(nil)
