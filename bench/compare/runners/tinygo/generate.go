//go:build generator

package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"os"
	"sort"
	"strings"
)

// A block tracks the stack relative to its entry height. PUSH, DUP and SWAP
// change only operand names. Materialize live words before leaving the block
// or invoking an operation that observes frame memory.
type block struct {
	*bytes.Buffer
	values         map[int]string
	constants      map[string]Word
	height, serial int
}

func slot(offset int) string                     { return fmt.Sprintf("f.stack[base%+d]", offset) }
func (b *block) line(format string, args ...any) { fmt.Fprintf(b.Buffer, format+"\n", args...) }
func (b *block) temp(expression string) string {
	b.serial++
	name := fmt.Sprintf("v%d", b.serial)
	// A subsequent POP may make a bytecode result dead.
	b.line("%s := %s; _ = %s", name, expression, name)
	return name
}
func (b *block) get(offset int) string {
	if v, ok := b.values[offset]; ok {
		return v
	}
	v := b.temp(slot(offset))
	b.values[offset] = v
	return v
}
func (b *block) pop() string   { b.height--; v := b.get(b.height); delete(b.values, b.height); return v }
func (b *block) push(v string) { b.values[b.height] = v; b.height++ }
func (b *block) flush() {
	var offsets []int
	for k := range b.values {
		if k < b.height {
			offsets = append(offsets, k)
		}
	}
	sort.Ints(offsets)
	for _, k := range offsets {
		b.line("%s = %s", slot(k), b.values[k])
	}
	clear(b.values)
	b.line("f.sp=base%+d", b.height)
}

var binaryMethod = map[byte]string{1: "Add", 2: "Mul", 3: "Sub", 4: "Div", 5: "SDiv", 6: "Mod", 7: "SMod", 0x16: "And", 0x17: "Or", 0x18: "Xor"}
var compareMethod = map[byte]string{0x10: "Lt", 0x11: "Gt", 0x12: "Slt", 0x13: "Sgt"}

// Lower known memory ranges directly while retaining the expansion charge.
func (b *block) fixedMemory(op byte) bool {
	if op != 0x51 && op != 0x52 && op != 0x53 && op != 0x5e {
		return false
	}
	small := func(depth int) (int, bool) {
		w, ok := b.constants[b.values[b.height-depth]]
		return int(w[0]), ok && w.LtUint64(4<<20)
	}
	start, ok := small(1)
	if !ok {
		return false
	}
	width := 32
	src := 0
	if op == 0x53 {
		width = 1
	}
	if op == 0x5e {
		src, ok = small(2)
		if !ok {
			return false
		}
		width, ok = small(3)
		if !ok {
			return false
		}
	}
	end := start + width
	extent := max(end, src+width)
	if extent > 4<<20 {
		return false
	}
	b.pop()
	if width > 0 {
		b.line("if len(f.mem)<%d && !f.grow(%d) {return Fault}", extent, extent)
	}
	switch op {
	case 0x51:
		v := b.temp("Word{}")
		b.line("%s.SetBytes32(f.mem[%d:%d])", v, start, end)
		b.push(v)
	case 0x52:
		b.line("%s.WriteToSlice(f.mem[%d:%d])", b.pop(), start, end)
	case 0x53:
		b.line("f.mem[%d]=byte(%s[0])", start, b.pop())
	case 0x5e:
		b.pop()
		b.pop()
		if width > 0 {
			b.line("if !f.charge(%d) {return Fault}", 3*((width+31)/32))
			b.line("copy(f.mem[%d:%d],f.mem[%d:%d])", start, end, src, src+width)
		}
	}
	return true
}

func (b *block) emit(i instruction, p *Program, prev *instruction) {
	op := i.op
	if b.fixedMemory(op) {
		return
	}
	switch {
	case op == 0:
		b.line("return Success")
	case op >= 0x5f && op <= 0x7f:
		w := i.imm
		v := b.temp(fmt.Sprintf("Word{%d,%d,%d,%d}", w[0], w[1], w[2], w[3]))
		b.constants[v] = w
		b.push(v)
	case op >= 0x80 && op <= 0x8f:
		b.push(b.get(b.height - int(op-0x7f)))
	case op >= 0x90 && op <= 0x9f:
		top, other := b.height-1, b.height-int(op-0x8e)
		b.values[top], b.values[other] = b.get(other), b.get(top)
	case op == 0x50:
		b.pop()
	case op == 0x5b:
	case binaryMethod[op] != "":
		t, s := b.pop(), b.pop()
		v := b.temp("Word{}")
		divisor, known := b.constants[s]
		if op == 4 && known && divisor.IsUint64() && divisor[0] > 0 && divisor[0] <= 0xffffffff {
			// Each remainder fits 32 bits, so the next base-2^32 digit fits uint64.
			rem := b.temp("uint64(0)")
			for limb := 3; limb >= 0; limb-- {
				for _, shift := range []int{32, 0} {
					partial := b.temp(fmt.Sprintf("(%s << 32) | uint64(uint32(%s[%d] >> %d))", rem, t, limb, shift))
					b.line("%s[%d] |= (%s / %d) << %d", v, limb, partial, divisor[0], shift)
					b.line("%s = %s %% %d", rem, partial, divisor[0])
				}
			}
		} else {
			b.line("%s.%s(&%s,&%s)", v, binaryMethod[op], t, s)
		}
		b.push(v)
	case compareMethod[op] != "":
		t, s := b.pop(), b.pop()
		b.push(b.temp(fmt.Sprintf("flag(%s.%s(&%s))", t, compareMethod[op], s)))
	case op == 0x14:
		t, s := b.pop(), b.pop()
		b.push(b.temp("flag(" + t + "==" + s + ")"))
	case op == 0x15:
		b.push(b.temp("flag(" + b.pop() + ".IsZero())"))
	case op == 0x5c:
		key := b.pop()
		b.push(b.temp("f.loadTransient(" + key + ")"))
	case op == 0x5d:
		key, value := b.pop(), b.pop()
		b.line("f.storeTransient(%s,%s)", key, value)
	case op == 0x56 || op == 0x57:
		dest := b.pop()
		cond := ""
		if op == 0x57 {
			cond = b.pop()
		}
		b.flush()
		if cond != "" {
			b.line("if !%s.IsZero() {", cond)
		}
		if prev != nil && prev.op >= 0x5f && prev.op <= 0x7f {
			pc := prev.imm[0]
			if _, ok := p.labels[int(pc)]; prev.imm.LtUint64(uint64(len(p.code))) && ok {
				b.line("goto L%d", pc)
			} else {
				b.line("return Fault")
			}
		} else {
			b.line("if !%s.IsUint64() {return Fault}; target=%s[0];goto dispatch", dest, dest)
		}
		if cond != "" {
			b.line("}")
		}
	default:
		b.flush()
		b.line("if s:=f.step(%d,%d,nil);s!=Running{return s}", op, i.pc)
		_, _, delta, _ := info(op)
		b.height += delta
	}
}

