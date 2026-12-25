// Command evmscope finds the first instruction at which two EVMs disagree, and any
// disagreement in what the transaction leaves behind.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const usage = `evmscope verify [flags] <workload.json | dir>...   geth and gevm in lockstep, then post-state
evmscope check  [flags] -trace <file|-> <workload.json>   an EIP-3155 trace from any engine against geth
evmscope trace  [flags] -engine geth|gevm <workload.json>  write an EIP-3155 trace to stdout
evmscope study  [flags] <workload.json | dir>...   negative control: inject faults and report what finds them

Exit status: 0 agreement, 1 disagreement, 2 error.
`

func main() {
	code, err := run(os.Args[1:], os.Stdin, os.Stdout)
	if err != nil {
		fmt.Fprintln(os.Stderr, "evmscope:", err)
	}
	os.Exit(code)
}

func run(args []string, stdin io.Reader, stdout io.Writer) (int, error) {
	if len(args) == 0 {
		return 2, fmt.Errorf("no command\n%s", usage)
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	env := fs.String("env", "aligned", "block values the workload lacks: aligned, or runner (what the go-evms binaries use)")
	forkB := fs.String("fork-b", "", "run the second engine under another hardfork")
	asJSON := fs.Bool("json", false, "one JSON report per line")
	trace := fs.String("trace", "", "check: trace file, - for stdin")
	eng := fs.String("engine", "geth", "trace: engine")
	faults := fs.Int("faults", 20, "study: faults per kind and workload")
	seed := fs.Uint64("seed", 1, "study: seed")
	maxSteps := fs.Uint64("max-steps", 1_000_000, "study: skip longer workloads")
	if err := fs.Parse(args[1:]); err != nil {
		return 2, err
	}
	if *env != "aligned" && *env != "runner" {
		return 2, fmt.Errorf("bad -env %q", *env)
	}
	files, err := expand(fs.Args())
	if err != nil {
		return 2, err
	}
	switch args[0] {
	case "verify":
		return verify(files, engine{name: "geth", env: *env}, engine{name: "gevm", env: *env, fork: *forkB}, *asJSON, stdout)
	case "check":
		if len(files) != 1 || *trace == "" {
			return 2, fmt.Errorf("check needs -trace and one workload")
		}
		in, err := loadInput(files[0])
		if err != nil {
			return 2, err
		}
		r := stdin
		if *trace != "-" {
			f, err := os.Open(*trace)
			if err != nil {
				return 2, err
			}
			defer f.Close()
			r = f
		}
		rep, err := compare(in.name, engine{name: "geth", env: *env}.source(in), traceSource("trace", r))
		if err != nil {
			return 2, err
		}
		return emit(rep, *asJSON, 0, stdout), nil
	case "trace":
		if len(files) != 1 {
			return 2, fmt.Errorf("trace needs one workload")
		}
		in, err := loadInput(files[0])
		if err == nil {
			_, err = writeTrace(in, engine{name: *eng, env: *env}, stdout)
		}
		if err != nil {
			return 2, err
		}
		return 0, nil
	case "study":
		return study(files, *faults, *seed, *maxSteps, stdout)
	}
	return 2, fmt.Errorf("unknown command %q\n%s", args[0], usage)
}

func expand(args []string) (files []string, err error) {
	for _, a := range args {
		st, err := os.Stat(a)
		if err != nil {
			return nil, err
		}
		if !st.IsDir() {
			files = append(files, a)
			continue
		}
		m, err := filepath.Glob(filepath.Join(a, "*.json"))
		if err != nil {
			return nil, err
		}
		sort.Strings(m)
		for _, f := range m {
			if filepath.Base(f) != "manifest.json" {
				files = append(files, f)
			}
		}
	}
	if len(files) == 0 {
		return nil, fmt.Errorf("no workloads given")
	}
	return files, nil
}

func verify(files []string, a, b engine, asJSON bool, w io.Writer) (int, error) {
	code := 0
	for _, f := range files {
		in, err := loadInput(f)
		if err != nil {
			return 2, err
		}
		t := time.Now()
		r, err := compare(in.name, a.source(in), b.source(in),
			func() (*outcome, error) { return a.run(in, nil) }, func() (*outcome, error) { return b.run(in, nil) })
		if err != nil {
			return 2, err
		}
		code = max(code, emit(r, asJSON, time.Since(t), w))
	}
	return code, nil
}

func emit(r *Report, asJSON bool, took time.Duration, w io.Writer) int {
	code := 1
	if r.Agree {
		code = 0
	}
	if asJSON {
		json.NewEncoder(w).Encode(r)
		return code
	}
	verdict := "DISAGREE"
	if r.Agree {
		verdict = "agree"
	}
	fmt.Fprintf(w, "%-26s %-8s %s vs %s  %d steps", r.Workload, verdict, r.A, r.B, r.Steps)
	if took > 0 {
		fmt.Fprintf(w, "  %.0f ms", float64(took.Microseconds())/1000)
	}
	fmt.Fprintln(w)
	if d := r.Divergence; d != nil {
		fmt.Fprintf(w, "  first differing step %d: %s\n", d.Step, strings.Join(d.Fields, ", "))
		row := func(tag string, s *Step) {
			if s == nil {
				fmt.Fprintf(w, "  %-8s (execution had ended)\n", tag)
				return
			}
			ops := make([]string, len(s.Operands))
			for i, o := range s.Operands {
				ops[i] = o
			}
			fmt.Fprintf(w, "  %-8s %10d  %s depth %d  pc %-6d %-14s gas %-12d [%s]\n",
				tag, s.Index, s.Contract, s.Depth, s.PC, s.Op, s.Gas, strings.Join(ops, " "))
		}
		for i := range d.Context {
			row("", &d.Context[i])
		}
		row(r.A, d.A)
		row(r.B, d.B)
	}
	for _, c := range [][3]string{{r.A, r.StatusA, r.DetailA}, {r.B, r.StatusB, r.DetailB}} {
		if c[1] == "crash" {
			fmt.Fprintf(w, "  %s crashed: %s\n", c[0], c[2])
		}
	}
	for _, x := range append(r.Results, r.FastPath...) {
		fmt.Fprintf(w, "  %s: %s | %s\n", x.What, x.A, x.B)
	}
	return code
}
