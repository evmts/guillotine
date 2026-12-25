package main

import (
	"encoding/binary"
	"fmt"
	"math/rand/v2"
	"slices"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	. "github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"
	"github.com/holiman/uint256"
)

// A tiny expression assembler: op(SUB, a, b) leaves a-b on the stack.
type (
	expr  []any // OpCode, []byte, label or ref
	label string
	ref   string
)

func seq(parts ...any) (out expr) {
	for _, p := range parts {
		switch p := p.(type) {
		case expr:
			out = append(out, p...)
		case int:
			out = append(out, push(uint256.NewInt(uint64(p)).Bytes()))
		case common.Address:
			out = append(out, push(p[:]))
		case common.Hash:
			out = append(out, push(p[:]))
		case OpCode, label, ref:
			out = append(out, p)
		default:
			panic(fmt.Sprintf("cannot assemble %T", p))
		}
	}
	return out
}

func push(b []byte) []byte {
	b = common.TrimLeftZeroes(b)
	return append([]byte{byte(PUSH0) + byte(len(b))}, b...)
}

func op(code OpCode, args ...any) (out expr) {
	for _, a := range slices.Backward(args) {
		out = append(out, seq(a)...)
	}
	return append(out, code)
}

func assemble(parts ...any) []byte {
	var code []byte
	at, fix := map[label]int{}, map[int]label{}
	for _, item := range seq(parts...) {
		switch item := item.(type) {
		case OpCode:
			code = append(code, byte(item))
		case []byte:
			code = append(code, item...)
		case label:
			at[item] = len(code)
			code = append(code, byte(JUMPDEST))
		case ref:
			fix[len(code)+1] = label(item)
			code = append(code, byte(PUSH2), 0, 0)
		}
	}
	for pos, name := range fix {
		target, ok := at[name]
		if !ok {
			panic("no label " + name)
		}
		binary.BigEndian.PutUint16(code[pos:], uint16(target))
	}
	return code
}

func arg(n int) expr             { return op(CALLDATALOAD, n*32) }
func sload(slot any) expr        { return op(SLOAD, slot) }
func sstore(slot, v any) expr    { return op(SSTORE, slot, v) }
func get(v int) expr             { return op(MLOAD, 0x100+32*v) }
func set(v int, x any) expr      { return op(MSTORE, 0x100+32*v, x) }
func mem(at int, x any) expr     { return op(MSTORE, at, x) }
func when(cond any, to ref) expr { return op(JUMPI, to, cond) }
func ret(x any) expr             { return seq(mem(0, x), op(RETURN, 0, 32)) }
func fail() expr                 { return op(REVERT, 0, 0) }
func balanceKey(who any) expr    { return seq(mem(0, who), mem(32, 0), op(KECCAK256, 0, 64)) }
func call(to any, in, out int) expr {
	return op(CALL, op(GAS), to, 0, 0, in, out, 32)
}

func addr(name string, i int) common.Address {
	return common.BytesToAddress(crypto.Keccak256(fmt.Appendf(nil, "PORT-4318 %s %d", name, i)))
}

func sum(s string) common.Hash { return crypto.Keccak256Hash([]byte(s)) }

// token: transfer(to, amount) with checked balances and a Transfer log.
func token() []byte {
	return assemble(
		set(0, balanceKey(op(CALLER))),
		set(1, sload(get(0))),
		when(op(GT, arg(1), get(1)), "poor"),
		sstore(get(0), op(SUB, get(1), arg(1))),
		set(2, balanceKey(arg(0))),
		sstore(get(2), op(ADD, sload(get(2)), arg(1))),
		mem(0, arg(1)), op(LOG3, 0, 32, sum("Transfer"), op(CALLER), arg(0)),
		ret(1),
		label("poor"), fail(),
	)
}

// pool: constant-product swap with signed fixed-point accounting, the kind of
// arithmetic whose errors change state without changing gas.
func pool(tok common.Address) []byte {
	return assemble(
		set(0, sload(0)), set(1, sload(1)),
		set(2, op(DIV, op(MUL, op(MUL, arg(0), 997), get(1)), op(ADD, op(MUL, get(0), 1000), op(MUL, arg(0), 997)))),
		sstore(0, op(ADD, get(0), arg(0))),
		sstore(1, op(SUB, get(1), get(2))),
		set(3, op(SUB, arg(1), get(2))),
		sstore(2, op(ADD, sload(2), op(SDIV, get(3), 7))),
		sstore(3, op(SAR, 3, get(3))),
		sstore(4, op(SMOD, get(3), 1013)),
		sstore(5, op(MULMOD, arg(0), get(0), sum("prime"))),
		sstore(6, op(XOR, sload(6), op(CALLER))),
		sstore(7, op(OR, op(SHL, 64, op(NUMBER)), op(SLT, get(3), 0))),
		mem(0, op(CALLER)), mem(32, op(AND, get(2), 0xffff)),
		when(op(ISZERO, call(tok, 64, 64)), "bad"),
		mem(0, get(3)), op(LOG2, 0, 32, sum("Swap"), op(CALLER)),
		ret(get(2)),
		label("bad"), fail(),
	)
}

