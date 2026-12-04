// Assembly-backed secp256r1 (NIST P-256) ECDSA verification via AWS-LC
// (p256-armv8-asm on AArch64, p256-x86_64-asm on x86_64).
// Used as the default native backend for EIP-7951 / RIP-7212 P256VERIFY (0x100).

#[cfg(feature = "aws-lc-rs")]
#[no_mangle]
pub extern "C" fn p256_verify_asm(
    hash_ptr: *const u8,
    r_ptr: *const u8,
    s_ptr: *const u8,
    qx_ptr: *const u8,
    qy_ptr: *const u8,
) -> u8 {
    use aws_lc_rs::{
        digest,
        signature::{self, UnparsedPublicKey},
    };
    use std::panic::{catch_unwind, AssertUnwindSafe};

    if hash_ptr.is_null()
        || r_ptr.is_null()
        || s_ptr.is_null()
        || qx_ptr.is_null()
        || qy_ptr.is_null()
    {
        return 0;
    }

    let ok = catch_unwind(AssertUnwindSafe(|| unsafe {
        let hash = std::slice::from_raw_parts(hash_ptr, 32);
        let r = std::slice::from_raw_parts(r_ptr, 32);
        let s = std::slice::from_raw_parts(s_ptr, 32);
        let qx = std::slice::from_raw_parts(qx_ptr, 32);
        let qy = std::slice::from_raw_parts(qy_ptr, 32);

        let Ok(d) = digest::Digest::import_less_safe(hash, &digest::SHA256) else {
            return false;
        };

        let mut sig = [0u8; 64];
        sig[..32].copy_from_slice(r);
        sig[32..].copy_from_slice(s);

        let mut pubkey = [0u8; 65];
        pubkey[0] = 0x04;
        pubkey[1..33].copy_from_slice(qx);
        pubkey[33..65].copy_from_slice(qy);

        let public_key = UnparsedPublicKey::new(&signature::ECDSA_P256_SHA256_FIXED, &pubkey);
        public_key.verify_digest(&d, &sig).is_ok()
    }));

    match ok {
        Ok(true) => 1,
        _ => 0,
    }
}
