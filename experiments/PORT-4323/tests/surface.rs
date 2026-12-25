use base_cost_surface::{
    guillotine::{Guillotine, symbol},
    lift::{LiftError, lift, lift_unchecked},
    reference::{Case, Failure, Vm, run},
    surface::{FeeState, Reject, Surface, distribution},
    workloads::{
        COMPARATOR_STATE, adverse, comparator, fee_dependent, hostile_states, parse_states,
        synthetic_history,
    },
};
use std::ffi::{CStr, c_char, c_void};

fn surface(case: &Case) -> Surface {
    lift(case, &COMPARATOR_STATE).unwrap().surface
}

#[test]
fn predicts_every_observable_field_that_op_revm_produces() {
    for (i, case) in comparator().into_iter().chain(adverse()).enumerate() {
        let lifted = lift(&case, &COMPARATOR_STATE).unwrap();
        let mut vm = Vm::new(&case);
        let mut priced = 0;
        for state in hostile_states(1_000 + i as u64, 400, case.max_fee) {
            let want = match run(&mut vm, &case, &state, false) {
                Err(Failure::Unexpected(e)) => panic!("{}: {e}", case.name),
                Err(Failure::Rejected(r)) => Err(r),
                Ok(outcome) => Ok(outcome),
            };
            priced += usize::from(want.is_ok());
            assert_eq!(lifted.outcome(&state), want, "{}: {state:?}", case.name);
        }
        assert!(priced > 50, "{}: only {priced} states executed", case.name);
    }
}

#[test]
fn the_probe_state_does_not_matter() {
    for case in comparator() {
        let other = FeeState {
            base_fee: 7,
            blob_base_fee: 1,
            ..COMPARATOR_STATE
        };
        let again = lift(&case, &other).unwrap().surface;
        assert_eq!(surface(&case), again, "{}", case.name);
    }
}

#[test]
fn refuses_execution_that_observes_fees_and_would_be_wrong_otherwise() {
    let cases = fee_dependent();
    assert_eq!(cases.len(), 7);
    for case in cases {
        assert!(
            matches!(lift(&case, &COMPARATOR_STATE), Err(LiftError::Refused(_))),
            "{} was not refused",
            case.name
        );
        let (forced, _) = lift_unchecked(&case, &COMPARATOR_STATE).unwrap();
        let mut vm = Vm::new(&case);
        let wrong = hostile_states(3, 400, case.max_fee).iter().any(|state| {
            run(&mut vm, &case, state, false).is_ok_and(|want| forced.outcome(state) != Ok(want))
        });
        assert!(wrong, "{}: control never diverged", case.name);
    }
}

#[test]
fn blob_fee_limit_is_the_exact_boundary() {
    for case in comparator().into_iter().chain(adverse()) {
        // Just enough balance for the comparator state plus some L1 headroom.
        let need = u128::from(case.gas_limit) * u128::from(case.max_fee) + case.value;
        let case = case.with_balance(need + 900_000_000_000_000);
        let limit = surface(&case).max_blob_fee(&COMPARATOR_STATE).unwrap();
        let mut vm = Vm::new(&case);
        let mut at = |blob_base_fee| {
            run(
                &mut vm,
                &case,
                &FeeState {
                    blob_base_fee,
                    ..COMPARATOR_STATE
                },
                false,
            )
        };
        assert!(
            at(limit).is_ok(),
            "{}: {limit} should be accepted",
            case.name
        );
        assert_eq!(
            at(limit + 1).unwrap_err(),
            Failure::Rejected(Reject::Unaffordable),
            "{}: {} should be rejected",
            case.name,
            limit + 1
        );
    }
}

#[test]
fn percentiles_match_a_full_sort_of_executed_costs() {
    let case = comparator().remove(1).with_max_fee(1_000_000_000);
    let states = synthetic_history(5, 1_000);
    let mut vm = Vm::new(&case);
    let mut costs: Vec<u64> = states
        .iter()
        .map(|s| {
            let paid = run(&mut vm, &case, s, false).unwrap().sender;
            (op_revm::revm::primitives::U256::from(case.balance) - paid).to()
        })
        .collect();
    costs.sort_unstable();
    let got = distribution(&surface(&case), &states).unwrap().unwrap();
    assert_eq!(
        (got.min, got.p50, got.p95, got.p99, got.max, got.rejected),
        (costs[0], costs[499], costs[949], costs[989], costs[999], 0)
    );
}