// router: transient lock, a loop of swaps, a subcall that reverts and is
// caught, and a read-only call.
func router(pools []common.Address, tok, math common.Address) []byte {
	body := seq(when(op(TLOAD, 1), "locked"), op(TSTORE, 1, 1), set(0, 0))
	for _, p := range pools {
		body = seq(body, mem(0, op(ADD, arg(0), get(0))), mem(32, arg(1)),
			op(POP, call(p, 64, 64)), set(0, op(ADD, get(0), op(MLOAD, 64))))
	}
	return assemble(body,
		mem(0, op(ORIGIN)), mem(32, op(NOT, 0)), sstore(1, op(ADD, 7, call(tok, 64, 64))),
		mem(0, 6), mem(32, get(0)),
		op(POP, op(STATICCALL, op(GAS), math, 0, 64, 64, 32)),
		sstore(0, op(ADD, sload(0), op(MLOAD, 64))),
		op(TSTORE, 1, 0), ret(get(0)),
		label("locked"), fail(),
	)
}

// math: a pure loop over hashing, memory copies and word arithmetic.
func math() []byte {
	x, n := get(1), get(0)
	return assemble(
		set(0, arg(0)), set(1, arg(1)),
		label("loop"), when(op(ISZERO, n), "done"),
		mem(0, x), op(MCOPY, 32, 0, 32),
		set(1, op(XOR, op(KECCAK256, 0, 64), op(MULMOD, x, n, sum("modulus")))),
		set(1, op(ADD, x, op(BYTE, 7, x))),
		set(1, op(ADD, x, op(SIGNEXTEND, 3, x))),
		set(1, op(ADD, x, op(CLZ, x))),
		set(0, op(SUB, n, 1)), op(JUMP, ref("loop")),
		label("done"), ret(x),
	)
}

// deployer: writes `runtime` to memory and returns it.
func deployer(runtime []byte) []byte {
	word := common.RightPadBytes(runtime, 32)
	return assemble(mem(0, common.BytesToHash(word)), op(RETURN, 0, len(runtime)))
}

// factory: CREATE2 with a caller-chosen salt, then calls the child. Children
// either stay or self-destruct in the transaction that made them.
func factory() []byte {
	stay := deployer(assemble(sstore(0, op(ADD, sload(0), op(ADDRESS))), ret(42)))
	gone := deployer(assemble(sstore(1, op(CALLER)), op(SELFDESTRUCT, op(ORIGIN))))
	make2 := func(code []byte, done string) expr {
		image := common.RightPadBytes(code, 64)
		return seq(mem(0, common.BytesToHash(image[:32])), mem(32, common.BytesToHash(image[32:])),
			set(0, op(CREATE2, op(CALLVALUE), 0, len(code), arg(0))),
			op(POP, call(get(0), 0, 0)), op(JUMP, ref(done)))
	}
	return assemble(when(arg(1), "gone"), make2(stay, "end"), label("gone"), make2(gone, "end"),
		label("end"), sstore(0, get(0)), ret(get(0)))
}

// probe: reads the block, the transaction and a precompile.
func probe() []byte {
	return assemble(
		sstore(0, op(BLOCKHASH, op(SUB, op(NUMBER), op(ADD, 1, arg(0))))),
		sstore(1, op(XOR, op(PREVRANDAO), op(TIMESTAMP))),
		sstore(2, op(ADD, op(BASEFEE), op(BLOBBASEFEE))),
		sstore(3, op(XOR, op(ORIGIN), op(COINBASE))),
		sstore(4, op(ADD, op(BLOBHASH, 0), op(GASPRICE))),
		mem(0, op(CALLER)), op(POP, op(STATICCALL, op(GAS), 2, 0, 32, 32, 32)),
		sstore(5, op(MLOAD, 32)), ret(op(SELFBALANCE)),
	)
}

func words(values ...any) []byte {
	var out []byte
	for _, v := range values {
		switch v := v.(type) {
		case int:
			w := small(uint64(v)).Hash()
			out = append(out, w[:]...)
		case common.Address:
			out = append(out, common.LeftPadBytes(v[:], 32)...)
		}
	}
	return out
}

