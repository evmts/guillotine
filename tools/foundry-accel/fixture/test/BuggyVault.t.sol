// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BuggyVault} from "../src/BuggyVault.sol";
import {Base} from "./Vm.sol";

/// Every property in this contract is false; the accelerator must refute each one.
contract BuggyVaultTest is Base {
    BuggyVault internal vault;

    function setUp() public {
        vault = new BuggyVault();
    }

    function test_DepositIsFree() public {
        vault.deposit(5);
        require(vault.totalDeposits() == 0, "deposit changed totalDeposits");
    }

    function testFuzz_FeeStaysBelowCap(uint256 amount) public view {
        vm.assertTrue(vault.fee(amount) < 10_000);
    }

    function invariant_AccountingMatchesDeposits() public view {
        vm.assertEq(vault.accounted(), vault.totalDeposits());
    }
}

/// Uses a cheatcode the accelerator does not implement; reported as unsupported.
contract PrankTest is Base {
    function test_UsesPrank() public {
        vm.prank(address(1));
    }
}
