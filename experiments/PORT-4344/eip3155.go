package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"

	"github.com/holiman/uint256"
)

// traceLine is one line of an EIP-3155 trace. Steps have a pc; the last line is a
// summary with the output. Numbers may be JSON numbers or hex strings.
type traceLine struct {
	PC     *json.RawMessage `json:"pc"`
	Op     json.RawMessage  `json:"op"`
	Gas    json.RawMessage  `json:"gas"`
	Depth  json.RawMessage  `json:"depth"`
	Stack  []string         `json:"stack"`
	Error  string           `json:"error"`
	Output *string          `json:"output"`
}

func number(raw json.RawMessage) (uint64, error) {
	s := string(bytes.Trim(raw, `"`))
	if s == "" {
		return 0, errors.New("missing number")
	}
	return strconv.ParseUint(s, 0, 64)
}

// traceSource replays a trace written by any engine, in any language, as records.
func traceSource(label string, r io.Reader) source {
	return source{label: label, isTrace: true, run: func(s *sink) (*outcome, error) {
		sc := bufio.NewScanner(r)
		sc.Buffer(make([]byte, 1<<20), 64<<20)
		var (
			out    *outcome
			stack  []uint256.Int
			last   [4]uint64
			line   int
			offset uint64 // some engines count depth from 0, records count from 1
		)
		fail := func(err error) (*outcome, error) { return nil, fmt.Errorf("%s line %d: %w", label, line, err) }
		for sc.Scan() {
			line++
			b := bytes.TrimSpace(sc.Bytes())
			if len(b) == 0 {
				continue
			}
			var l traceLine
			if err := json.Unmarshal(b, &l); err != nil {
				return fail(err)
			}
			if l.PC == nil {
				if l.Output == nil {
					continue // call-frame and state-root lines carry no step
				}
				p := &parser{}
				out = &outcome{output: p.bytes("output", *l.Output)}
				if p.err != nil {
					return fail(p.err)
				}
				continue
			}
			if out != nil {
				return fail(errors.New("step after the summary line: more than one transaction in the trace"))
			}
			var v [4]uint64
			for i, raw := range []json.RawMessage{*l.PC, l.Op, l.Gas, l.Depth} {
				n, err := number(raw)
				if err != nil {
					return fail(err)
				}
				v[i] = n
			}
			if v[1] > 255 {
				return fail(fmt.Errorf("bad opcode %d", v[1]))
			}
			if s.steps == 0 && v[3] == 0 {
				offset = 1
			}
			// geth repeats a step that fails during execution, this time with an error.
			if l.Error != "" && s.steps > 0 && v == last {
				continue
			}
			last = v
			stack = stack[:0]
			for _, h := range l.Stack {
				p := &parser{}
				w := p.word("stack", h)
				if p.err != nil {
					return fail(p.err)
				}
				stack = append(stack, w)
			}
			s.step(v[0], byte(v[1]), v[2], int(v[3]+offset), stack)
		}
		if err := sc.Err(); err != nil {
			return fail(err)
		}
		if out == nil {
			return fail(errors.New("trace is truncated: no summary line with the output"))
		}
		out.steps = s.steps
		return out, nil
	}}
}

// writeTrace executes the workload and writes its EIP-3155 trace. Dumping both
// engines' traces and comparing the files is the conventional way to locate a
// divergence, and the baseline of the measurements.
func writeTrace(in *input, e engine, w io.Writer) (*outcome, error) {
	bw := bufio.NewWriterSize(w, 1<<20)
	line := make([]byte, 0, 1<<16)
	s := &sink{raw: func(pc uint64, op byte, gas uint64, depth int, stack []uint256.Int) {
		line = append(line[:0], `{"pc":`...)
		line = strconv.AppendUint(line, pc, 10)
		line = append(line, `,"op":`...)
		line = strconv.AppendUint(line, uint64(op), 10)
		line = append(line, `,"gas":"0x`...)
		line = strconv.AppendUint(line, gas, 16)
		line = append(line, `","depth":`...)
		line = strconv.AppendInt(line, int64(depth), 10)
		line = append(line, `,"stack":[`...)
		for i := range stack {
			if i > 0 {
				line = append(line, ',')
			}
			line = append(line, '"')
			line = append(line, stack[i].Hex()...)
			line = append(line, '"')
		}
		line = append(line, "]}\n"...)
		bw.Write(line) // a write error is sticky and reported by Flush
	}}
	out, err := e.run(in, s)
	if err != nil {
		return nil, err
	}
	fmt.Fprintf(bw, "{\"output\":%q,\"gasUsed\":\"0x%x\"}\n", hexBytes(out.output), out.gas)
	return out, bw.Flush()
}
