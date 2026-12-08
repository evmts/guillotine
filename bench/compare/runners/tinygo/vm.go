package main

import (
	"hash"

	"github.com/holiman/uint256"
	"golang.org/x/crypto/sha3"
)

type Word = uint256.Int
type Status byte

const (
	Running Status = iota
	Success
	Reverted
	Fault
	Unsupported
)

type instruction struct {
	pc, next int
	op       byte
	imm      Word
}
type Program struct {
	code   []byte
	ops    []instruction
	labels map[int]int
}

func Decode(code []byte) *Program {
	p := &Program{code: code, labels: make(map[int]int)}
	for pc := 0; pc < len(code); {
		op := code[pc]
		i := instruction{pc: pc, next: pc + 1, op: op}
		if op >= 0x60 && op <= 0x7f {
			n := int(op - 0x5f)
			var data [32]byte
			copy(data[:n], code[pc+1:])
			i.imm.SetBytes(data[:n])
			i.next += n
		}
		if op == 0x5b {
			p.labels[pc] = len(p.ops)
		}
		p.ops = append(p.ops, i)
		pc = i.next
	}
	return p
}

type Frame struct {
	unsupportedPC            int
	stack                    [1024]Word
	sp                       int
	gas                      uint64
	mem, input, code, output []byte
	small                    [16]Word
	occupied                 uint16
	transient                map[Word]Word
	hasher                   hash.Hash
	digest                   [32]byte
}

func (f *Frame) reset(p *Program, input []byte, gas uint64) {
	f.gas, f.sp = gas, 0
	f.input, f.code, f.output = input, p.code, nil
	f.mem = f.mem[:0]
	f.occupied = 0
	clear(f.transient)
}

func (f *Frame) charge(cost uint64) bool {
	if cost > f.gas {
		return false
	}
	f.gas -= cost
	return true
}

// info describes the fixed charge, required input depth and net stack change.
func info(op byte) (uint64, int, int, bool) {
	switch {
	case op == 0x00:
		return 0, 0, 0, true
	case op == 1 || op == 3 || op >= 0x10 && op <= 0x14 || op >= 0x16 && op <= 0x18 || op >= 0x1a && op <= 0x1d:
		return 3, 2, -1, true
	case op >= 2 && op <= 7 || op == 0x0b:
		return 5, 2, -1, true
	case op == 8 || op == 9:
		return 8, 3, -2, true
	case op == 0x0a:
		return 10, 2, -1, true
	case op == 0x15 || op == 0x19:
		return 3, 1, 0, true
	case op == 0x1e:
		return 5, 1, 0, true
	case op == 0x20:
		return 30, 2, -1, true
	case op == 0x34 || op == 0x36 || op == 0x38 || op == 0x3d || op >= 0x58 && op <= 0x5a || op == 0x5f:
		return 2, 0, 1, true
	case op == 0x35 || op == 0x51:
		return 3, 1, 0, true
	case op == 0x37 || op == 0x39 || op == 0x5e:
		return 3, 3, -3, true
	case op == 0x50:
		return 2, 1, -1, true
	case op == 0x52 || op == 0x53:
		return 3, 2, -2, true
	case op == 0x56:
		return 8, 1, -1, true
	case op == 0x57:
		return 10, 2, -2, true
	case op == 0x5b:
		return 1, 0, 0, true
	case op == 0x5c:
		return 100, 1, 0, true
	case op == 0x5d:
		return 100, 2, -2, true
	case op >= 0x60 && op <= 0x7f:
		return 3, 0, 1, true
	case op >= 0x80 && op <= 0x8f:
		return 3, int(op - 0x7f), 1, true
	case op >= 0x90 && op <= 0x9f:
		return 3, int(op - 0x8e), 0, true
	case op == 0xf3 || op == 0xfd:
		return 0, 2, -2, true
	case op == 0xfe:
		return 0, 0, 0, true
	default:
		return 0, 0, 0, false
	}
}

func flag(v bool) Word {
	if v {
		return Word{1}
	}
	return Word{}
}
func shift(n *Word) uint {
	if n.GtUint64(255) {
		return 256
	}
	return uint(n[0])
}

