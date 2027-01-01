// SPDX-License-Identifier: MIT
pragma solidity >=0.8.24;

// Held-out contracts for PORT-4349. Each one does work a page or a CI job runs
// locally: quoting a route, checking an allowlist proof, sorting. The last two
// exist to defeat static jump resolution.

contract Quote {
    // Best output over a set of constant-product pools, 0.3% fee.
    function run(uint256 amountIn) external pure returns (uint256 best) {
        unchecked {
            for (uint256 i = 1; i <= 64; i++) {
                uint256 x = 1e21 * i + 7919 * i * i;
                uint256 y = 3e24 / i + i * 104729;
                uint256 fee = amountIn * 997;
                uint256 out = (fee * y) / (x * 1000 + fee);
                if (out > best) best = out;
            }
        }
    }
}

contract CheckedQuote {
    // The same job with checked arithmetic and an internal helper.
    function out(uint256 a, uint256 x, uint256 y) internal pure returns (uint256) {
        require(x > 0 && y > 0, "empty pool");
        uint256 fee = a * 997;
        return (fee * y) / (x * 1000 + fee);
    }

    function run(uint256 amountIn) external pure returns (uint256 total) {
        for (uint256 i = 1; i <= 64; i++) {
            total += out(amountIn / i + 1, 1e21 * i, 3e24 / i);
            total ^= out(amountIn + i, 5e20 + i, 2e24);
        }
    }
}

contract Merkle {
    // Recompute a 24-level root, the shape of an airdrop or allowlist proof.
    function run(uint256 seed) external pure returns (bytes32 node) {
        node = keccak256(abi.encodePacked(seed));
        for (uint256 i = 0; i < 24; i++) {
            bytes32 sibling = bytes32(seed ^ (i * 0x9e3779b97f4a7c15));
            node = node < sibling ? keccak256(abi.encodePacked(node, sibling)) : keccak256(abi.encodePacked(sibling, node));
        }
    }
}

contract Sort {
    // Insertion sort of 48 generated words in memory.
    function run(uint256 seed) external pure returns (uint256 digest) {
        uint256[] memory a = new uint256[](48);
        for (uint256 i = 0; i < a.length; i++) {
            unchecked { seed = seed * 6364136223846793005 + 1442695040888963407; }
            a[i] = (seed >> 33) & 0xffffffff;
        }
        for (uint256 i = 1; i < a.length; i++) {
            uint256 v = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > v) { a[j] = a[j - 1]; j--; }
            a[j] = v;
        }
        for (uint256 i = 1; i < a.length; i++) {
            require(a[i - 1] <= a[i], "unsorted");
            digest = (digest << 5) ^ a[i];
        }
    }
}

contract Recursion {
    function fib(uint256 n) internal pure returns (uint256) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    function run(uint256 n) external pure returns (uint256) { return fib(10 + (n % 4)); }
}

contract Pointers {
    function twice(uint256 x) internal pure returns (uint256) { unchecked { return x * 2 + 1; } }
    function half(uint256 x) internal pure returns (uint256) { return x / 2; }
    function mix(uint256 x) internal pure returns (uint256) { return x ^ (x >> 7); }
    function run(uint256 x) external pure returns (uint256) {
        function(uint256) internal pure returns (uint256)[3] memory f = [twice, half, mix];
        for (uint256 i = 0; i < 60; i++) x = f[(x ^ i) % 3](x);
        return x;
    }
}
