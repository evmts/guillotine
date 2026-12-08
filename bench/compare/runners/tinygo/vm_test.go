package main

import (
	"bytes"
	"testing"
)

func TestExecution(t *testing.T) {
	cases := []struct {
		name   string
		code   []byte
		gas    uint64
		status Status
		left   uint64
		output []byte
	}{
		{"implicit stop", nil, 0, Success, 0, nil},
		{"push padding", []byte{0x61, 0x01}, 3, Success, 0, nil},
		{"underflow", []byte{0x01}, 100, Fault, 0, nil},
		{"out of gas", []byte{0x5f}, 1, Fault, 0, nil},
		{"jump into push", []byte{0x60, 4, 0x56, 0x60, 0x5b}, 80, Fault, 0, nil},
		{"untaken wide jump", append(append([]byte{0x5f, 0x7f}, bytes.Repeat([]byte{0xff}, 32)...), 0x57), 15, Success, 0, nil},
		{"zero length wide return", append(append([]byte{0x5f, 0x7f}, bytes.Repeat([]byte{0xff}, 32)...), 0xf3), 20, Success, 15, nil},
		{"revert", []byte{0x5f, 0x5f, 0xfd}, 7, Reverted, 3, nil},
		{"unsupported host operation", []byte{0x54}, 200, Unsupported, 0, nil},
		{"operand order", []byte{0x60, 5, 0x60, 9, 0x03, 0x5f, 0x53, 0x60, 1, 0x5f, 0xf3}, 40, Success, 18, []byte{4}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var f Frame
			s := f.Run(Decode(c.code), nil, c.gas)
			if s != c.status || f.gas != c.left || !bytes.Equal(f.output, c.output) {
				t.Fatalf("status %d gas %d output %x", s, f.gas, f.output)
			}
		})
	}
}

func TestTransientResetAndKeys(t *testing.T) {
	var f Frame
	for _, key := range []Word{{}, {15}, {16}, {0, 1}} {
		f.storeTransient(key, Word{23})
		if got := f.loadTransient(key); got != (Word{23}) {
			t.Fatal(key, got)
		}
	}
	f.reset(Decode(nil), nil, 1000)
	for _, key := range []Word{{}, {15}, {16}, {0, 1}} {
		if got := f.loadTransient(key); got != (Word{}) {
			t.Fatal(key, got)
		}
	}
}

func TestStackLimitAndMemoryReuse(t *testing.T) {
	var f Frame
	if s := f.Run(Decode(bytes.Repeat([]byte{0x5f}, 1024)), nil, 2048); s != Success {
		t.Fatal(s)
	}
	if s := f.Run(Decode(bytes.Repeat([]byte{0x5f}, 1025)), nil, 2050); s != Fault {
		t.Fatal(s)
	}
	store := Decode([]byte{0x60, 0xaa, 0x5f, 0x53})
	if s := f.Run(store, nil, 100); s != Success {
		t.Fatal(s)
	}
	read := Decode([]byte{0x60, 1, 0x5f, 0xf3})
	if s := f.Run(read, nil, 100); s != Success || !bytes.Equal(f.output, []byte{0}) {
		t.Fatal(s, f.output)
	}
}