// generate builds a deterministic bundle in the fetch.mjs schema. "mixed"
// imitates mainnet's transaction mix; "hot" sends everything to one pool, so
// every transaction depends on the one before it.
func generate(seed uint64, blocks, txs int, profile string) (*Bundle, error) {
	if profile != "mixed" && profile != "hot" {
		return nil, fmt.Errorf("unknown profile %q", profile)
	}
	rng := rand.New(rand.NewPCG(seed, 4318))
	b := &Bundle{
		Schema: "guillotine-mainnet-blocks-v2", ChainID: 1, Hardfork: "OSAKA", Start: 26_600_000,
		Count: blocks, End: 26_600_000 + uint64(blocks) - 1, Hashes: map[uint64]common.Hash{}, Codes: []hexutil.Bytes{{}},
	}
	hash := func(n uint64) common.Hash { return sum(fmt.Sprintf("synthetic block %d", n)) }
	for n := b.Start - 256; n < b.Start; n++ {
		b.Hashes[n] = hash(n)
	}
	ether := func(n uint64) Word {
		return Word{*new(uint256.Int).Mul(uint256.NewInt(n), uint256.NewInt(params.Ether))}
	}
	add := func(a common.Address, code []byte, balance Word, slots ...BundleSlot) common.Address {
		id := 0
		if len(code) > 0 {
			b.Codes = append(b.Codes, code)
			id = len(b.Codes) - 1
		}
		nonce := uint64(0)
		if id > 0 {
			nonce = 1
		}
		b.Accounts = append(b.Accounts, BundleAccount{Address: a, Balance: balance, Nonce: nonce, CodeID: id, Exact: true, Storage: slots})
		return a
	}
	slot := func(k common.Hash, v Word) BundleSlot { return BundleSlot{Key: wordOf(k), Value: v} }
	balance := func(who common.Address, n uint64) BundleSlot {
		return slot(crypto.Keccak256Hash(words(who, 0)), small(n))
	}

	add(params.BeaconRootsAddress, params.BeaconRootsCode, Word{})
	add(params.HistoryStorageAddress, params.HistoryStorageCode, Word{})
	add(params.WithdrawalQueueAddress, params.WithdrawalQueueCode, Word{})
	add(params.ConsolidationQueueAddress, params.ConsolidationQueueCode, Word{})
	users := make([]common.Address, 400)
	nonces := map[common.Address]uint64{}
	for i := range users {
		users[i] = add(addr("user", i), nil, ether(1000))
	}
	var toks, pools []common.Address
	for i := range 6 {
		var held []BundleSlot
		for _, u := range users {
			held = append(held, balance(u, 1<<40))
		}
		tok := addr("token", i)
		for j := range 2 {
			p := addr("pool", 2*i+j)
			held = append(held, balance(p, 1<<60))
			add(p, pool(tok), Word{}, slot(common.Hash{}, ether(5000)), slot(small(1).Hash(), ether(7000)))
			pools = append(pools, p)
		}
		toks = append(toks, add(tok, token(), Word{}, held...))
	}
	mathAddr := add(addr("math", 0), math(), Word{})
	routerAddr := add(addr("router", 0), router(pools[:4], toks[0], mathAddr), Word{})
	factoryAddr := add(addr("factory", 0), factory(), Word{})
	probeAddr := add(addr("probe", 0), probe(), Word{})
	key, err := crypto.ToECDSA(crypto.Keccak256([]byte("PORT-4318 test authority")))
	if err != nil {
		return nil, err
	}
	authority := crypto.PubkeyToAddress(key.PublicKey)
	add(authority, nil, ether(1))

	random := func(list []common.Address) common.Address { return list[rng.IntN(len(list))] }
	zipf := rand.NewZipf(rng, 1.3, 2, uint64(len(users)-1))
	for bi := range blocks {
		env := Env{
			Number: b.Start + uint64(bi), Hash: hash(b.Start + uint64(bi)), ParentHash: hash(b.Start + uint64(bi) - 1),
			Timestamp: 1_796_000_003 + 12*uint64(bi), Coinbase: addr("builder", rng.IntN(5)), GasLimit: 60_000_000,
			BaseFee: small(1_000_000_000 + rng.Uint64N(1<<30)), Random: sum(fmt.Sprintf("randao %d", bi)), BeaconRoot: sum(fmt.Sprintf("beacon %d", bi)),
			ExcessBlob: 3_000_000,
		}
		for i := range 16 {
			env.Withdraws = append(env.Withdraws, Withdrawal{addr("validator", rng.IntN(200)), 10_000_000 + uint64(i)})
		}
		block := BundleBlock{Env: env}
		for ti := range txs {
			from := random(users)
			tx := Tx{Type: types.DynamicFeeTxType, From: from, Nonce: nonces[from], Gas: 1_000_000, TipCap: small(1 + rng.Uint64N(1<<30))}
			nonces[from]++
			tx.FeeCap = Word{*new(uint256.Int).Add(&env.BaseFee.Int, &tx.TipCap.Int)}
			tx.GasPrice = tx.FeeCap
			send := func(to common.Address, input []byte) { tx.To, tx.Input = Target{&to}, input }
			popular := users[zipf.Uint64()]
			amount, swap := 1+rng.IntN(1<<20), 1_000_000+rng.IntN(1<<30)
			dice := rng.IntN(1000)
			switch {
			case profile == "hot":
				send(pools[0], words(swap, swap+rng.IntN(1<<30)))
			case ti == 0 && bi > 0:
				// Delegate a plain account to code, then run it as that account.
				target := []common.Address{probeAddr, mathAddr}[bi%2]
				auth, err := types.SignSetCode(key, types.SetCodeAuthorization{ChainID: *uint256.NewInt(1), Address: target, Nonce: nonces[authority]})
				if err != nil {
					return nil, err
				}
				nonces[authority]++
				tx.Type = types.SetCodeTxType
				tx.Auths = []Auth{{Word{auth.ChainID}, auth.Address, auth.Nonce, auth.V, Word{auth.R}, Word{auth.S}}}
				send(authority, words(3, 5))
			case ti == 1:
				tx.Type, tx.BlobCap = types.BlobTxType, small(params.GWei)
				blob := sum(fmt.Sprintf("blob %d", bi))
				blob[0] = 1
				tx.Blobs = []common.Hash{blob}
				send(probeAddr, words(rng.IntN(200)))
			case ti == 2:
				tx.Input = deployer(assemble(ret(bi + 1)))
			case dice < 300:
				tx.Value = small(uint64(amount))
				send(popular, nil)
				tx.Gas = 21000
			case dice < 660:
				send(random(toks), words(popular, amount))
			case dice < 690:
				send(random(toks), append(words(popular), common.MaxHash[:]...)) // reverts
			case dice < 840:
				send(random(pools), words(swap, swap+rng.IntN(1<<30)))
				tx.Access = []Access{{*tx.To.Addr, []common.Hash{{}, small(1).Hash()}}}
			case dice < 910:
				send(routerAddr, words(swap, swap))
			case dice < 960:
				send(mathAddr, words(50+rng.IntN(500), amount))
				if dice < 915 {
					tx.Gas = 40_000 // runs out of gas
				}
			case dice < 980:
				tx.Value = small(uint64(rng.IntN(2) * amount))
				send(factoryAddr, words(bi*txs+ti, rng.IntN(2)))
			default:
				send(probeAddr, words(rng.IntN(200)))
			}
			block.Txs = append(block.Txs, tx)
		}
		b.Blocks = append(b.Blocks, block)
	}
	return b, finish(b)
}

