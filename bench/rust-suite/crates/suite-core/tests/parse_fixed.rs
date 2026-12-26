use suite_core::parse_fixed;

#[test]
fn parse_fixed_left_pads_odd_length_and_short_hex() {
    // Odd digit count: the missing nibble is added on the left, not the right.
    assert_eq!(parse_fixed::<4>("0xabc"), [0x00, 0x00, 0x0a, 0xbc]);
    // Odd digit count that fills the full width once padded.
    assert_eq!(parse_fixed::<4>("0x1234567"), [0x01, 0x23, 0x45, 0x67]);
    // Exact width needs no padding.
    assert_eq!(parse_fixed::<4>("0x12345678"), [0x12, 0x34, 0x56, 0x78]);
    // Surrounding whitespace and an uppercase prefix are ignored.
    assert_eq!(parse_fixed::<4>(" 0Xabc\n"), [0x00, 0x00, 0x0a, 0xbc]);
    // Empty values decode to zero, with or without a prefix.
    assert_eq!(parse_fixed::<4>(""), [0u8; 4]);
    assert_eq!(parse_fixed::<4>("0x"), [0u8; 4]);
}
