// Exceptional halts that Solidity never emits. The first calldata word selects one.
object "Trap" {
    code {
        switch calldataload(0)
        // stack underflow
        case 7 { verbatim_0i_0o(hex"505050505050505050505050505050505050") }
        // jump to pc 0, which holds PUSH0 and no JUMPDEST
        case 8 { verbatim_0i_0o(hex"5f56") }
        // undefined opcode
        case 9 { verbatim_0i_0o(hex"0c") }
        // RETURNDATACOPY of one byte while the return data is empty
        case 10 { verbatim_0i_0o(hex"60015f5f3e") }
        // stack overflow: a loop that pushes 16 words and jumps back to itself (PC - 17)
        case 11 { verbatim_0i_0o(hex"5b5f5f5f5f5f5f5f5f5f5f5f5f5f5f5f5f58601190035600") }
        default { return(0, 0) }
        invalid()
    }
}
