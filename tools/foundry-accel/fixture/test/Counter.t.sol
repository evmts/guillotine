// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Counter} from "../src/Counter.sol";
import {Base} from "./Vm.sol";

/// Every property in this contract holds.
contract CounterTest is Base {
    Counter internal counter;

    function setUp() public {
        counter = new Counter();
    }

    function test_IncrementFromZero() public {
        counter.increment();
        vm.assertEq(counter.number(), 1);
    }

    function testFuzz_AddIsBounded(uint8 first, uint8 second) public {
        counter.add(first);
        counter.add(second);
        vm.assertEq(counter.number(), uint256(first) + uint256(second));
    }

    function testFuzz_AssumeFiltersInputs(uint256 value) public pure {
        vm.assume(value % 2 == 0);
        require(value % 2 == 0, "odd input passed vm.assume");
    }

    function testFuzz_MixedAbiTypes(
        address who,
        bool flag,
        bytes32 tag,
        int64 delta,
        bytes calldata blob,
        uint256[] calldata values,
        string calldata label
    ) public pure {
        uint256 total = uint256(uint160(who)) % 7 + (flag ? 1 : 0) + uint256(tag) % 3;
        total += delta < 0 ? 1 : 2;
        total += blob.length + values.length + bytes(label).length;
        vm.assertTrue(total >= 1);
    }

    function testFuzz_StoreLoadRoundTrip(bytes32 slot, bytes32 value) public {
        vm.store(address(counter), slot, value);
        require(vm.load(address(counter), slot) == value, "store/load mismatch");
    }

    function invariant_NumberBoundedByCalls() public view {
        vm.assertLe(counter.number(), counter.calls() * 255);
    }
}
