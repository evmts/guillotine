# Provider

Ethereum JSON‑RPC clients over `std.http.Client`, for examples, tests and tools.

| Client | Results | Timeouts | Retries | Rate limit |
|---|---|---|---|---|
| `Provider` | Typed values | None | None | None |
| `transport.HttpTransport` | Raw JSON | Request and connection | Exponential backoff | Optional |

Neither client batches requests, caches results or supports subscriptions.

## `Provider`

- `eth_blockNumber` → `getBlockNumber() !u64`
- `eth_getBalance` → `getBalance(addr) !u256`, `getBalanceAtBlock(addr, block_tag) !u256`
- `eth_getTransactionCount` → `getTransactionCount(addr) !u64`, `getTransactionCountAtBlock(addr, block_tag) !u64`
- `eth_getBlockByNumber` → `getBlockByNumber(number, full_txs) !Block`, `getBlockByTag(block_tag, full_txs) !Block`
- `eth_getTransactionReceipt` → `getTransactionReceipt(tx_hash) ![]const u8`
- `eth_getCode` → `getCode(addr, block_tag) ![]u8`
- `eth_getStorageAt` → `getStorageAt(addr, slot, block_tag) !u256`
- `eth_call` → `call(from, to, gas, gas_price, value, data, block_tag) ![]u8`, where `from`, `gas`, `gas_price` and `value` may be null
- any other method → `request(method, params) ![]const u8`

### Interpreting an RPC failure

An HTTP 200 can contain a JSON-RPC error. In that case `Provider.request` returns
`error.JsonRpcError` and writes one warning such as
`JSON-RPC error category=invalid_params`. The warning omits the method, URL,
parameters, numeric error code and server message. Filter alerts by category.

| Category | Code | Where to start |
|---|---|---|
| `parse_error` | -32700 | Check request encoding. |
| `invalid_request` | -32600 | Check the JSON-RPC envelope. |
| `method_not_found` | -32601 | Confirm the selected node supports this method. |
| `invalid_params` | -32602 | Check argument types and order. |
| `internal_error` | -32603 | Inspect node health at the same time. |
| `server_error` | -32099 through -32000 | Check the provider’s documented limits and service status. |
| `other` | All remaining signed 32-bit codes | Check the application’s error mapping. |

A transport error can also return `error.JsonRpcError`. Look for the debug
entry `JSON-RPC transport error` to distinguish it. This client performs no
retries. Count attempts at the call site if the application retries.

### Using a provider

`Block` holds only `hash`, `number` and `timestamp`. The caller frees returned slices with the provider's allocator, and calls `deinit(allocator)` on a `Block`.

```zig
const std = @import("std");
const provider = @import("provider");
const Address = @import("voltaire").Address;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var p = try provider.Provider.init(allocator, "http://localhost:8545");
    defer p.deinit();

    const number = try p.getBlockNumber();
    const block = try p.getBlockByNumber(number, false);
    defer block.deinit(allocator);

    const address = try Address.fromHex("0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045");
    const balance = try p.getBalance(address);
    std.log.info("block {s}: {d} wei", .{ block.hash, balance });
}
```

`example_mainnet.zig` is a longer program that the tests compile.

## `transport.HttpTransport`

Parameters are a JSON array in text form. `ProviderConfig` checks the settings; pass them on yourself, because the transport takes plain values.

```zig
var config = try provider.ProviderConfig.init(allocator, "http://localhost:8545");
defer config.deinit(allocator);

var transport = try provider.transport.HttpTransport.init_with_rate_limiter(
    allocator,
    config.url,
    config.timeout_ms,
    config.connect_timeout_ms,
    config.max_retries,
    config.retry_delay_ms,
    config.rate_limit_per_second,
    config.burst_size,
);
defer transport.deinit();

const response = try transport.request("eth_chainId", "[]");
defer response.deinit(allocator);
```

- On POSIX systems, Zig interrupts blocking calls with SIGIO. Keep the signal disposition stable and any earlier `std.Io.Threaded` instance alive while requests run. Ignoring SIGIO or using a handler with `SA_RESTART` or `SA_RESETHAND` prevents reliable cancellation, so timed requests fail before connecting. Use an isolated process for clients embedded in a host that changes signal handling concurrently.
- The request timeout covers one attempt, from connecting to the last byte of the response. The connection timeout covers its DNS, TCP and TLS part. Zero sets no limit.
- `error.Timeout`, connection failures, HTTP 429 and other unsuccessful statuses are retried `max_retries` times, so a call can take several timeouts plus the backoff between them.
- A JSON‑RPC error is not a Zig error here. Check `response.error_info`.
- The transport ignores the user agent, custom headers and pool settings of `ProviderConfig`.