// finish lets geth fill in the receipts, then keeps only the state the blocks
// touch and tags each entry with its first touch, as fetch.mjs does.
func finish(b *Bundle) error {
	if err := b.check(); err != nil {
		return err
	}
	a, _, err := record(b, true)
	if err != nil {
		return err
	}
	type first struct {
		place
		tx bool
	}
	accounts, slots := map[common.Address]first{}, map[SlotID]first{}
	for i := range a.Steps {
		s := &a.Steps[i]
		at := first{place{int(s.Block), int(s.Index)}, s.Kind == kindTx}
		for _, acc := range s.Accounts {
			if _, ok := accounts[acc.Addr]; !ok {
				accounts[acc.Addr] = at
			}
		}
		for _, slot := range s.Slots {
			if _, ok := slots[slot.SlotID]; !ok {
				slots[slot.SlotID] = at
			}
		}
	}
	var kept []BundleAccount
	for _, acc := range b.Accounts {
		at, ok := accounts[acc.Address]
		if !ok {
			continue
		}
		acc.Exact = !at.tx
		if at.tx {
			acc.Block, acc.Tx = at.Block, at.Tx
		}
		var storage []BundleSlot
		for _, s := range acc.Storage {
			if at, ok := slots[SlotID{acc.Address, s.Key.Hash()}]; ok {
				if at.tx {
					s.Block, s.Tx = at.Block, at.Tx
				}
				storage = append(storage, s)
			}
		}
		acc.Storage = storage
		kept = append(kept, acc)
	}
	b.Accounts, b.TotalTxs, b.TotalGas = kept, 0, 0
	for i := range b.Blocks {
		b.TotalTxs += len(b.Blocks[i].Txs)
		b.TotalGas += b.Blocks[i].GasUsed
	}
	return b.check()
}
