// Command capsules checks an EVM engine against geth one transaction at a
// time. See README.md.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/vm"
)

const usage = `usage: capsules <command> [flags]

  gen      write a synthetic bundle in the bench/blocks/fetch.mjs schema
  fault    copy a bundle with one opcode replaced in its contract code
  record   run geth over a bundle and write an archive of capsules
  audit    check without an EVM that an archive forms one chain
  verify   check an engine against every capsule, or a selection
  explain  name the first instruction where a faulty engine leaves geth`

type fault struct {
	from, to vm.OpCode
	on       bool
}

func (f *fault) String() string { return "" }
func (f *fault) Set(s string) error {
	from, to, ok := strings.Cut(s, "=")
	if !ok {
		return fmt.Errorf("want FROM=TO, for example SAR=SHR")
	}
	var err error
	if f.from, err = opcode(from); err != nil {
		return err
	}
	f.to, err = opcode(to)
	f.on = true
	return err
}

func opcode(name string) (vm.OpCode, error) {
	code := vm.StringToOp(name)
	if code.String() != name {
		return 0, fmt.Errorf("unknown opcode %q", name)
	}
	return code, nil
}

func (f *fault) codes(in map[common.Hash][]byte) map[common.Hash][]byte {
	if !f.on {
		return in
	}
	out := make(map[common.Hash][]byte, len(in))
	for hash, code := range in {
		out[hash] = swapOpcode(code, f.from, f.to)
	}
	return out
}

func builder(engine string, codes map[common.Hash][]byte) (func() Engine, error) {
	switch engine {
	case "geth":
		return func() Engine { return newGeth(codes) }, nil
	case "gevm":
		return func() Engine { return newGevm(codes) }, nil
	}
	return nil, fmt.Errorf("unknown engine %q", engine)
}

func writeJSON(path string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(data, '\n'), 0o644)
}

func ms(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }

// load opens an archive and keeps the steps matching a step name or opcode.
func load(path, step, op string) (*Archive, int, error) {
	f, err := openArchive(path)
	if err != nil {
		return nil, 0, err
	}
	defer f.Close()
	keep := func(*stepRef) bool { return true }
	if step != "" {
		keep = func(r *stepRef) bool { return stepName(f.Envs[r.Block].Number, r.Kind, r.Index) == step }
	}
	if op != "" {
		code, err := opcode(op)
		if err != nil {
			return nil, 0, err
		}
		all := keep
		keep = func(r *stepRef) bool { return all(r) && r.Ops[code/8]&(1<<(code%8)) != 0 }
	}
	a, err := f.load(keep)
	if err == nil && len(a.Steps) == 0 {
		err = fmt.Errorf("no capsule matches")
	}
	return a, len(f.Steps), err
}

type report struct {
	Engine    string    `json:"engine"`
	Mode      string    `json:"mode"`
	Workers   int       `json:"workers"`
	Checked   int       `json:"checked"`
	Total     int       `json:"total"`
	LoadMS    float64   `json:"load_ms"`
	VerifyMS  float64   `json:"verify_median_ms"`
	Divergent int       `json:"divergent"`
	Receipt   int       `json:"divergent_visible_in_receipt"`
	Findings  []Finding `json:"findings"`
}