func (f *Frame) alu(op byte, t, b *Word) {
	switch op {
	case 1:
		b.Add(t, b)
	case 2:
		b.Mul(t, b)
	case 3:
		b.Sub(t, b)
	case 4:
		b.Div(t, b)
	case 5:
		b.SDiv(t, b)
	case 6:
		b.Mod(t, b)
	case 7:
		b.SMod(t, b)
	case 0x0b:
		b.ExtendSign(b, t)
	case 0x10:
		*b = flag(t.Lt(b))
	case 0x11:
		*b = flag(t.Gt(b))
	case 0x12:
		*b = flag(t.Slt(b))
	case 0x13:
		*b = flag(t.Sgt(b))
	case 0x14:
		*b = flag(*t == *b)
	case 0x16:
		b.And(t, b)
	case 0x17:
		b.Or(t, b)
	case 0x18:
		b.Xor(t, b)
	case 0x1a:
		b.Byte(t)
	case 0x1b:
		b.Lsh(b, shift(t))
	case 0x1c:
		b.Rsh(b, shift(t))
	case 0x1d:
		b.SRsh(b, shift(t))
	}
}

func (f *Frame) Run(p *Program, input []byte, gas uint64) Status {
	f.reset(p, input, gas)
	for ip := 0; ip < len(p.ops); {
		i := &p.ops[ip]
		cost, need, delta, ok := info(i.op)
		if !ok {
			f.unsupportedPC = i.pc
			f.gas = 0
			return Unsupported
		}
		if f.sp < need || f.sp+delta > 1024 || !f.charge(cost) {
			f.gas = 0
			return Fault
		}
		if i.op == 0x56 || i.op == 0x57 {
			dest := f.stack[f.sp-1]
			f.sp += delta
			if i.op == 0x56 || !f.stack[f.sp].IsZero() {
				label, ok := p.labels[int(dest[0])]
				if !dest.LtUint64(uint64(len(p.code))) || !ok {
					f.gas = 0
					return Fault
				}
				ip = label
				continue
			}
		} else {
			s := f.step(i.op, i.pc, &i.imm)
			if s != Running {
				if s == Fault || s == Unsupported {
					f.gas = 0
				}
				return s
			}
			f.sp += delta
		}
		ip++
	}
	return Success
}

// step runs after stack and fixed gas checks. The caller applies the stack delta.
func (f *Frame) step(op byte, pc int, imm *Word) Status {
	sp := f.sp
	switch {
	case op == 0:
		return Success
	case op >= 0x5f && op <= 0x7f:
		f.stack[sp] = *imm
	case op >= 0x80 && op <= 0x8f:
		f.stack[sp] = f.stack[sp-int(op-0x7f)]
	case op >= 0x90 && op <= 0x9f:
		idx := sp - int(op-0x8e)
		f.stack[sp-1], f.stack[idx] = f.stack[idx], f.stack[sp-1]
	case op == 8 || op == 9:
		t, b, m := &f.stack[sp-1], &f.stack[sp-2], &f.stack[sp-3]
		if op == 8 {
			m.AddMod(t, b, m)
		} else {
			m.MulMod(t, b, m)
		}
	case op == 0x0a:
		t, b := &f.stack[sp-1], &f.stack[sp-2]
		if !f.charge(uint64(b.ByteLen()) * 50) {
			return Fault
		}
		b.Exp(t, b)
	case op == 0x15:
		f.stack[sp-1] = flag(f.stack[sp-1].IsZero())
	case op == 0x19:
		f.stack[sp-1].Not(&f.stack[sp-1])
	case op == 0x1e:
		f.stack[sp-1] = Word{uint64(256 - f.stack[sp-1].BitLen())}
	case op >= 1 && op <= 0x1d:
		f.alu(op, &f.stack[sp-1], &f.stack[sp-2])
	case op == 0x34 || op == 0x3d:
		f.stack[sp] = Word{} // zero-value entry frame, no child calls
	case op == 0x35:
		t := &f.stack[sp-1]
		if t.GtUint64(uint64(len(f.input))) {
			*t = Word{}
			break
		}
		var word [32]byte
		copy(word[:], f.input[t[0]:])
		t.SetBytes32(word[:])
	case op == 0x36:
		f.stack[sp] = Word{uint64(len(f.input))}
	case op == 0x38:
		f.stack[sp] = Word{uint64(len(f.code))}
	case op == 0x58:
		f.stack[sp] = Word{uint64(pc)}
	case op == 0x59:
		f.stack[sp] = Word{uint64(len(f.mem))}
	case op == 0x5a:
		f.stack[sp] = Word{f.gas}
	case op == 0x50 || op == 0x5b:
	case op == 0x5c:
		f.stack[sp-1] = f.loadTransient(f.stack[sp-1])
	case op == 0x5d:
		f.storeTransient(f.stack[sp-1], f.stack[sp-2])
	case op == 0xfe:
		return Fault
	default:
		return f.memory(op)
	}
	return Running
}