func endBlock(op byte) bool {
	// GAS must observe its precise position in the charge sequence.
	return op == 0 || op == 0x56 || op == 0x57 || op == 0x5a || op == 0xf3 || op == 0xfd || op == 0xfe
}

// Specialize heights only when all reachable jumps have static destinations
// and all predecessors agree. Otherwise keep the runtime stack guards.
func entryHeights(p *Program) map[int]int {
	heights := map[int]int{0: 0}
	queue := []int{0}
	for len(queue) > 0 {
		ip := queue[len(queue)-1]
		queue = queue[:len(queue)-1]
		if ip >= len(p.ops) {
			continue
		}
		i := p.ops[ip]
		_, need, delta, ok := info(i.op)
		height := heights[ip] + delta
		if !ok || heights[ip] < need || height > 1024 || i.op == 0 || i.op == 0xf3 || i.op == 0xfd || i.op == 0xfe {
			continue
		}
		edges := [2]int{ip + 1, -1}
		if i.op == 0x56 || i.op == 0x57 {
			if ip == 0 || p.ops[ip-1].op < 0x5f || p.ops[ip-1].op > 0x7f {
				return nil
			}
			if i.op == 0x56 {
				edges[0] = -1
			}
			dest := p.ops[ip-1].imm
			if target, ok := p.labels[int(dest[0])]; dest.LtUint64(uint64(len(p.code))) && ok {
				edges[1] = target
			}
		}
		for _, edge := range edges {
			if edge < 0 {
				continue
			}
			if prior, ok := heights[edge]; ok {
				if prior != height {
					return nil
				}
				continue
			}
			heights[edge] = height
			queue = append(queue, edge)
		}
	}
	return heights
}
func compile(out *bytes.Buffer, code []byte, index int) {
	p := Decode(code)
	heights := entryHeights(p)
	fmt.Fprintf(out, "func init(){ native[%q]=contract%d }\nfunc contract%d(f *Frame) Status {\nvar target uint64; goto entry\ndispatch: switch target {\n", string(code), index, index)
	for _, i := range p.ops {
		if i.op == 0x5b {
			fmt.Fprintf(out, "case %d: goto L%d\n", i.pc, i.pc)
		}
	}
	fmt.Fprintln(out, "default: return Fault };entry: if false {goto dispatch}")
	for start := 0; start < len(p.ops); {
		end := start
		var gas uint64
		need, peak, height := 0, 0, 0
		for end < len(p.ops) {
			op := p.ops[end].op
			if end > start && op == 0x5b {
				break
			}
			cost, inputs, delta, ok := info(op)
			if !ok && end > start {
				break
			}
			need = max(need, inputs-height)
			height += delta
			peak = max(peak, height)
			gas += cost
			end++
			if !ok || endBlock(op) {
				break
			}
		}
		if p.ops[start].op == 0x5b {
			fmt.Fprintf(out, "L%d:\n", p.ops[start].pc)
		}
		b := block{Buffer: out, values: make(map[int]string), constants: make(map[string]Word)}
		if h, ok := heights[start]; ok {
			b.line("{base:=%d; _=base", h)
		} else {
			b.line("{base:=f.sp; _=base")
		}
		if _, _, _, ok := info(p.ops[start].op); !ok {
			b.line("f.unsupportedPC=%d;return Unsupported", p.ops[start].pc)
		} else {
			b.line("if base<%d || base>%d || !f.charge(%d) {return Fault}", need, 1024-peak, gas)
			for j := start; j < end; j++ {
				var prev *instruction
				if j > start {
					prev = &p.ops[j-1]
				}
				b.emit(p.ops[j], p, prev)
			}
			last := p.ops[end-1].op
			if !endBlock(last) || last == 0x5a {
				b.flush()
			}
		}
		b.line("}")
		start = end
	}
	fmt.Fprintln(out, "return Success }")
}

// Accept only runtime bytecode. The generator never sees calldata, gas or results.
func main() {
	var out bytes.Buffer
	fmt.Fprintln(&out, "// Code generated from EVM bytecode.\npackage main")
	seen := make(map[string]bool)
	for j, s := range os.Args[1:] {
		code, err := hex.DecodeString(strings.TrimPrefix(s, "0x"))
		if err != nil {
			panic(err)
		}
		if !seen[string(code)] {
			compile(&out, code, j)
			seen[string(code)] = true
		}
	}
	if _, err := os.Stdout.Write(out.Bytes()); err != nil {
		panic(err)
	}
}
