# Driver simulation model

`verify_driver.py` proves with Z3 that `call_run_plain` and `call_run_straight` reach the same action, with the same state, as the previous driver that ran one opcode per cycle.

**The proof covers handwritten control flow.** The reference is [the previous driver at `c7168115`](https://github.com/evmts/guillotine/blob/c71681155efb8f855f219a7ee70054ddbcd3fea2/blood/src/call_vm.blood#L189-L318). The new driver is [`call_run_straight`, `call_run_plain` and `call_run_frames`](../src/call_vm.blood#L199-L363) at `4441ea2f`. The model treats the handlers as deterministic functions and assumes that a map build succeeds. The source comparison is manual.

## Run

From the repository root, with Python 3.10+ and the `z3-solver` package, run both checks.

```sh
python3 -m unittest discover -s blood/verify -p test_driver.py
python3 blood/verify/verify_driver.py > /tmp/driver.json
```

The report goes to stdout as JSON. The exit code is 0 and `passed` is true only if every claim is proved, the example run exists and every mutant is caught. A timeout or `unknown` fails. This file records no results.

## Model

Both drivers share `code`, `map`, `pc`, `gas`, `status` and `data`, which stands for everything else. An **action** is a create, a call or a halt.

| Model | Production code |
| --- | --- |
| `old_step` | The previous driver fetches the next opcode and checks for a creation or a call. Otherwise it prepares the jump map if needed, dispatches one opcode and checks its status. |
| `new_step` at `enter` | `call_run_plain` computes `mapped` and borrows the code and map |
| `new_step` at `loop` | One pass of the loop in `call_run_straight` |
| `new_step` at `return` | `call_run_plain` after a run: return the status, or build the map and run again |
| `new_step` at `done` | `call_run_frames` halts the frame, or fetches again and picks the create or call handler |
| `dispatch` | `ctx_step`, `host_step_storage` or `vm_step`, as unknown functions of the same inputs |

`mapped` is always true for `code_at == 0`. That run returns directly, which is also what the model does when `mapped` holds.

## Proved in the model

- **Guards:** create, call, context, storage and jump opcodes are disjoint, so dispatch order does not matter.
- **Simulation:** entry states are related, and every new step keeps the relation while the old driver takes one cycle or none.
- **Stutter:** when the old driver waits, `pc`, `gas`, `status`, `code` and `data` do not change. Only the map can. A missing map interrupts a frame's run at most once.
- **Jumps:** a jump is dispatched only with a complete map.
- **Actions:** when the new driver acts, the old one has taken the same action with equal state, including the map. Create and call handlers only get their own opcodes.
- **Progress:** each new step lowers the pair (gas, rank), so every run reaches an action. `rank` orders the steps that use no gas.

By induction over the steps, this holds for runs of any length. After an action, both drivers run the same code on the same state, and the next `call_run_plain` starts from a new entry state.

## Mutants

For each mutant, Z3 must find a run from an entry state in which the drivers act differently, or in which the new driver repeats a state. The same query on the correct driver must have no answer. Six mutants break the new driver. Two drop an assumption: `a plain step changes the code` and `a plain step is free`. The counterexamples are in the report.

These searches cover two old cycles and eight new steps. The proof above has no such bound.

## Assumed

- A plain step changes neither the running code nor its map. `ctx_step` takes `CodeStore` without `mut`, and the other two handlers do not take it.
- Handlers are deterministic functions of the inputs in the model. `vm_step` fetches the same opcode again from the same code and `pc`.
- A plain step never adds gas, and one that keeps running costs at least 1.
- `vm_jumpdests` depends only on the code, and its result is as long as the code. [CACHE.md](CACHE.md) covers whether a stored map belongs to its code.
- `ctx_map_code` succeeds, because `code_at` is a stored position. The `VM_INTERNAL_ERROR` branch is not modelled.
- The code after an action, in `call_run_frames`, is the same in both drivers.
- `pc` and `gas` are unbounded integers. Z3 is sound.

## Not covered

- What each opcode does, memory safety of the borrowed slices, and speed.
- That the sources match the model. One test checks that the modelled lines are still in `call_vm.blood`, in order. It does not check for added lines or changes in the functions they call.
- That the compiled code matches the sources. The [transaction campaign](../fuzz/TX.md) compares the built library with Zig, as an independent runtime check.
