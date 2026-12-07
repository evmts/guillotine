// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// The cheatcodes the fixture uses, at Foundry's cheatcode address.
interface Vm {
    function assume(bool condition) external pure;
    function assertTrue(bool condition) external pure;
    function assertEq(uint256 left, uint256 right) external pure;
    function assertLe(uint256 left, uint256 right) external pure;
    function store(address target, bytes32 slot, bytes32 value) external;
    function load(address target, bytes32 slot) external view returns (bytes32);
    function prank(address sender) external;
}

abstract contract Base {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
}
