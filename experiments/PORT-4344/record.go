package main

import (
	"encoding/binary"
	"errors"

	"github.com/holiman/uint256"
)

// A step record is the engine-neutral description of one instruction, taken
// immediately before it executes:
//
//	pc u32 | gas u64 | stackLen u32 | depth u16 | op u8 | operands u8 | operand words, top first
//
// The operands are every stack word the instruction reads, and never fewer than
// the top two. A wrong stack word is therefore seen no later than the step that
// consumes it. Memory is not recorded: a wrong byte is seen when it reaches the
// stack, a callee, a log, the return data or the post-state.
const (
	recHeader  = 20
	chunkSteps = 4096
)

var errStopped = errors.New("stopped by comparator")

// operands[op] is how many words of the stack are recorded for op.
var operands = func() (t [256]uint8) {
	for i := range t {
		t[i] = 2
	}
	for _, op := range []int{0x08, 0x09, 0x37, 0x39, 0x3e, 0x5e, 0xf0} { // ADDMOD MULMOD *COPY MCOPY CREATE
		t[op] = 3
	}
	t[0x3c], t[0xf5] = 4, 4 // EXTCODECOPY, CREATE2
	t[0xf4], t[0xfa] = 6, 6 // DELEGATECALL, STATICCALL
	t[0xf1], t[0xf2] = 7, 7 // CALL, CALLCODE
	for i := 0; i < 16; i++ {
		t[0x80+i] = uint8(max(2, i+1)) // DUPn
		t[0x90+i] = uint8(i + 2)       // SWAPn
	}
	for i := 0; i < 5; i++ {
		t[0xa0+i] = uint8(i + 2) // LOGn
	}
	return
}()

// mark records which contract is executing from a given step on.
type mark struct {
	at   int
	addr [20]byte
}

type chunk struct {
	first uint64 // index of the first step
	n     int
	buf   []byte
	base  [20]byte // executing contract when the chunk starts
	marks []mark
}

// sink batches the records of one engine. Chunks are recycled, so memory does not
// grow with the length of the execution.
type sink struct {
	out, free chan *chunk
	quit      <-chan struct{}
	cur       *chunk
	steps     uint64
	depth     int
	addr      [20]byte

	// raw, when set, receives the steps with their whole stack instead of recording them.
	raw func(pc uint64, op byte, gas uint64, depth int, stack []uint256.Int)
}

// The comparator holds one chunk back for context, so three is the minimum.
const chunksPerSink = 4

func newSink(quit <-chan struct{}) *sink {
	s := &sink{out: make(chan *chunk, chunksPerSink), free: make(chan *chunk, chunksPerSink), quit: quit}
	for i := 0; i < chunksPerSink; i++ {
		s.free <- &chunk{buf: make([]byte, 0, chunkSteps*96)}
	}
	s.next()
	return s
}

func (s *sink) next() {
	select {
	case c := <-s.free:
		c.first, c.n, c.buf, c.marks, c.base = s.steps, 0, c.buf[:0], c.marks[:0], s.addr
		s.cur = c
	case <-s.quit:
		panic(errStopped)
	}
}

func (s *sink) flush() {
	select {
	case s.out <- s.cur:
	case <-s.quit:
		panic(errStopped)
	}
	s.cur = nil
}

func (s *sink) close() {
	if s.cur != nil && s.cur.n > 0 {
		s.flush()
	}
	close(s.out)
}

func (s *sink) enter(depth int, addr [20]byte) {
	s.depth, s.addr = depth, addr
	if s.raw != nil {
		return
	}
	s.cur.marks = append(s.cur.marks, mark{s.cur.n, addr})
}

func (s *sink) step(pc uint64, op byte, gas uint64, depth int, stack []uint256.Int) {
	if s.raw != nil {
		s.raw(pc, op, gas, depth, stack)
		s.steps++
		return
	}
	k := min(int(operands[op]), len(stack))
	c := s.cur
	at := len(c.buf)
	need := at + recHeader + 32*k
	if need > cap(c.buf) {
		c.buf = append(c.buf, make([]byte, 32*20*64)...)
	}
	c.buf = c.buf[:need]
	b := c.buf[at:]
	binary.LittleEndian.PutUint32(b, uint32(pc))
	binary.LittleEndian.PutUint64(b[4:], gas)
	binary.LittleEndian.PutUint32(b[12:], uint32(len(stack)))
	binary.LittleEndian.PutUint16(b[16:], uint16(depth))
	b[18], b[19] = op, byte(k)
	b = b[recHeader:]
	for i := 0; i < k; i++ {
		w := &stack[len(stack)-1-i]
		binary.LittleEndian.PutUint64(b, w[0])
		binary.LittleEndian.PutUint64(b[8:], w[1])
		binary.LittleEndian.PutUint64(b[16:], w[2])
		binary.LittleEndian.PutUint64(b[24:], w[3])
		b = b[32:]
	}
	s.steps++
	if c.n++; c.n == chunkSteps {
		s.flush()
		s.next()
	}
}

// Step is a decoded record.
type Step struct {
	Index    uint64   `json:"step"`
	Contract string   `json:"contract,omitempty"`
	Depth    int      `json:"depth"`
	PC       uint64   `json:"pc"`
	Op       string   `json:"op"`
	Gas      uint64   `json:"gas"`
	StackLen int      `json:"stack_len"`
	Operands []string `json:"operands"`
}

// recAt returns the record starting at off and the offset after it.
func (c *chunk) recAt(off int) ([]byte, int) {
	end := off + recHeader + 32*int(c.buf[off+19])
	return c.buf[off:end], end
}

func (c *chunk) contractAt(i int) [20]byte {
	a := c.base
	for _, m := range c.marks {
		if m.at > i {
			break
		}
		a = m.addr
	}
	return a
}

// decode returns records [from, to) of the chunk.
func (c *chunk) decode(from, to int, addrs bool) (out []Step) {
	off := 0
	for i := 0; i < min(to, c.n); i++ {
		r, end := c.recAt(off)
		off = end
		if i < from {
			continue
		}
		s := Step{
			Index:    c.first + uint64(i),
			PC:       uint64(binary.LittleEndian.Uint32(r)),
			Gas:      binary.LittleEndian.Uint64(r[4:]),
			StackLen: int(binary.LittleEndian.Uint32(r[12:])),
			Depth:    int(binary.LittleEndian.Uint16(r[16:])),
			Op:       opName(r[18]),
		}
		if addrs {
			s.Contract = hexBytes(addr20(c.contractAt(i)))
		}
		for w := r[recHeader:]; len(w) > 0; w = w[32:] {
			v := uint256.Int{binary.LittleEndian.Uint64(w), binary.LittleEndian.Uint64(w[8:]),
				binary.LittleEndian.Uint64(w[16:]), binary.LittleEndian.Uint64(w[24:])}
			s.Operands = append(s.Operands, v.Hex())
		}
		out = append(out, s)
	}
	return out
}
