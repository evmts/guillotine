//! Freestanding C ABI. The embedding VM owns all buffers and authenticates the witness hash.
const guest = @import("guest.zig");

/// Caller supplies aligned, disjoint workspace, witness and result memory.
export fn fault_proof_execute(bytes: [*]const u8, len: usize, ws: *guest.Workspace, result: *guest.Result) void {
    result.* = guest.execute(bytes[0..len], ws);
}

export fn fault_proof_workspace_size() usize {
    return @sizeOf(guest.Workspace);
}

export fn fault_proof_workspace_alignment() usize {
    return @alignOf(guest.Workspace);
}

/// Borrow RETURN/REVERT bytes until the next execution. Null for an invalid result range.
export fn fault_proof_output(ws: *const guest.Workspace, result: *const guest.Result) ?[*]const u8 {
    if (result.out_offset > guest.mem_cap) return null;
    if (result.out_size > guest.mem_cap - result.out_offset) return null;
    return ws.mem[@intCast(result.out_offset)..].ptr;
}
