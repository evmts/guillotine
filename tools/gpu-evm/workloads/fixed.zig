//! MathLab.sol in Zig: the same fixed-point routines on native integers. They predict the result
//! that every arithmetic transaction must store.
const std = @import("std");
const calldata = @import("calldata.zig");

pub const wad: u256 = 1_000_000_000_000_000_000;

pub fn run(seed: u256, rounds: usize) u256 {
    var acc = seed;
    for (0..rounds) |_| {
        const principal = acc % 1_000_000_000_000_000_000_000_000_000_000 + wad;
        const rate = wad + (acc >> 192) % 1_000_000_000_000_000;
        const debt = mulDiv(principal, pow(rate, 365), wad);
        const shares = mulDiv(acc, principal, debt);
        const root = std.math.sqrt(debt * wad);
        const y = ln(root % 1_000_000_000_000_000_000_000_000 + 1);
        const price = exp(@divTrunc(y, 2));
        acc = calldata.hash(5, .{ shares, debt, root, @bitCast(y), @bitCast(price) });
    }
    return acc;
}

pub fn mulDiv(a: u256, b: u256, d: u256) u256 {
    return @truncate(@as(u512, a) * b / d);
}

pub fn pow(base: u256, exponent: u256) u256 {
    var r = wad;
    var b = base;
    var n = exponent;
    while (n > 0) {
        if (n & 1 == 1) r = mulDiv(r, b, wad);
        n >>= 1;
        if (n > 0) b = mulDiv(b, b, wad);
    }
    return r;
}

/// (a * b) >> 96 with wrapping arithmetic, the step of both rational approximations.
fn step(a: i256, b: i256) i256 {
    return (a *% b) >> 96;
}

pub fn exp(input: i256) i256 {
    if (input <= -42139678854452767551) return 0;
    var x = @divTrunc(input << 78, 3814697265625);
    const ln2 = 54916777467707473351141471128;
    const k = (@divTrunc(x << 96, ln2) + (1 << 95)) >> 96;
    x -= k * ln2;
    const y = step(x + 1346386616545796478920950773328, x) + 57155421227552351082224309758442;
    var p = y + x - 94201549194550492254356042504812;
    p = step(p, y) + 28719021644029726153956944680412240;
    p = p *% x + (4385272521454847904659076985693276 << 96);
    var q = x - 2855989394907223263936484059900;
    q = step(q, x) + 50020603652535783019961831881945;
    q = step(q, x) - 533845033583426703283633433725380;
    q = step(q, x) + 3604857256930695427073651918689429;
    q = step(q, x) - 14423608567350463180887372962807573;
    q = step(q, x) + 26449188498355588339934803723976023;
    const r: u256 = @bitCast(@divTrunc(p, q));
    return @bitCast((r *% 3822833074963236453042738258902158003155416615667) >> @intCast(195 - k));
}

pub fn ln(input: u256) i256 {
    const k: i256 = @as(i256, 255 - @as(i256, @clz(input))) - 96;
    const x: i256 = @bitCast((input << @intCast(159 - k)) >> 159);
    var p = x + 3273285459638523848632254066296;
    p = step(p, x) + 24828157081833163892658089445524;
    p = step(p, x) + 43456485725739037958740375743393;
    p = step(p, x) - 11111509109440967052023855526967;
    p = step(p, x) - 45023709667254063763336534515857;
    p = step(p, x) - 14706773417378608786704636184526;
    p = p *% x -% (795164235651350426258249787498 << 96);
    var q = x + 5573035233440673466300451813936;
    q = step(q, x) + 71694874799317883764090561454958;
    q = step(q, x) + 283447036172924575727196451306956;
    q = step(q, x) + 401686690394027663651624208769553;
    q = step(q, x) + 204048457590392012362485061816622;
    q = step(q, x) + 31853899698501571402653359427138;
    q = step(q, x) + 909429971244387300277376558375;
    var r = @divTrunc(p, q) *% 1677202110996718588342820967067443963516166;
    r +%= 16597577552685614221487285958193947469193820559219878177908093499208371 *% k;
    r +%= 600920179829731861736702779321621459595472258049074101567377883020018308;
    return r >> 174;
}

test "known values" {
    // e and ln(2) with 18 decimals.
    try std.testing.expectEqual(@as(i256, 2718281828459045235), exp(1_000_000_000_000_000_000));
    try std.testing.expectEqual(@as(i256, 693147180559945309), ln(2_000_000_000_000_000_000));
    try std.testing.expectEqual(@as(i256, 0), ln(wad));
    try std.testing.expectEqual(@as(u256, 1100000000000000000), pow(1_100_000_000_000_000_000, 1));
    try std.testing.expectEqual(@as(u256, 1210000000000000000), pow(1_100_000_000_000_000_000, 2));
}
