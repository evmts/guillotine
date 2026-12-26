// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IPayout {
    function transfer(address to, uint256 value) external returns (bool);
}

/// Merkle distributor: a claim proves membership with a sorted-pair keccak proof, sets one bit
/// of the claimed bitmap and pays out. Without a token the amount goes to an internal ledger,
/// so claims share only the bitmap word (256 neighbouring indexes).
contract Airdrop {
    event Claimed(uint256 index, address account, uint256 amount);

    error AlreadyClaimed(uint256 index);
    error InvalidProof(bytes32 root);

    IPayout public token; // slot 0
    bytes32 public merkleRoot; // slot 1
    mapping(uint256 word => uint256) private _claimed; // slot 2
    mapping(address account => uint256) public points; // slot 3

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimed[index >> 8] >> (index & 255) & 1 == 1;
    }

    function claim(uint256 index, address account, uint256 amount, bytes32[] calldata proof) external {
        if (isClaimed(index)) revert AlreadyClaimed(index);
        bytes32 node = keccak256(abi.encodePacked(index, account, amount));
        for (uint256 i = 0; i < proof.length; ++i) node = _pair(node, proof[i]);
        if (node != merkleRoot) revert InvalidProof(node);
        _claimed[index >> 8] |= 1 << (index & 255);
        if (address(token) == address(0)) {
            points[account] += amount;
        } else {
            require(token.transfer(account, amount), "MerkleDistributor: Transfer failed.");
        }
        emit Claimed(index, account, amount);
    }

    function _pair(bytes32 a, bytes32 b) private pure returns (bytes32 h) {
        (bytes32 lo, bytes32 hi) = a <= b ? (a, b) : (b, a);
        assembly ("memory-safe") {
            mstore(0x00, lo)
            mstore(0x20, hi)
            h := keccak256(0x00, 0x40)
        }
    }
}
