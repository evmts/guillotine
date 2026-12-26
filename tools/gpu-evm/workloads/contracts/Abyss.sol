// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Recursion that ends in a chosen way at a chosen depth. Every level writes one slot of the
/// sender before it calls the next level, so a failure always has state to roll back.
contract Abyss {
    event Caught(uint256 level, uint256 returned);
    event Reached(uint256 level);

    error Bottom(uint256 level, uint256 mode);

    address private constant TRAP = 0x7a00000000000000000000000000000000000A9D;

    mapping(address => mapping(uint256 level => uint256)) public marks; // slot 0

    /// mode 0: return. 1: revert with data. 2: revert without data. 3: panic. 4: INVALID.
    /// 5: endless loop. 6: memory expansion that cannot be paid. 7 to 11: Trap.yul.
    /// `caught` is the level that swallows the failure of the levels below; no level does
    /// when `caught` is not smaller than `depth`.
    function dive(uint256 depth, uint256 level, uint256 mode, uint256 caught, uint256 mark) external returns (uint256) {
        marks[tx.origin][level] = mark;
        if (level == depth) {
            emit Reached(level);
            _end(level, mode);
            return level;
        }
        bytes memory input = abi.encodeCall(this.dive, (depth, level + 1, mode, caught, mark));
        (bool ok, bytes memory output) = address(this).call(input);
        if (ok) return abi.decode(output, (uint256));
        if (level == caught) {
            emit Caught(level, output.length);
            return level;
        }
        assembly {
            revert(add(output, 32), mload(output))
        }
    }

    function _end(uint256 level, uint256 mode) private {
        if (mode == 0) return;
        if (mode == 1) revert Bottom(level, mode);
        if (mode == 2) revert();
        if (mode == 3) assert(level > type(uint256).max - 1);
        if (mode == 4) {
            assembly {
                invalid()
            }
        }
        if (mode == 5) while (true) level = level * 3 % 1000003;
        if (mode == 6) {
            assembly {
                mstore(0x7fffffff, 1)
            }
        }
        (bool ok,) = TRAP.call(abi.encode(mode));
        if (!ok) revert Bottom(level, mode);
    }
}
