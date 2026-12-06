fn main() {
    #[cfg(feature = "jit")]
    evm2_jit_build::emit();
}
