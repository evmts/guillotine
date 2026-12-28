use op_revm::revm::primitives::keccak256;

use super::*;

fn workload(name: &str) -> WorkloadDef {
    workloads()
        .into_iter()
        .find(|wl| wl.name == name)
        .unwrap_or_else(|| panic!("missing workload {name}"))
}

#[test]
fn keccak_workload_result_depends_on_digest() {
    // keccak256(abi.encode(1, 2)), added 64 times modulo 2^256.
    let mut preimage = [0u8; 64];
    preimage[31] = 1;
    preimage[63] = 2;
    let expected = U256::from_be_bytes(keccak256(preimage).0).wrapping_mul(U256::from(64));
    assert_ne!(expected, U256::ZERO);

    let wl = workload("keccak_mapping_slot_64");
    for tuned in [false, true] {
        let (parity, _) = bench_op_revm(&wl, tuned);
        assert!(parity.success);
        assert_eq!(parity.slot0, expected, "tuned={tuned}");
    }
}

#[test]
fn p256_workload_distinguishes_valid_and_corrupted_signatures() {
    let valid = workload("p256_verify_stored_result");
    let mut corrupted = workload("p256_verify_stored_result");
    corrupted.input[0] ^= 1;

    for tuned in [false, true] {
        let (accepted, _) = bench_op_revm(&valid, tuned);
        assert!(accepted.success);
        assert_eq!(accepted.slot0, U256::from(1));

        let (rejected, _) = bench_op_revm(&corrupted, tuned);
        assert!(rejected.success);
        assert_eq!(rejected.slot0, U256::ZERO);
    }
}