#[test]
fn overflow_and_bad_input_are_errors_not_numbers() {
    let case = comparator()
        .remove(0)
        .with_max_fee(u64::MAX)
        .with_balance(u128::MAX);
    let extreme = FeeState {
        base_fee: u64::MAX,
        ..COMPARATOR_STATE
    };
    assert_eq!(
        distribution(&surface(&case), &[extreme]),
        Err(Reject::Overflow)
    );
    assert!(
        Surface::new(2, 1, 0, 0, 0, 0, 100).is_none(),
        "gas above limit"
    );
    assert!(
        Surface::new(1, 1, 0, 0, 0, 0, 101).is_none(),
        "size not a multiple of 100"
    );

    let row = "base_fee,l1,l1s,blob,bs,os,oc\n1,2,3,4,5,6,7\n";
    let want = FeeState {
        base_fee: 1,
        l1_base_fee: 2,
        l1_base_fee_scalar: 3,
        blob_base_fee: 4,
        blob_base_fee_scalar: 5,
        operator_scalar: 6,
        operator_constant: 7,
    };
    assert_eq!(parse_states(row).unwrap(), [want]);
    for bad in [
        "1,2,3",
        "1,2,4294967296,4,5,6,7",
        "1,2,-3,4,5,6,7",
        "1,2,x,4,5,6,7",
    ] {
        assert!(parse_states(bad).is_err(), "{bad}");
    }
}

/// Needs `GUILLOTINE_FEE_LIB`; `run.sh` fails if it is missing where it is required.
#[test]
fn guillotine_settles_the_same_wei() {
    let Some(engine) = Guillotine::from_env().unwrap() else {
        eprintln!("SKIPPED: GUILLOTINE_FEE_LIB is not set");
        return;
    };
    for (i, case) in comparator().into_iter().chain(adverse()).enumerate() {
        let surface = surface(&case);
        for state in hostile_states(50 + i as u64, 20_000, case.max_fee) {
            assert_eq!(
                engine.cost(&case, surface.gas_used, &state),
                surface.cost(&state),
                "{}: {state:?}",
                case.name
            );
        }
    }
}

#[repr(C)]
struct Slot {
    address: [u8; 20],
    key: [u8; 32],
    initial: [u8; 32],
}

#[repr(C)]
struct Contract {
    address: [u8; 20],
    code: *const u8,
    code_len: usize,
}

/// Layout of `Fixture` in bench/chains/builtins/workloads.zig.
#[repr(C)]
struct Fixture {
    name: *const c_char,
    to: [u8; 20],
    gas_limit: u64,
    value: u64,
    input: *const u8,
    input_len: usize,
    contracts: *const Contract,
    contracts_len: usize,
    slots: *const Slot,
    slots_len: usize,
}

/// Layout of `Result` in bench/chains/builtins/bench_builtins.zig.
#[repr(C)]
struct Measurement {
    success: u8,
    gas: u64,
    poster_gas: u64,
    nonce: u64,
    // fee, sender, recipient, beneficiary, base/l1/operator vaults, storage, output, logs
    words: [[u8; 32]; 10],
    median_ns: f64,
}

unsafe fn view<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