func memoryCost(words uint64) uint64 { return 3*words + words*words/512 }

// The runner bounds gas to 2^24, so every affordable expansion fits below 4 MiB.
// Reject huge 256-bit addresses before conversion or allocation.
func (f *Frame) region(off, size *Word) (int, int, bool) {
	if size.IsZero() {
		return 0, 0, true
	}
	const limit = 4 << 20
	if off.GtUint64(limit) || size.GtUint64(limit) || off[0]+size[0] > limit {
		return 0, 0, false
	}
	end := int(off[0] + size[0])
	return int(off[0]), end, f.grow(end)
}
func (f *Frame) grow(end int) bool {
	if end > len(f.mem) {
		words := (end + 31) / 32
		if !f.charge(memoryCost(uint64(words)) - memoryCost(uint64(len(f.mem)/32))) {
			return false
		}
		n := words * 32
		if n <= cap(f.mem) {
			old := len(f.mem)
			f.mem = f.mem[:n]
			clear(f.mem[old:])
		} else {
			f.mem = append(f.mem, make([]byte, n-len(f.mem))...)
		}
	}
	return true
}

func (f *Frame) memory(op byte) Status {
	top := &f.stack[f.sp-1]
	var size Word
	switch op {
	case 0x51, 0x52:
		size = Word{32}
	case 0x53:
		size = Word{1}
	case 0x20, 0xf3, 0xfd:
		size = f.stack[f.sp-2]
	case 0x37, 0x39, 0x5e:
		size = f.stack[f.sp-3]
	default:
		return Unsupported
	}
	start, end, ok := f.region(top, &size)
	if !ok {
		return Fault
	}
	switch op {
	case 0x51:
		top.SetBytes32(f.mem[start:end])
	case 0x52:
		f.stack[f.sp-2].WriteToSlice(f.mem[start:end])
	case 0x53:
		f.mem[start] = byte(f.stack[f.sp-2][0])
	case 0xf3, 0xfd:
		f.output = f.mem[start:end]
		if op == 0xfd {
			return Reverted
		}
		return Success
	case 0x20:
		if !f.charge(6 * ((size[0] + 31) / 32)) {
			return Fault
		}
		if f.hasher == nil {
			f.hasher = sha3.NewLegacyKeccak256()
		}
		f.hasher.Reset()
		// hash.Hash guarantees Write accepts all bytes and returns a nil error.
		f.hasher.Write(f.mem[start:end])
		f.stack[f.sp-2].SetBytes32(f.hasher.Sum(f.digest[:0]))
	default:
		if !f.charge(3 * ((size[0] + 31) / 32)) {
			return Fault
		}
		src := &f.stack[f.sp-2]
		if op == 0x5e {
			from, to, ok := f.region(src, &size)
			if !ok {
				return Fault
			}
			copy(f.mem[start:end], f.mem[from:to])
		} else {
			data := f.input
			if op == 0x39 {
				data = f.code
			}
			n := 0
			if src.LtUint64(uint64(len(data))) {
				n = copy(f.mem[start:end], data[src[0]:])
			}
			clear(f.mem[start+n : end])
		}
	}
	return Running
}

// The occupancy bits invalidate the previous call's small integer slots.
func (f *Frame) loadTransient(key Word) Word {
	if key.LtUint64(uint64(len(f.small))) {
		if f.occupied&(1<<key[0]) != 0 {
			return f.small[key[0]]
		}
		return Word{}
	}
	return f.transient[key]
}
func (f *Frame) storeTransient(key, value Word) {
	if key.LtUint64(uint64(len(f.small))) {
		f.small[key[0]] = value
		f.occupied |= 1 << key[0]
		return
	}
	if f.transient == nil {
		f.transient = make(map[Word]Word)
	}
	f.transient[key] = value
}
