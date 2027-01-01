package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/state"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/params"
)

type fixture struct {
	bundle  *Bundle
	archive *Archive
	end     *world
}

// The bundle goes through JSON, so the tests read what a user would load.
var small6 = sync.OnceValues(func() (*fixture, error) {
	b, err := generate(7, 6, 120, "mixed")
	if err != nil {
		return nil, err
	}
	data, err := json.Marshal(b)
	if err != nil {
		return nil, err
	}
	b = new(Bundle)
	if err := json.Unmarshal(data, b); err != nil {
		return nil, err
	}
	if err := b.check(); err != nil {
		return nil, err
	}
	a, end, err := record(b, false)
	return &fixture{b, a, end}, err
})

func setup(t *testing.T) *fixture {
	t.Helper()
	f, err := small6()
	if err != nil {
		t.Fatal(err)
	}
	return f
}

func geths(a *Archive) func() Engine { return func() Engine { return newGeth(a.Codes) } }

// The oracle is one uninterrupted geth StateDB over every block, the way the
// current runner works. It shares no per-step state handling with record.
func TestCapsulesMatchUninterruptedGeth(t *testing.T) {
	f := setup(t)
	first := newWorld(f.bundle.Hashes)
	for _, s := range f.archive.Steps {
		for _, acc := range s.Accounts {
			if _, ok := first.accounts[acc.Addr]; !ok {
				first.accounts[acc.Addr] = acc
			}
		}
		for _, slot := range s.Slots {
			if _, ok := first.slots[slot.SlotID]; !ok {
				first.slots[slot.SlotID] = slot.Value
			}
		}
	}
	// Account.CodeHash is enough here; created code lives in the StateDB.
	db, err := state.NewWithReader(types.EmptyRootHash, state.NewDatabaseForTesting(), &recorder{src: first, codes: f.archive.Codes})
	if err != nil {
		t.Fatal(err)
	}
	i := 0
	err = eachStep(f.bundle, func(env *Env, s *Step) error {
		evm := vm.NewEVM(blockContext(env, func(n uint64) common.Hash { return f.bundle.Hashes[n] }), db, params.MainnetChainConfig, vm.Config{})
		got, err := gethStep(evm, db, env, s)
		if err != nil {
			return err
		}
		want := f.archive.Steps[i].Want
		i++
		for _, acc := range want.Accounts {
			if post := gethAccount(db, acc.Addr); !post.same(acc) {
				return fmt.Errorf("account %s: %+v, capsule says %+v", acc.Addr, post, acc)
			}
		}
		for _, slot := range want.Slots {
			if v := db.GetState(slot.Addr, slot.Key); v != slot.Value {
				return fmt.Errorf("slot %s[%s]: %s, capsule says %s", slot.Addr, slot.Key, v, slot.Value)
			}
		}
		want.Accounts, want.Slots = nil, nil
		if d := compare(&want, got); len(d) > 0 {
			return fmt.Errorf("%+v", d)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	for addr, acc := range f.end.accounts {
		if post := gethAccount(db, addr); !post.same(acc) {
			t.Fatalf("final account %s: %+v, want %+v", addr, acc, post)
		}
	}
	for id, value := range f.end.slots {
		if post := db.GetState(id.Addr, id.Key); post != value {
			t.Fatalf("final slot %v: %s, want %s", id, value, post)
		}
	}
}

func TestEnginesAgreeOnEveryCapsule(t *testing.T) {
	f := setup(t)
	for name, build := range map[string]func() Engine{
		"geth": geths(f.archive),
		"gevm": func() Engine { return newGevm(f.archive.Codes) },
	} {
		for _, workers := range []int{1, 4} {
			if found, _ := verify(f.archive, build, workers); len(found) > 0 {
				t.Errorf("%s with %d workers: %d divergent, first %+v", name, workers, len(found), found[0])
			}
		}
		if found, _ := verifyChain(f.archive, build()); len(found) > 0 {
			t.Errorf("%s chained: %d divergent, first %+v", name, len(found), found[0])
		}
	}
}

func TestWorkloadCoversTransactionShapes(t *testing.T) {
	f := setup(t)
	kinds, failed, created, destroyed, logs := map[uint8]int{}, 0, 0, 0, 0
	var ops [32]byte
	for _, s := range f.archive.Steps {
		for i := range ops {
			ops[i] |= s.Ops[i]
		}
		if s.Kind != kindTx {
			continue
		}
		kinds[s.Tx.Type]++
		logs += len(s.Want.Logs)
		if !s.Want.Status {
			failed++
		}
		if s.Tx.To.Addr == nil {
			created++
		}
		if s.has(byte(vm.SELFDESTRUCT)) {
			destroyed++
		}
	}
	for _, kind := range []uint8{types.DynamicFeeTxType, types.BlobTxType, types.SetCodeTxType} {
		if kinds[kind] == 0 {
			t.Errorf("no transaction of type %d", kind)
		}
	}
	if failed == 0 || created == 0 || destroyed == 0 || logs == 0 {
		t.Errorf("failed %d, created %d, destroyed %d, logs %d", failed, created, destroyed, logs)
	}
	for _, op := range []vm.OpCode{vm.SDIV, vm.SAR, vm.SMOD, vm.TLOAD, vm.CREATE2, vm.BLOCKHASH, vm.BLOBHASH, vm.MCOPY, vm.CLZ} {
		if ops[op/8]&(1<<(op%8)) == 0 {
			t.Errorf("%s never runs", op)
		}
	}
}

// A wrong SAR handler keeps status and gas, so a receipt check passes it.
func TestFaultInvisibleInReceiptsIsFound(t *testing.T) {
	f := setup(t)
	bad := fault{from: vm.SAR, to: vm.SHR, on: true}
	found, _ := verify(f.archive, func() Engine { return newGeth(bad.codes(f.archive.Codes)) }, 4)
	if len(found) == 0 {
		t.Fatal("fault not found")
	}
	runs := map[string]bool{}
	for i, s := range f.archive.Steps {
		if s.has(byte(vm.SAR)) {
			runs[f.archive.name(i)] = true
		}
	}
	for _, v := range found {
		if v.Receipt {
			t.Errorf("%s: %+v changes the receipt", v.Step, v.Diffs)
		}
		if !runs[v.Step] {
			t.Errorf("%s does not run SAR", v.Step)
		}
	}
}

func TestExplainNamesTheInstruction(t *testing.T) {
	f := setup(t)
	bad := fault{from: vm.SAR, to: vm.SHR, on: true}
	broken := newGeth(bad.codes(f.archive.Codes))
	i := slices.IndexFunc(f.archive.Steps, func(s Step) bool { return s.has(byte(vm.SAR)) })
	for ; i < len(f.archive.Steps); i++ {
		if v, _ := check(broken, f.archive, &f.archive.Steps[i], i); v != nil {
			break
		}
	}
	want, err := trace(newGeth(f.archive.Codes), f.archive, i)
	if err != nil {
		t.Fatal(err)
	}
	got, err := trace(broken, f.archive, i)
	if err != nil {
		t.Fatal(err)
	}
	if _, text := firstSplit(want, got); !strings.Contains(text, ": SAR at pc") {
		t.Errorf("got %q", text)
	}
	if at, _ := firstSplit(want, want); at != -1 {
		t.Errorf("equal traces split at %d", at)
	}
}

func TestArchiveRoundTrip(t *testing.T) {
	f := setup(t)
	path := filepath.Join(t.TempDir(), "a.caps")
	if _, err := f.archive.save(path); err != nil {
		t.Fatal(err)
	}
	a, total, err := load(path, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if total != len(f.archive.Steps) || len(a.Codes) != len(f.archive.Codes) {
		t.Fatalf("got %d steps and %d codes", total, len(a.Codes))
	}
	for i := range a.Steps {
		if d := compare(&f.archive.Steps[i].Want, &a.Steps[i].Want); len(d) > 0 {
			t.Fatalf("%s: %+v", a.name(i), d)
		}
	}
	if err := audit(a); err != nil {
		t.Fatal(err)
	}
	if found, _ := verify(a, geths(a), 2); len(found) > 0 {
		t.Fatalf("%+v", found[0])
	}
	// One capsule alone brings only its own code.
	one, _, err := load(path, a.name(50), "")
	if err != nil {
		t.Fatal(err)
	}
	if len(one.Steps) != 1 || len(one.Codes) >= len(a.Codes) || !reflect.DeepEqual(one.Steps[0], a.Steps[50]) {
		t.Fatalf("got %d steps, %d codes", len(one.Steps), len(one.Codes))
	}
}

func TestDamagedArchiveIsRejected(t *testing.T) {
	f := setup(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "a.caps")
	if _, err := f.archive.save(path); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := load(path, "", ""); err != nil {
		t.Fatalf("intact archive: %v", err)
	}
	for name, damage := range map[string]func([]byte) []byte{
		"magic":     func(b []byte) []byte { b[0]++; return b },
		"code":      func(b []byte) []byte { b[len(magic)+3]++; return b },
		"step":      func(b []byte) []byte { b[len(b)/2]++; return b },
		"index":     func(b []byte) []byte { b[len(b)-60]++; return b },
		"offset":    func(b []byte) []byte { b[len(b)-40] = 0xff; return b },
		"truncated": func(b []byte) []byte { return b[:len(b)-100] },
		"empty":     func([]byte) []byte { return nil },
	} {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, damage(bytes.Clone(data)), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, _, err := load(p, "", ""); err == nil {
			t.Errorf("%s: damaged archive was accepted", name)
		}
	}
}

func TestAuditRejectsBrokenChains(t *testing.T) {
	f := setup(t)
	at := slices.IndexFunc(f.archive.Steps, func(s Step) bool { return s.Block == 3 && s.Kind == kindTx && len(s.Slots) > 2 })
	for name, change := range map[string]func(*Archive){
		"pre-state balance": func(a *Archive) {
			a.Steps[at].Accounts = slices.Clone(a.Steps[at].Accounts)
			acc := &a.Steps[at].Accounts[0]
			acc.Balance.AddUint64(&acc.Balance.Int, 1)
		},
		"dropped step":  func(a *Archive) { a.Steps = slices.Delete(a.Steps, at, at+1) },
		"swapped steps": func(a *Archive) { a.Steps[at], a.Steps[at+1] = a.Steps[at+1], a.Steps[at] },
		"gas":           func(a *Archive) { a.Steps[at].Want.Gas++ },
		"lost write":    func(a *Archive) { a.Steps[at].Want.Accounts = a.Steps[at].Want.Accounts[1:] },
		"missing end":   func(a *Archive) { a.Steps = a.Steps[:len(a.Steps)-1] },
	} {
		a := &Archive{Envs: f.archive.Envs, Codes: f.archive.Codes, Steps: slices.Clone(f.archive.Steps)}
		change(a)
		if audit(a) == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if err := audit(f.archive); err != nil {
		t.Errorf("the original no longer passes: %v", err)
	}
}

func TestRecordRejectsWrongReceipts(t *testing.T) {
	f := setup(t)
	b := *f.bundle
	b.Blocks = slices.Clone(b.Blocks)
	b.Blocks[2].Txs = slices.Clone(b.Blocks[2].Txs)
	b.Blocks[2].Txs[5].WantGas++
	if _, _, err := record(&b, false); err == nil || !strings.Contains(err.Error(), ":5: receipt says") {
		t.Errorf("got %v", err)
	}
}

func TestCompareReportsEachField(t *testing.T) {
	a := common.HexToAddress("0x01")
	id := SlotID{a, common.HexToHash("0x02")}
	base := Effects{Status: true, Gas: 5, Output: []byte{1}, Logs: []Log{{Addr: a, Data: bytes.Repeat([]byte{7}, 90)}},
		Accounts: []Account{{Addr: a, Nonce: 1}}, Slots: []Slot{{id, common.HexToHash("0x03")}}}
	for field, change := range map[string]func(*Effects){
		"status":  func(e *Effects) { e.Status = false },
		"gas":     func(e *Effects) { e.Gas++ },
		"output":  func(e *Effects) { e.Output = nil },
		"log":     func(e *Effects) { e.Logs = []Log{{Addr: a, Data: bytes.Repeat([]byte{7}, 89)}} },
		"account": func(e *Effects) { e.Accounts = nil },
		"storage": func(e *Effects) { e.Slots = []Slot{{id, common.HexToHash("0x04")}} },
	} {
		got := base
		change(&got)
		if d := compare(&base, &got); len(d) != 1 || d[0].Field != field {
			t.Errorf("%s: %+v", field, d)
		}
	}
	if d := compare(&base, &base); d != nil {
		t.Errorf("equal effects: %+v", d)
	}
}
