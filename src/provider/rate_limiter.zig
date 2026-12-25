//! Token-bucket rate limiter throttling outbound JSON-RPC requests.
const std = @import("std");
const clock = @import("clock.zig");

/// Token bucket rate limiter for controlling request rates
///
/// Implements the token bucket algorithm with configurable rate and burst capacity:
/// - Tokens are added at a constant rate (tokens_per_second)
/// - Up to max_tokens can be accumulated (burst capacity)
/// - Each request consumes one token
/// - Requests block when no tokens are available
///
/// Thread-safe for concurrent access via mutex.
pub const RateLimiter = struct {
    /// Maximum number of tokens (burst capacity)
    max_tokens: u64,

    /// Rate at which tokens are added (per second)
    tokens_per_second: u64,

    /// Whole tokens available now
    current_tokens: u64,

    /// Credit toward the next token, in billionths of a token. Zero while the bucket is full.
    fraction: u64,

    /// Last time tokens were added
    last_refill: i96,

    /// Mutex for thread-safe access
    mutex: std.Io.Mutex,

    /// Configuration for rate limiter
    pub const Config = struct {
        /// Maximum burst size (default: 20 requests)
        max_tokens: u64 = 20,

        /// Requests per second (default: 10 requests/sec)
        tokens_per_second: u64 = 10,
    };

    pub const Error = error{
        RateLimitExceeded,
        InvalidConfiguration,
    };

    /// Initialize a new rate limiter with the given configuration
    pub fn init(config: Config) Error!RateLimiter {
        if (config.max_tokens == 0) {
            return Error.InvalidConfiguration;
        }
        if (config.tokens_per_second == 0) {
            return Error.InvalidConfiguration;
        }

        return RateLimiter{
            .max_tokens = config.max_tokens,
            .tokens_per_second = config.tokens_per_second,
            .current_tokens = config.max_tokens,
            .fraction = 0,
            .last_refill = clock.nanoTimestamp(),
            .mutex = .init,
        };
    }

    /// Try to acquire a token without blocking
    /// Returns true if token was acquired, false if rate limit would be exceeded
    pub fn tryAcquire(self: *RateLimiter) bool {
        return self.acquireOrDelay() == null;
    }

    /// Take a token, or return the nanoseconds until the next one is due.
    fn acquireOrDelay(self: *RateLimiter) ?u64 {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);

        self.refillTokens();

        if (self.current_tokens >= 1) {
            self.current_tokens -= 1;
            return null;
        }

        // Rounded up, so the token is there when the wait ends. `fraction` is below one token.
        return (std.time.ns_per_s - self.fraction - 1) / self.tokens_per_second + 1;
    }

    /// Acquire a token, blocking if necessary
    /// Returns error.RateLimitExceeded if token cannot be acquired
    pub fn acquire(self: *RateLimiter) Error!void {
        if (!self.tryAcquire()) {
            return Error.RateLimitExceeded;
        }
    }

    /// Wait and acquire a token, sleeping until the next one is due
    /// Sleeps again when another thread takes that token first
    pub fn waitAndAcquire(self: *RateLimiter) std.Io.Cancelable!void {
        while (self.acquireOrDelay()) |delay_ns| try clock.sleep(delay_ns);
    }

    /// Refill tokens based on elapsed time since last refill
    /// Must be called with mutex held
    fn refillTokens(self: *RateLimiter) void {
        self.refillAt(clock.nanoTimestamp());
    }

    fn refillAt(self: *RateLimiter, now: i96) void {
        if (now <= self.last_refill) return;
        const elapsed: u128 = @intCast(now - self.last_refill);
        self.last_refill = now;

        // Billionths of a token. The remainder carries over, so the rate holds however
        // often the bucket is refilled.
        const credit = elapsed *| self.tokens_per_second +| self.fraction;
        const tokens = credit / std.time.ns_per_s;
        if (tokens >= self.max_tokens - self.current_tokens) {
            self.current_tokens = self.max_tokens;
            self.fraction = 0;
            return;
        }
        self.current_tokens += @intCast(tokens);
        self.fraction = @intCast(credit % std.time.ns_per_s);
    }

    /// Reset the rate limiter to full capacity
    pub fn reset(self: *RateLimiter) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);

        self.current_tokens = self.max_tokens;
        self.fraction = 0;
        self.last_refill = clock.nanoTimestamp();
    }

    /// Get current available tokens (for testing/monitoring)
    pub fn getAvailableTokens(self: *RateLimiter) u64 {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);

        self.refillTokens();
        return self.current_tokens;
    }
};

// Tests
test "RateLimiter initialization" {
    const limiter = try RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 5,
    });
    try std.testing.expectEqual(@as(u64, 10), limiter.max_tokens);
    try std.testing.expectEqual(@as(u64, 5), limiter.tokens_per_second);
    try std.testing.expectEqual(@as(u64, 10), limiter.current_tokens);
}

