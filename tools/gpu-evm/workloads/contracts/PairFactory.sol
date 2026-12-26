// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Pair} from "./Pair.sol";

/// Creates pools with CREATE2, so that a router can compute their addresses.
contract PairFactory {
    event PairCreated(address indexed token0, address indexed token1, address pair, uint256 count);

    error IdenticalTokens();
    error PairExists();

    address public feeTo; // slot 0
    address public feeToSetter; // slot 1
    mapping(address => mapping(address => address)) public getPair; // slot 2
    address[] public allPairs; // slot 3

    function allPairsLength() external view returns (uint256) {
        return allPairs.length;
    }

    function createPair(address a, address b) external returns (address pair) {
        if (a == b) revert IdenticalTokens();
        (address token0, address token1) = a < b ? (a, b) : (b, a);
        if (token0 == address(0) || getPair[token0][token1] != address(0)) revert PairExists();
        bytes32 salt = keccak256(abi.encodePacked(token0, token1));
        Pair created = new Pair{salt: salt}();
        created.initialize(token0, token1);
        pair = address(created);
        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
        allPairs.push(pair);
        emit PairCreated(token0, token1, pair, allPairs.length);
    }
}
