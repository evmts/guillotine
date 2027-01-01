import RewriteCert.Check
import GuillotineSpec.Hex

/-!
`rewrite-cert`: decide whether one straight-line EVM snippet may replace another.

    rewrite-cert check FORK OLD NEW   one verdict (exit 0 proved, 1 refuted, 2 undecided)
    rewrite-cert emit  FORK OLD NEW   Lean source of a kernel-checkable certificate
    rewrite-cert serve                one `FORK OLD NEW` per input line, one verdict per line

Verdicts:

    PROVED       for every input stack; see `RewriteCert.certify_sound`
    REFUTED      with a concrete witness: code that builds a stack on which they differ
    UNKNOWN      neither; the checker is sound but not complete
    UNSUPPORTED  not straight-line stack/word code, or a truncated PUSH
-/

open GuillotineSpec RewriteCert

namespace Cli

/-- Deterministic 64-bit generator (splitmix), so every refutation can be repeated. -/
def next (s : UInt64) : UInt64 × UInt64 :=
  let s := s + 0x9e3779b97f4a7c15
  let z := (s ^^^ (s >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  (s, z ^^^ (z >>> 31))

def boundary : Array Nat :=
  #[0, 1, 2, 3, 31, 32, 255, 256, 257, 2 ^ 64, 2 ^ 128, 2 ^ 160 - 1, 2 ^ 160, 2 ^ 255 - 1,
    2 ^ 255, 2 ^ 255 + 1, 2 ^ 256 - 2, 2 ^ 256 - 1]

/-- Boundary words, the neighbourhood of every constant in the code, repeats and noise. -/
def pick (pool : Array Nat) (used : List Nat) (s : UInt64) : UInt64 × Nat := Id.run do
  let (s, k) := next s
  if k % 8 < 5 then return (s, pool[(k / 8).toNat % pool.size]!)
  if k % 8 = 5 && !used.isEmpty then return (s, used.getD ((k / 8).toNat % used.length) 0)
  let mut s := s
  let mut v := 0
  for _ in [0:4] do
    let (s', w) := next s
    s := s'
    v := v * 2 ^ 64 + w.toNat
  return (s, if k % 8 = 6 then v >>> ((k / 8).toNat % 256) else v)

def differs (f : Fork) (p q : List Instr) (stack : List Nat) : Bool :=
  match run f p stack with
  | some r => run f q stack != some r
  | none => false

def refute (f : Fork) (p q : List Instr) (trials : Nat) : Option (List Nat) := Id.run do
  let some (lo, hi) := bounds f p | return none
  if lo > hi then return none
  let zeros (n : Int) := List.replicate n.toNat 0
  let consts := (p ++ q).toArray.flatMap fun i =>
    if i.imm.isEmpty then #[] else #[i.val, (i.val + 1) % 2 ^ 256, (i.val + 2 ^ 256 - 1) % 2 ^ 256]
  let pool := boundary ++ consts
  let mut seed : UInt64 := 4251
  for t in [0:trials] do
    let mut stack : List Nat := []
    for _ in [0:lo.toNat] do
      let (s, v) := pick pool stack seed
      seed := s
      stack := v :: stack
    if differs f p q stack then return some stack
    -- A full stack is only reported for a fault; value differences get a shallow witness.
    if t = 0 && (run f p (zeros hi)).isSome && (run f q (zeros hi)).isNone then
      return some (zeros hi)
  return none

/-- Code that leaves `stack` (top first) on an empty stack. -/
def build (stack : List Nat) : List Instr :=
  stack.reverse.map fun v =>
    let n := if v = 0 then 1 else Nat.log2 v / 8 + 1
    { op := UInt8.ofNat (0x5f + n), imm := (Bytes.ofNatBE v n).data.toList }

inductive Verdict where
  | proved (p q : List Instr) (lo hi : Int)
  | refuted (stack : List Nat) (p q : Option (List Nat))
  | unknown
  | unsupported (why : String)

def decide (f : Fork) (a b : ByteArray) (trials : Nat := 4000) : Verdict := Id.run do
  let some p := decode a.size a.data.toList | return .unsupported "old:truncated-push"
  let some q := decode b.size b.data.toList | return .unsupported "new:truncated-push"
  let bad (is : List Instr) := is.find? fun i => (effect f i.code).isNone
  if let some i := bad p then return .unsupported s!"old:opcode-{Hex.ofNat i.code}"
  if let some i := bad q then return .unsupported s!"new:opcode-{Hex.ofNat i.code}"
  if certify f a.data.toList b.data.toList then
    if let some (lo, hi) := bounds f p then return .proved p q lo hi
  match refute f p q trials with
  | some s => return .refuted s (run f p s) (run f q s)
  | none => return .unknown

def showStack : Option (List Nat) → String
  | none => "FAULT"
  | some s =>
    let shown := ",".intercalate ((s.take 4).map Hex.ofNat)
    s!"[{shown}{if s.length > 4 then s!",..({s.length})" else ""}]"

def Verdict.show (f : Fork) : Verdict → String
  | .proved p q lo hi =>
    let exp := (p ++ q).any fun i => i.code == 0x0a
    let gas := s!"{staticGas f p}->{staticGas f q}{if exp then "+dynamic" else ""}"
    s!"PROVED gas={gas} bytes={(encode p).size}->{(encode q).size} depth={lo}..{hi}"
  | .refuted s p q =>
    s!"REFUTED old={showStack p} new={showStack q} witness={Hex.ofBytes (encode (build s))}"
  | .unknown => "UNKNOWN"
  | .unsupported why => s!"UNSUPPORTED {why}"

def Verdict.code : Verdict → UInt32
  | .proved .. => 0
  | .refuted .. => 1
  | _ => 2

def parse (fork a b : String) : Option (Fork × ByteArray × ByteArray) := do
  pure (← Fork.ofName fork, ← Hex.parseBytes a, ← Hex.parseBytes b)

def bytesLit (b : ByteArray) : String :=
  "[" ++ ", ".intercalate (b.data.toList.map fun x => "0x" ++ Hex.ofNat x.toNat) ++ "]"

def certificate (f : Fork) (a b : ByteArray) : String :=
  s!"import RewriteCert.Check

/-- Generated by `rewrite-cert emit`; the Lean kernel re-runs the checker.
    `RewriteCert.certify_sound` turns this into the statement about all inputs. -/
theorem certificate : RewriteCert.certify {reprStr f}
    {bytesLit a}
    {bytesLit b} = true := by
  decide +kernel

#print axioms certificate"

def answer (line : String) : String :=
  match (line.splitOn " ") with
  | [fork, a, b] =>
    match parse fork a b with
    | some (f, a, b) => (decide f a b).show f
    | none => "ERR bad-request"
  | _ => "ERR bad-request"

partial def serve (stdin stdout : IO.FS.Stream) : IO Unit := do
  let raw ← stdin.getLine
  if raw.isEmpty then return
  stdout.putStrLn (answer (String.ofList (raw.toList.filter fun c => c != '\n' && c != '\r')))
  stdout.flush
  serve stdin stdout

end Cli

def main (args : List String) : IO UInt32 := do
  match args with
  | ["serve"] =>
    Cli.serve (← IO.getStdin) (← IO.getStdout)
    return 0
  | [cmd, fork, a, b] =>
    let some (f, a, b) := Cli.parse fork a b
      | IO.eprintln "expected: FORK OLD NEW (fork name such as CANCUN, unprefixed hex, - for empty)"
        return 64
    let v := Cli.decide f a b
    if cmd == "check" then
      IO.println (v.show f)
      return v.code
    if cmd == "emit" then
      if v.code != 0 then
        IO.eprintln (v.show f)
        return v.code
      IO.println (Cli.certificate f a b)
      return 0
    return 64
  | _ =>
    IO.eprintln "usage: rewrite-cert (check|emit) FORK OLD NEW | rewrite-cert serve"
    return 64
