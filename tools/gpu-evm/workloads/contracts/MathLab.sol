// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Fixed-point arithmetic as DeFi contracts use it: 512-bit mulDiv, square root, compound
/// interest by repeated squaring, and the exponential and logarithm with rational approximations
/// (constants of the public Remco Bloemen / Solmate routines). Results are stored per sender.
contract MathLab {
    uint256 private constant WAD = 1e18;

    mapping(address => uint256) public results; // slot 0

    error Overflow();
    error Undefined();

    /// `rounds` rounds of interest accrual and pricing, each depending on the one before.
    function run(uint256 seed, uint256 rounds) external returns (uint256 acc) {
        acc = seed;
        for (uint256 i = 0; i < rounds; ++i) {
            uint256 principal = (acc % 1e30) + WAD;
            uint256 rate = WAD + (acc >> 192) % 1e15;
            uint256 debt = mulDiv(principal, pow(rate, 365), WAD);
            uint256 shares = mulDiv(acc, principal, debt);
            uint256 root = sqrt(debt * WAD);
            int256 y = ln(int256((root % 1e24) + 1));
            uint256 price = uint256(exp(y / 2));
            acc = uint256(keccak256(abi.encode(shares, debt, root, y, price)));
        }
        results[msg.sender] = acc;
    }

    /// floor(a * b / d) with a 512-bit intermediate product.
    function mulDiv(uint256 a, uint256 b, uint256 d) public pure returns (uint256 r) {
        unchecked {
            uint256 lo;
            uint256 hi;
            assembly {
                let mm := mulmod(a, b, not(0))
                lo := mul(a, b)
                hi := sub(sub(mm, lo), lt(mm, lo))
            }
            if (hi == 0) return lo / d;
            if (d <= hi) revert Overflow();
            uint256 rem;
            assembly {
                rem := mulmod(a, b, d)
                hi := sub(hi, gt(rem, lo))
                lo := sub(lo, rem)
            }
            uint256 twos = d & (0 - d);
            assembly {
                d := div(d, twos)
                lo := div(lo, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            lo |= hi * twos;
            uint256 inverse = (3 * d) ^ 2;
            inverse *= 2 - d * inverse;
            inverse *= 2 - d * inverse;
            inverse *= 2 - d * inverse;
            inverse *= 2 - d * inverse;
            inverse *= 2 - d * inverse;
            inverse *= 2 - d * inverse;
            return lo * inverse;
        }
    }

    /// floor(sqrt(x)).
    function sqrt(uint256 x) public pure returns (uint256 r) {
        if (x == 0) return 0;
        unchecked {
            uint256 y = x;
            r = 1;
            if (y >> 128 > 0) (y, r) = (y >> 128, r << 64);
            if (y >> 64 > 0) (y, r) = (y >> 64, r << 32);
            if (y >> 32 > 0) (y, r) = (y >> 32, r << 16);
            if (y >> 16 > 0) (y, r) = (y >> 16, r << 8);
            if (y >> 8 > 0) (y, r) = (y >> 8, r << 4);
            if (y >> 4 > 0) (y, r) = (y >> 4, r << 2);
            if (y >> 2 > 0) r <<= 1;
            for (uint256 i = 0; i < 7; ++i) r = (r + x / r) >> 1;
            uint256 q = x / r;
            return r < q ? r : q;
        }
    }

    /// base^n with 18 decimals, rounding down at every step.
    function pow(uint256 base, uint256 n) public pure returns (uint256 r) {
        r = WAD;
        while (n > 0) {
            if (n & 1 == 1) r = mulDiv(r, base, WAD);
            n >>= 1;
            if (n > 0) base = mulDiv(base, base, WAD);
        }
    }

    /// e^x with 18 decimals.
    function exp(int256 x) public pure returns (int256 r) {
        unchecked {
            if (x <= -42139678854452767551) return 0;
            if (x >= 135305999368893231589) revert Overflow();
            x = (x << 78) / 5 ** 18;
            int256 k = ((x << 96) / 54916777467707473351141471128 + 2 ** 95) >> 96;
            x = x - k * 54916777467707473351141471128;
            int256 y = x + 1346386616545796478920950773328;
            y = ((y * x) >> 96) + 57155421227552351082224309758442;
            int256 p = y + x - 94201549194550492254356042504812;
            p = ((p * y) >> 96) + 28719021644029726153956944680412240;
            p = p * x + (4385272521454847904659076985693276 << 96);
            int256 q = x - 2855989394907223263936484059900;
            q = ((q * x) >> 96) + 50020603652535783019961831881945;
            q = ((q * x) >> 96) - 533845033583426703283633433725380;
            q = ((q * x) >> 96) + 3604857256930695427073651918689429;
            q = ((q * x) >> 96) - 14423608567350463180887372962807573;
            q = ((q * x) >> 96) + 26449188498355588339934803723976023;
            assembly {
                r := sdiv(p, q)
            }
            r = int256((uint256(r) * 3822833074963236453042738258902158003155416615667) >> uint256(195 - k));
        }
    }

    /// Natural logarithm with 18 decimals.
    function ln(int256 x) public pure returns (int256 r) {
        if (x <= 0) revert Undefined();
        unchecked {
            int256 k = int256(log2(uint256(x))) - 96;
            x <<= uint256(159 - k);
            x = int256(uint256(x) >> 159);
            int256 p = x + 3273285459638523848632254066296;
            p = ((p * x) >> 96) + 24828157081833163892658089445524;
            p = ((p * x) >> 96) + 43456485725739037958740375743393;
            p = ((p * x) >> 96) - 11111509109440967052023855526967;
            p = ((p * x) >> 96) - 45023709667254063763336534515857;
            p = ((p * x) >> 96) - 14706773417378608786704636184526;
            p = p * x - (795164235651350426258249787498 << 96);
            int256 q = x + 5573035233440673466300451813936;
            q = ((q * x) >> 96) + 71694874799317883764090561454958;
            q = ((q * x) >> 96) + 283447036172924575727196451306956;
            q = ((q * x) >> 96) + 401686690394027663651624208769553;
            q = ((q * x) >> 96) + 204048457590392012362485061816622;
            q = ((q * x) >> 96) + 31853899698501571402653359427138;
            q = ((q * x) >> 96) + 909429971244387300277376558375;
            assembly {
                r := sdiv(p, q)
            }
            r *= 1677202110996718588342820967067443963516166;
            r += 16597577552685614221487285958193947469193820559219878177908093499208371 * k;
            r += 600920179829731861736702779321621459595472258049074101567377883020018308;
            r >>= 174;
        }
    }

    /// floor(log2(x)) for x > 0.
    function log2(uint256 x) public pure returns (uint256 r) {
        assembly {
            r := shl(7, lt(0xffffffffffffffffffffffffffffffff, x))
            r := or(r, shl(6, lt(0xffffffffffffffff, shr(r, x))))
            r := or(r, shl(5, lt(0xffffffff, shr(r, x))))
            r := or(r, shl(4, lt(0xffff, shr(r, x))))
            r := or(r, shl(3, lt(0xff, shr(r, x))))
            r := or(r, shl(2, lt(0xf, shr(r, x))))
            r := or(r, shl(1, lt(0x3, shr(r, x))))
            r := or(r, lt(0x1, shr(r, x)))
        }
    }
}
