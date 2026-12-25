// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Memory-bound work: quicksort of a pseudo-random array, a sieve of Eratosthenes over bytes,
/// and string building with MCOPY. The result is stored per sender.
contract Sorter {
    mapping(address => uint256) public digests; // slot 0

    error NotSorted(uint256 index);

    function sort(uint256 seed, uint256 n) external returns (uint256 digest) {
        uint256[] memory a = new uint256[](n);
        unchecked {
            for (uint256 i = 0; i < n; ++i) {
                seed = seed * 6364136223846793005 + 1442695040888963407;
                a[i] = seed >> 64;
            }
            if (n > 1) _quick(a, 0, n - 1);
            digest = n;
            for (uint256 i = 0; i < n; ++i) {
                if (i > 0 && a[i - 1] > a[i]) revert NotSorted(i);
                digest = digest * 31 + a[i];
            }
        }
        digests[msg.sender] = digest;
    }

    function sieve(uint256 limit) external returns (uint256 count) {
        bytes memory composite = new bytes(limit + 1);
        unchecked {
            for (uint256 i = 2; i <= limit; ++i) {
                if (composite[i] != 0) continue;
                ++count;
                for (uint256 j = i * i; j <= limit; j += i) composite[j] = 0x01;
            }
        }
        digests[msg.sender] = count;
    }

    function text(uint256 seed, uint256 parts) external returns (bytes32 digest) {
        bytes memory out;
        for (uint256 i = 0; i < parts; ++i) {
            bytes memory part = abi.encodePacked('{"id":', _decimal(uint256(keccak256(abi.encode(seed, i)))), "}");
            out = i == 0 ? part : bytes.concat(out, ",", part);
        }
        digest = keccak256(out);
        digests[msg.sender] = uint256(digest);
    }

    function _quick(uint256[] memory a, uint256 lo, uint256 hi) private pure {
        unchecked {
            while (lo < hi) {
                uint256 pivot = a[(lo + hi) >> 1];
                uint256 i = lo;
                uint256 j = hi;
                while (true) {
                    while (a[i] < pivot) ++i;
                    while (a[j] > pivot) --j;
                    if (i >= j) break;
                    (a[i], a[j]) = (a[j], a[i]);
                    ++i;
                    --j;
                }
                if (j - lo < hi - j) {
                    if (lo < j) _quick(a, lo, j);
                    lo = j + 1;
                } else {
                    if (j + 1 < hi) _quick(a, j + 1, hi);
                    hi = j;
                }
            }
        }
    }

    function _decimal(uint256 value) private pure returns (bytes memory digits) {
        unchecked {
            uint256 length = 1;
            for (uint256 v = value; v >= 10; v /= 10) ++length;
            digits = new bytes(length);
            for (uint256 i = length; i > 0; --i) {
                digits[i - 1] = bytes1(uint8(48 + value % 10));
                value /= 10;
            }
        }
    }
}