/// Needs `GUILLOTINE_BENCH_LIB`, the library the original comparator loads.
#[test]
fn comparator_inputs_are_identical() {
    let Ok(path) = std::env::var("GUILLOTINE_BENCH_LIB") else {
        eprintln!("SKIPPED: GUILLOTINE_BENCH_LIB is not set");
        return;
    };
    type FixtureFn = unsafe extern "C" fn(usize) -> *const Fixture;
    type EnvelopeFn = unsafe extern "C" fn(usize, *mut u8, usize) -> usize;
    let get = |name| symbol(&path, name).unwrap();
    // SAFETY: signatures copied from the comparator's own loader (builtins/compare.rs).
    let (fixture, envelope) = unsafe {
        (
            std::mem::transmute::<*mut c_void, FixtureFn>(get(c"gbuiltin_fixture")),
            std::mem::transmute::<*mut c_void, EnvelopeFn>(get(c"gbuiltin_envelope")),
        )
    };
    let cases = comparator();
    for (i, case) in cases.iter().enumerate() {
        // SAFETY: the library owns these descriptors for the process lifetime.
        unsafe {
            let theirs = &*fixture(i);
            assert_eq!(CStr::from_ptr(theirs.name).to_str().unwrap(), case.name);
            assert_eq!(theirs.to, case.to.0.0);
            assert_eq!(
                (theirs.gas_limit, u128::from(theirs.value)),
                (case.gas_limit, case.value)
            );
            assert_eq!(view(theirs.input, theirs.input_len), &case.input[..]);
            let contracts = view(theirs.contracts, theirs.contracts_len);
            assert_eq!(contracts.len(), case.accounts.len());
            for (a, b) in contracts.iter().zip(&case.accounts) {
                assert_eq!(
                    (a.address, view(a.code, a.code_len)),
                    (b.address.0.0, &b.code[..])
                );
            }
            let slots = view(theirs.slots, theirs.slots_len);
            assert_eq!(slots.len(), case.slots.len());
            for (a, (address, key, value)) in slots.iter().zip(&case.slots) {
                assert_eq!(
                    (a.address, a.key, a.initial),
                    (address.0.0, key.to_be_bytes(), value.to_be_bytes())
                );
            }
            let mut bytes = [0; 1024];
            let len = envelope(i, bytes.as_mut_ptr(), bytes.len());
            assert_eq!(&bytes[..len], &case.envelope[..], "{}: envelope", case.name);
        }
    }
    assert!(
        unsafe { fixture(cases.len()) }.is_null(),
        "comparator gained a workload"
    );
}

/// Guillotine's full execution of each fixture against the surface's prediction.
/// Ignored because the bridge itself fails at b3ceefa7 (see README, "Broken baseline").
#[test]
#[ignore = "upstream bridge returns NativeHostBalanceMismatch"]
fn guillotine_execution_matches_the_prediction() {
    let Ok(path) = std::env::var("GUILLOTINE_BENCH_LIB") else {
        eprintln!("SKIPPED: GUILLOTINE_BENCH_LIB is not set");
        return;
    };
    type BenchFn = unsafe extern "C" fn(usize, u8, *mut Measurement) -> i32;
    // SAFETY: signature copied from the comparator's own loader (builtins/compare.rs).
    let bench = unsafe {
        std::mem::transmute::<*mut c_void, BenchFn>(symbol(&path, c"gbuiltin_bench").unwrap())
    };
    for (i, case) in comparator().iter().enumerate() {
        // SAFETY: every field of `Measurement` is valid when zeroed.
        let mut got = unsafe { std::mem::zeroed::<Measurement>() };
        assert_eq!(
            unsafe { bench(i, 0, &mut got) },
            0,
            "{}: bridge failed",
            case.name
        );
        let lifted = lift(
            case,
            &FeeState {
                base_fee: 3,
                ..COMPARATOR_STATE
            },
        )
        .unwrap();
        let want = lifted.outcome(&COMPARATOR_STATE).unwrap();
        assert_eq!(
            (got.success == 1, got.gas, got.nonce),
            (want.success, want.gas, want.nonce)
        );
        let balances = [
            want.sender,
            want.recipient,
            want.beneficiary,
            want.base_vault,
            want.l1_vault,
            want.operator_vault,
        ];
        assert_eq!(
            got.words[1..7],
            balances.map(|b| b.to_be_bytes::<32>()),
            "{}",
            case.name
        );
        assert_eq!(got.words[7..], [want.storage.0, want.output.0, want.logs.0]);
    }
}
