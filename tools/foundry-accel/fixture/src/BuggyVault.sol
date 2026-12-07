// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Share ledger with a deliberate accounting bug in `withdrawAll`.
contract BuggyVault {
    mapping(address => uint256) public balanceOf;
    uint256 public totalDeposits;
    uint256 public accounted;

    function deposit(uint96 amount) external {
        balanceOf[msg.sender] += amount;
        totalDeposits += amount;
        accounted += amount;
    }

    function withdraw(uint96 amount) external {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        totalDeposits -= amount;
        accounted -= amount;
    }

    /// BUG: clears the balance and `totalDeposits` but leaves `accounted` stale.
    function withdrawAll() external {
        uint256 balance = balanceOf[msg.sender];
        require(balance > 0, "empty");
        balanceOf[msg.sender] = 0;
        totalDeposits -= balance;
    }

    /// Fee is 1% and must never reach 10,000; it does from amount 1,000,000 on.
    function fee(uint256 amount) external pure returns (uint256) {
        return amount / 100;
    }
}
