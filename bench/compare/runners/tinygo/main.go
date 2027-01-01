//go:build !generator

package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

var native = map[string]func(*Frame) Status{}

func fail(msg string) { fmt.Fprintln(os.Stderr, msg); os.Exit(1) }

// Inputs are runtime arguments in both modes, including the transaction gas.
func main() {
	if len(os.Args) != 6 {
		fail("usage: runner interp|aot CODE_HEX DATA_HEX|- GAS SAMPLES")
	}
	code, err := hex.DecodeString(os.Args[2])
	if err != nil {
		fail(err.Error())
	}
	// A dash reads calldata hex from stdin, avoiding the OS argument size limit.
	dataHex := os.Args[3]
	if dataHex == "-" {
		data, err := io.ReadAll(os.Stdin)
		if err != nil {
			fail(err.Error())
		}
		dataHex = strings.TrimSpace(string(data))
	}
	input, err := hex.DecodeString(dataHex)
	if err != nil {
		fail(err.Error())
	}
	gas, err := strconv.ParseUint(os.Args[4], 0, 64)
	if err != nil || gas > 1<<24 {
		fail("gas outside supported range [0, 2^24]")
	}
	count, err := strconv.Atoi(os.Args[5])
	if err != nil || count < 1 || count > 100000 {
		fail("invalid sample count")
	}
	base := uint64(21000)
	var tokens uint64
	for _, v := range input {
		if v == 0 {
			tokens++
		} else {
			tokens += 4
		}
	}
	intrinsic, floor := base+4*tokens, base+10*tokens
	if gas < floor {
		fail("intrinsic gas or calldata floor exceeds gas limit")
	}
	p := Decode(code)
	var f Frame
	run := f.Run
	if os.Args[1] == "aot" {
		fn := native[string(code)]
		if fn == nil {
			fail("runtime bytecode has no compiled entry")
		}
		run = func(p *Program, input []byte, gas uint64) Status {
			f.reset(p, input, gas)
			s := fn(&f)
			if s == Fault || s == Unsupported {
				f.gas = 0
			}
			return s
		}
	} else if os.Args[1] != "interp" {
		fail("unknown execution mode")
	}
	s := run(p, input, gas-intrinsic)
	if s == Unsupported {
		// Let compare.py tell a matching rejection from a crash.
		fmt.Printf("{\"unsupported_opcode\":%d,\"unsupported_pc\":%d}\n", code[f.unsupportedPC], f.unsupportedPC)
		fail(fmt.Sprintf("unsupported opcode 0x%02x at bytecode PC %d", code[f.unsupportedPC], f.unsupportedPC))
	}
	output := append([]byte(nil), f.output...)
	used := max(floor, gas-f.gas)
	samples := make([]int64, count)
	for i := -20; i < count; i++ {
		start := time.Now()
		result := run(p, input, gas-intrinsic)
		elapsed := time.Since(start).Nanoseconds()
		if result != s || max(floor, gas-f.gas) != used || !bytes.Equal(f.output, output) {
			fail("non-deterministic result")
		}
		if i >= 0 {
			samples[i] = elapsed
		}
	}
	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	median := samples[count/2]
	if count%2 == 0 {
		lower := samples[count/2-1]
		median = lower + (median-lower)/2
	}
	fmt.Printf("{\"success\":%t,\"status_code\":%d,\"gas_used\":%d,\"frame_gas_used\":%d,\"output_hex\":\"0x%s\",\"median_ns\":%d}\n", s == Success, s, used, gas-intrinsic-f.gas, hex.EncodeToString(output), median)
}