func run(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("%s", usage)
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	bundle := fs.String("bundle", "", "replay bundle")
	archive := fs.String("archive", "", "capsule archive")
	out := fs.String("out", "", "output file")
	seed := fs.Uint64("seed", 1, "gen: random seed")
	blocks := fs.Int("blocks", 100, "gen: number of blocks")
	txs := fs.Int("txs", 200, "gen: transactions per block")
	profile := fs.String("profile", "mixed", "gen: mixed or hot")
	engine := fs.String("engine", "geth", "verify: geth or gevm")
	workers := fs.Int("workers", runtime.NumCPU(), "verify: parallel workers")
	chained := fs.Bool("chain", false, "verify: carry the engine's own state from step to step")
	iterations := fs.Int("iterations", 1, "verify: timed repetitions, after one warmup if above 1")
	step := fs.String("step", "", "one step: BLOCK:TX, BLOCK:open or BLOCK:close")
	op := fs.String("opcode", "", "verify: only steps that execute this opcode")
	limit := fs.Int("limit", 5, "verify: findings to print")
	var bad fault
	fs.Var(&bad, "fault", "make the engine execute FROM as TO, for example SAR=SHR")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if fs.NArg() > 0 || *workers < 1 || *iterations < 1 || *blocks < 1 || *txs < 1 {
		return fmt.Errorf("unexpected argument or a count below 1")
	}
	switch args[0] {
	case "gen":
		b, err := generate(*seed, *blocks, *txs, *profile)
		if err != nil {
			return err
		}
		fmt.Printf("%d blocks, %d transactions, %d gas\n", len(b.Blocks), b.TotalTxs, b.TotalGas)
		return writeJSON(*out, b)
	case "fault":
		b, err := loadBundle(*bundle)
		if err != nil {
			return err
		}
		if !bad.on {
			return fmt.Errorf("--fault is required")
		}
		for i, code := range b.Codes {
			b.Codes[i] = swapOpcode(code, bad.from, bad.to)
		}
		return writeJSON(*out, b)
	case "record":
		b, err := loadBundle(*bundle)
		if err != nil {
			return err
		}
		start := time.Now()
		a, _, err := record(b, false)
		if err != nil {
			return err
		}
		size, err := a.save(*out)
		if err != nil {
			return err
		}
		fmt.Printf("%d capsules, %d contract codes, %.1f MiB, recorded in %.0f ms\n", len(a.Steps), len(a.Codes), float64(size)/(1<<20), ms(time.Since(start)))
		return nil
	case "audit":
		a, _, err := load(*archive, "", "")
		if err != nil {
			return err
		}
		start := time.Now()
		if err := audit(a); err != nil {
			return err
		}
		fmt.Printf("%d capsules form one chain (checked in %.1f ms, no EVM)\n", len(a.Steps), ms(time.Since(start)))
		return nil
	case "verify":
		start := time.Now()
		a, total, err := load(*archive, *step, *op)
		if err != nil {
			return err
		}
		r := report{Engine: *engine, Mode: "capsules", Workers: *workers, Checked: len(a.Steps), Total: total, LoadMS: ms(time.Since(start))}
		build, err := builder(*engine, bad.codes(a.Codes))
		if err != nil {
			return err
		}
		if *chained {
			if len(a.Steps) != total {
				return fmt.Errorf("--chain needs every step")
			}
			r.Mode, r.Workers = "chain", 1
		}
		engines := make([]Engine, r.Workers)
		for i := range engines {
			engines[i] = build()
		}
		var times []time.Duration
		for i := range *iterations + min(1, *iterations-1) {
			var d time.Duration
			if *chained {
				r.Findings, d = verifyChain(a, engines[0])
			} else {
				r.Findings, d = verifyWith(a, engines)
			}
			if i > 0 || *iterations == 1 {
				times = append(times, d)
			}
		}
		slices.Sort(times)
		r.VerifyMS, r.Divergent = ms(times[len(times)/2]), len(r.Findings)
		for i, f := range r.Findings {
			if f.Receipt {
				r.Receipt++
			}
			if i < *limit {
				fmt.Println(f.Step)
				for _, d := range f.Diffs {
					fmt.Printf("  %-8s %s\n    geth:      %s\n    candidate: %s\n", d.Field, d.Where, d.Want, d.Got)
				}
			}
		}
		fmt.Printf("%s %s: %d of %d steps checked, %d divergent (%d visible in status or gas), load %.1f ms, verify %.1f ms, %d workers\n",
			r.Engine, r.Mode, r.Checked, r.Total, r.Divergent, r.Receipt, r.LoadMS, r.VerifyMS, r.Workers)
		if *out != "" {
			if err := writeJSON(*out, r); err != nil {
				return err
			}
		}
		if r.Divergent > 0 {
			return errDivergent
		}
		return nil
	case "explain":
		if *step == "" {
			return fmt.Errorf("--step is required")
		}
		a, _, err := load(*archive, *step, "")
		if err != nil {
			return err
		}
		want, err := trace(newGeth(a.Codes), a, 0)
		if err != nil {
			return err
		}
		got, err := trace(newGeth(bad.codes(a.Codes)), a, 0)
		if err != nil {
			return err
		}
		_, text := firstSplit(want, got)
		fmt.Println(text)
		return nil
	}
	return fmt.Errorf("%s", usage)
}

var errDivergent = fmt.Errorf("the candidate diverges from geth")

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		if err == errDivergent {
			os.Exit(1)
		}
		os.Exit(2)
	}
}