test "RateLimiter default configuration" {
    const limiter = try RateLimiter.init(.{});
    try std.testing.expectEqual(@as(u64, 20), limiter.max_tokens);
    try std.testing.expectEqual(@as(u64, 10), limiter.tokens_per_second);
}

test "RateLimiter invalid configuration - zero max tokens" {
    const result = RateLimiter.init(.{
        .max_tokens = 0,
        .tokens_per_second = 10,
    });
    try std.testing.expectError(error.InvalidConfiguration, result);
}

test "RateLimiter invalid configuration - zero tokens per second" {
    const result = RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 0,
    });
    try std.testing.expectError(error.InvalidConfiguration, result);
}

test "RateLimiter tryAcquire success" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 5,
        .tokens_per_second = 10,
    });

    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expectEqual(@as(u64, 4), limiter.current_tokens);
}

test "RateLimiter tryAcquire exhaustion" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 3,
        .tokens_per_second = 10,
    });

    // Acquire all tokens
    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expect(limiter.tryAcquire());

    // Should fail now
    try std.testing.expect(!limiter.tryAcquire());
}

test "RateLimiter acquire success" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 5,
        .tokens_per_second = 10,
    });

    try limiter.acquire();
    try std.testing.expectEqual(@as(u64, 4), limiter.current_tokens);
}

test "RateLimiter acquire fails when exhausted" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 2,
        .tokens_per_second = 10,
    });

    try limiter.acquire();
    try limiter.acquire();

    const result = limiter.acquire();
    try std.testing.expectError(error.RateLimitExceeded, result);
}

test "RateLimiter burst capacity" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 5,
    });

    // Should be able to burst up to max_tokens
    var i: u64 = 0;
    while (i < 10) : (i += 1) {
        try std.testing.expect(limiter.tryAcquire());
    }

    // Next one should fail
    try std.testing.expect(!limiter.tryAcquire());
}

test "RateLimiter token refill" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 5, // 5 tokens per second
    });

    // Consume all tokens
    var i: u64 = 0;
    while (i < 10) : (i += 1) {
        try std.testing.expect(limiter.tryAcquire());
    }

    // Move the last refill one second into the past: 5 tokens are due. Real time
    // that passes while the test runs can add more, at most `late` of them.
    const start = clock.nanoTimestamp();
    limiter.last_refill -= std.time.ns_per_s;

    var refilled: u64 = 0;
    while (limiter.tryAcquire()) refilled += 1;
    const late: u64 = @intCast(@divFloor((clock.nanoTimestamp() - start) * 5, std.time.ns_per_s) + 1);
    try std.testing.expect(refilled >= 5);
    try std.testing.expect(refilled <= 5 + late);
}

test "RateLimiter refill respects max tokens" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 5,
        .tokens_per_second = 10,
    });

    // Don't consume any tokens; a full second of refill is due.
    limiter.last_refill -= std.time.ns_per_s;

    // Should still be at max, not exceeded
    try std.testing.expectEqual(@as(u64, 5), limiter.getAvailableTokens());
}

test "RateLimiter reset" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 5,
        .tokens_per_second = 10,
    });

    // Consume all tokens
    var i: u64 = 0;
    while (i < 5) : (i += 1) {
        try limiter.acquire();
    }

    try std.testing.expectEqual(@as(u64, 0), limiter.current_tokens);

    // Reset should restore all tokens
    limiter.reset();
    try std.testing.expectEqual(@as(u64, 5), limiter.current_tokens);
}

test "RateLimiter getAvailableTokens" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 5,
    });

    try std.testing.expectEqual(@as(u64, 10), limiter.getAvailableTokens());

    try limiter.acquire();
    try std.testing.expectEqual(@as(u64, 9), limiter.getAvailableTokens());
}

test "RateLimiter concurrent access" {
    const ThreadContext = struct {
        limiter: *RateLimiter,
        success_count: *std.atomic.Value(u32),
        /// Non-zero when a worker's sleep failed; holds the error's integer value.
        sleep_error: *std.atomic.Value(u16),

        fn worker(ctx: *@This()) void {
            var i: u32 = 0;
            while (i < 5) : (i += 1) {
                if (ctx.limiter.tryAcquire()) {
                    _ = ctx.success_count.fetchAdd(1, .monotonic);
                }
                clock.sleep(10 * std.time.ns_per_ms) catch |err| {
                    ctx.sleep_error.store(@intFromError(err), .monotonic);
                    return;
                };
            }
        }
    };

    var limiter = try RateLimiter.init(.{
        .max_tokens = 20,
        .tokens_per_second = 100,
    });

    var success_count = std.atomic.Value(u32).init(0);
    var sleep_error = std.atomic.Value(u16).init(0);
    var context = ThreadContext{
        .limiter = &limiter,
        .success_count = &success_count,
        .sleep_error = &sleep_error,
    };

    // Spawn multiple threads
    const thread1 = try std.Thread.spawn(.{}, ThreadContext.worker, .{&context});
    const thread2 = try std.Thread.spawn(.{}, ThreadContext.worker, .{&context});

    thread1.join();
    thread2.join();
    try std.testing.expectEqual(@as(u16, 0), sleep_error.load(.monotonic));

    // Should have acquired some tokens from concurrent access
    const final_count = success_count.load(.monotonic);
    try std.testing.expect(final_count > 0);
    try std.testing.expect(final_count <= 20);
}

