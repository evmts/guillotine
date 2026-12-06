import { describe, expect, test } from 'bun:test';
import { Hash } from './hash.js';

describe('Hash', () => {
  test('fromString computes canonical Ethereum Keccak-256 digests', () => {
    expect(Hash.fromString('').toHex()).toBe(
      '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470',
    );
    expect(Hash.fromString('Transfer(address,address,uint256)').toHex()).toBe(
      '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef',
    );
    expect(Hash.fromString('hello').toHex()).toBe(
      '0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8',
    );
    // Repeated 64-byte string previously XOR-folded to 0x00..00.
    const repeated = 'a'.repeat(64);
    expect(Hash.fromString(repeated).isZero()).toBe(false);
    expect(Hash.fromString(repeated).toHex()).toBe(
      '0x1036d73cc8350b0635393d79759b10488165e792073f84d4462e22edec243b92',
    );
  });

  test('fromHex and fromBytes roundtrip', () => {
    const hex = '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef';
    const h = Hash.fromHex(hex);
    expect(h.toHex()).toBe(hex);
    expect(Hash.fromBytes(h.toBytes()).equals(h)).toBe(true);
    expect(Hash.zero().isZero()).toBe(true);
  });
});
