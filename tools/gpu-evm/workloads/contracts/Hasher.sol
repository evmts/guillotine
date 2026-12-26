// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Keccak-bound work: a hash chain over a buffer of `size` bytes, and the root of a complete
/// binary tree with `leaves` leaves built in memory. The result is stored per sender.
contract Hasher {
    mapping(address => bytes32) public digests; // slot 0

    error BadSize();

    function chain(bytes32 seed, uint256 rounds, uint256 size) external returns (bytes32 h) {
        if (size < 32 || size > 4096) revert BadSize();
        bytes memory buffer = new bytes(size);
        h = seed;
        for (uint256 i = 0; i < rounds; ++i) {
            assembly ("memory-safe") {
                mstore(add(buffer, 32), h)
                h := keccak256(add(buffer, 32), size)
            }
        }
        digests[msg.sender] = h;
    }

    function tree(bytes32 seed, uint256 leaves) external returns (bytes32) {
        if (leaves == 0 || leaves & (leaves - 1) != 0) revert BadSize();
        bytes32[] memory nodes = new bytes32[](leaves);
        for (uint256 i = 0; i < leaves; ++i) nodes[i] = keccak256(abi.encode(seed, i));
        for (uint256 n = leaves / 2; n > 0; n /= 2) {
            for (uint256 i = 0; i < n; ++i) nodes[i] = keccak256(abi.encode(nodes[2 * i], nodes[2 * i + 1]));
        }
        digests[msg.sender] = nodes[0];
        return nodes[0];
    }
}