test "RateLimiter waitAndAcquire" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 2,
        .tokens_per_second = 10, // 10 tokens/sec = 100ms per token
    });

    // Consume all tokens. The next one is due 100ms after the first leaves the full bucket.
    const start = clock.nanoTimestamp();
    try limiter.acquire();
    try limiter.acquire();

    // This should wait for a token to become available
    try limiter.waitAndAcquire();

    const elapsed = clock.nanoTimestamp() - start;

    try std.testing.expect(elapsed >= 100 * std.time.ns_per_ms);
}

test "RateLimiter high throughput rate" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 100,
        .tokens_per_second = 100,
    });

    // Should be able to burst 100 requests immediately
    var i: u64 = 0;
    while (i < 100) : (i += 1) {
        try std.testing.expect(limiter.tryAcquire());
    }
}

test "RateLimiter low rate limit" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 1,
        .tokens_per_second = 1,
    });

    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expect(!limiter.tryAcquire());

    // One second of refill is due.
    limiter.last_refill -= std.time.ns_per_s;

    // Should be able to acquire one more
    try std.testing.expect(limiter.tryAcquire());
}

test "RateLimiter fractional token accumulation" {
    var limiter = try RateLimiter.init(.{
        .max_tokens = 10,
        .tokens_per_second = 2, // 2 tokens per second = 0.5 seconds per token
    });

    // Consume all tokens
    var i: u64 = 0;
    while (i < 10) : (i += 1) {
        try limiter.acquire();
    }

    // Half a second of refill is due: exactly one token, plus at most `late` more
    // for real time that passes while the test runs.
    const start = clock.nanoTimestamp();
    limiter.last_refill -= std.time.ns_per_s / 2;

    var refilled: u64 = 0;
    while (limiter.tryAcquire()) refilled += 1;
    const late: u64 = @intCast(@divFloor((clock.nanoTimestamp() - start) * 2, std.time.ns_per_s) + 1);
    try std.testing.expect(refilled >= 1);
    try std.testing.expect(refilled <= 1 + late);
}

test "RateLimiter keeps the fraction of a token between refills" {
    var limiter = try RateLimiter.init(.{ .max_tokens = 10, .tokens_per_second = 10 });
    while (limiter.tryAcquire()) {}

    // Poll every 150 ms for three seconds: 1.5 tokens are due each time, 30 in total.
    const start = clock.nanoTimestamp();
    var acquired: u64 = 0;
    for (0..20) |_| {
        limiter.last_refill -= 150 * std.time.ns_per_ms;
        while (limiter.tryAcquire()) acquired += 1;
    }
    const late: u64 = @intCast(@divFloor((clock.nanoTimestamp() - start) * 10, std.time.ns_per_s) + 1);
    try std.testing.expect(acquired >= 30);
    try std.testing.expect(acquired <= 30 + late);
}

test "RateLimiter refill does not overflow at the largest rate" {
    const max: u64 = std.math.maxInt(u64);
    var limiter = try RateLimiter.init(.{ .max_tokens = max, .tokens_per_second = max });
    try limiter.acquire();
    limiter.last_refill -= std.time.ns_per_day;
    try std.testing.expectEqual(max, limiter.getAvailableTokens());
}

test "RateLimiter refill matches exact arithmetic over random steps" {
    var prng = std.Random.DefaultPrng.init(0x7_0c_e2);
    const random = prng.random();
    for (0..200) |_| {
        const rate = random.intRangeAtMost(u64, 1, 10_000);
        var limiter = try RateLimiter.init(.{ .max_tokens = std.math.maxInt(u64), .tokens_per_second = rate });
        limiter.current_tokens = 0;
        const start = limiter.last_refill;
        var now = start;
        for (0..50) |_| {
            now += random.intRangeAtMost(u32, 0, 400 * std.time.ns_per_ms);
            limiter.refillAt(now);
            // One division over the whole history has no rounding to carry between steps.
            const due: u64 = @intCast(@divFloor(@as(i256, now - start) * rate, std.time.ns_per_s));
            try std.testing.expectEqual(due, limiter.current_tokens);
        }
    }
}

test "RateLimiter waits only for the missing part of a token" {
    var limiter = try RateLimiter.init(.{ .max_tokens = 1, .tokens_per_second = 10 });
    limiter.current_tokens = 0;
    limiter.fraction = std.time.ns_per_s / 4 * 3;
    // A refill time in the future holds the bucket still.
    limiter.last_refill = std.math.maxInt(i96);
    try std.testing.expectEqual(@as(?u64, 25 * std.time.ns_per_ms), limiter.acquireOrDelay());
}
