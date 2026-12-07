// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Counter whose value never exceeds 255 per mutating call.
contract Counter {
    uint256 public number;
    uint256 public calls;

    function increment() external {
        number += 1;
        calls += 1;
    }

    function add(uint8 amount) external {
        number += amount;
        calls += 1;
    }

    function reset() external {
        number = 0;
        calls = 0;
    }
}
