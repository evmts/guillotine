import { expect, test } from "bun:test";
import { Address, Bytes, GuillotineEvm, U256 } from "../../sdks/typescript/src";

const caller = Address.fromHex("0x1000000000000000000000000000000000000001");
const to = Address.fromHex("0x2000000000000000000000000000000000000002");
const call = { caller, to, value: U256.zero(), input: Bytes.empty(), gas: 100_000n };

test("a value transfer credits the recipient and debits the caller exactly once", async () => {
  using evm = await GuillotineEvm.create({ baseFee: 0n });
  await evm.setBalance(caller, U256.from(1_000));
  await evm.setBalance(to, U256.from(500));

  const result = await evm.call({ ...call, value: U256.from(100) });

  expect(result.success).toBe(true);
  expect((await evm.getBalance(caller)).toBigInt()).toBe(900n);
  expect((await evm.getBalance(to)).toBigInt()).toBe(600n);
});

test("SSTORE replaces the targeted slots without changing adjacent storage, code or balances", async () => {
  using evm = await GuillotineEvm.create({ baseFee: 0n });
  await evm.setBalance(caller, U256.from(1_000));
  await evm.setBalance(to, U256.from(2_000));
  // Store 0x11, 0x22 and 0x33 at slots 0, 1 and 2, then STOP.
  const code = "0x60116000556022600155603360025500";
  await evm.setCode(to, Bytes.fromHex(code));
  for (const [slot, value] of [0xaa, 0xbb, 0xcc, 0xdd].entries()) {
    await evm.setStorage(to, U256.from(slot), U256.from(value));
  }

  const result = await evm.call(call);

  expect(result.success).toBe(true);
  for (const [slot, expected] of [0x11n, 0x22n, 0x33n, 0xddn].entries()) {
    expect((await evm.getStorage(to, U256.from(slot))).toBigInt(), `slot ${slot}`).toBe(expected);
  }
  expect((await evm.getCode(to)).toHex()).toBe(code);
  expect((await evm.getBalance(caller)).toBigInt()).toBe(1_000n);
  expect((await evm.getBalance(to)).toBigInt()).toBe(2_000n);
});

test("successive calls increment the same counter while simulation leaves it unchanged", async () => {
  using evm = await GuillotineEvm.create({ baseFee: 0n });
  // SLOAD(0), add one, SSTORE(0), STOP.
  await evm.setCode(to, Bytes.fromHex("0x60016000540160005500"));
  const counter = async () => (await evm.getStorage(to, U256.zero())).toBigInt();

  expect((await evm.call(call)).success).toBe(true);
  expect(await counter()).toBe(1n);
  expect((await evm.simulate(call)).success).toBe(true);
  expect(await counter()).toBe(1n);
  expect((await evm.call(call)).success).toBe(true);
  expect(await counter()).toBe(2n);
});
