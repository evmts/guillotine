//! Unit oracle: calls functions of the unmodified baseline by name, over protocol v1.
//!
//! `ops.zig`, generated from adapters/units.json, lists `.{ "name", function }`. The words of a
//! request and an answer follow from the function's types:
//!
//!     integer        fixed-width hex, two's complement      bool        0 or 1
//!     []const u8     hex, or - when empty                   [N]u8       hex
//!     other slice    count, then the items                  other array the items
//!     optional       0, or 1 and the value                  enum        its integer
//!     struct         the fields in order                    union       tag index, then the payload
//!     *const T       the value                              Allocator   no word
//!     *T, []T        the value; its content after the call follows the result
//!     error union    the value, or `err NAME`               void        no word
//!     f32, f64       its bits in hex, one NaN               ArrayList   like a slice
//!     hash map       count, then keys and values; a result is sorted by the text of its entries
//!
//! A result without words is written as -. A constant is an operation without parameters. One without a type of its own counts as u256.
const std = @import("std");
const list = @import("ops.zig").ops;
/// Only report the types. This compiles in a fraction of the time, since nothing is called.
const types_only = @hasDecl(@import("ops.zig"), "types_only");

extern "c" fn write(fd: c_int, buffer: [*]const u8, count: usize) isize;
extern "c" fn read(fd: c_int, buffer: [*]u8, count: usize) isize;
extern "c" fn exit(code: c_int) noreturn;
extern "c" fn malloc(size: usize) ?[*]u8;
extern fn unit_guard_init() c_int;
extern fn unit_guard(call: *const fn (*anyopaque) callconv(.c) void, context: *anyopaque) c_int;
extern fn unit_raise() noreturn;
extern fn unit_edges() u64;
extern var unit_watching: c_int;
/// With the argument `edges` an answer is a digest of the edges the call took, for the case generator.
var edges_only = false;

pub const panic = std.debug.FullPanic(onPanic);
fn onPanic(_: []const u8, _: ?usize) noreturn {
    unit_raise();
}
/// A refused input may be logged; stderr is for the oracle's own failures.
pub const std_options: std.Options = .{ .logFn = silent };
fn silent(comptime _: std.log.Level, comptime _: @TypeOf(.literal), comptime _: []const u8, _: anytype) void {}

fn die(comptime why: []const u8) noreturn {
    _ = write(2, "unit oracle: " ++ why ++ "\n", 14 + why.len);
    exit(3);
}

const Out = struct {
    buffer: []u8,
    len: usize = 0,
    fn put(self: *Out, text: []const u8) void {
        if (self.len + text.len > self.buffer.len) die("answers too long");
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
    }
    fn hex(self: *Out, bytes: []const u8) void {
        for (bytes) |b| self.put(&.{ "0123456789abcdef"[b >> 4], "0123456789abcdef"[b & 15] });
    }
    fn number(self: *Out, value: u64, base: u8) void {
        var digits: [64]u8 = undefined;
        var i: usize = digits.len;
        var v = value;
        while (true) {
            i -= 1;
            digits[i] = "0123456789abcdef"[@intCast(v % base)];
            v /= base;
            if (v == 0) break;
        }
        self.put(digits[i..]);
    }
    /// A list length or a union tag, without leading zeros as in a request.
    fn count(self: *Out, value: usize) void {
        self.put(" ");
        self.number(value, 16);
    }
    fn int(self: *Out, comptime T: type, value: T) void {
        const bits = @typeInfo(T).int.bits;
        const U = Bits(bits);
        const v: Bits(@max(bits, 8)) = @as(U, @bitCast(value));
        var i: usize = (bits + 3) / 4;
        if (i == 0) self.put(" 0") else self.put(" ");
        while (i > 0) {
            i -= 1;
            self.put(&.{"0123456789abcdef"[@as(usize, @intCast(@as(Bits(@max(bits, 8)), v >> @intCast(4 * i)) & 15))]});
        }
    }
};

const Words = struct {
    rest: []const u8,
    fn next(self: *Words) []const u8 {
        if (self.rest.len == 0) die("short request");
        var n: usize = 0;
        while (n < self.rest.len and self.rest[n] != ' ') n += 1;
        const word = self.rest[0..n];
        self.rest = self.rest[@min(n + 1, self.rest.len)..];
        return word;
    }
    fn int(self: *Words, comptime T: type) T {
        const bits = @typeInfo(T).int.bits;
        if (bits == 0) {
            _ = self.next();
            return 0;
        }
        const U = Bits(bits);
        return @bitCast(std.fmt.parseInt(U, self.next(), 16) catch die("a word does not fit its integer"));
    }
    fn count(self: *Words) usize {
        const n: usize = @intCast(self.int(u64));
        if (n > 1 << 20) die("list too long");
        return n;
    }
};

/// The unsigned type of `n` bits. The two pinned Zig versions name the builtin differently.
fn Bits(comptime n: comptime_int) type {
    return std.math.IntFittingRange(0, (1 << n) - 1);
}
fn isAllocator(comptime T: type) bool {
    return T == std.mem.Allocator;
}
fn Tag(comptime T: type) type {
    return @typeInfo(T).@"enum".tag_type;
}

/// Growable containers are built and read through their own functions, never field by field.
fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and std.mem.startsWith(u8, @typeName(T), "array_list.") and @hasField(T, "items") and @hasDecl(T, "fromOwnedSlice");
}
fn isMap(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or std.mem.indexOf(u8, @typeName(T)[0..@min(16, @typeName(T).len)], "hash_map.") == null) return false;
    return @hasDecl(T, "KV") and @hasDecl(T, "put") and @hasDecl(T, "iterator") and (@hasDecl(T, "empty") or @hasField(T, "allocator"));
}
fn Items(comptime T: type) type {
    return @FieldType(T, "items");
}
fn Key(comptime T: type) type {
    return @FieldType(T.KV, "key");
}
fn Value(comptime T: type) type {
    return @FieldType(T.KV, "value");
}

fn decode(comptime T: type, w: *Words, a: std.mem.Allocator) T {
    if (comptime isAllocator(T)) return a;
    if (comptime isList(T)) {
        const items = decode(Items(T), w, a);
        return if (@hasField(T, "allocator")) T.fromOwnedSlice(a, items) else T.fromOwnedSlice(items);
    }
    if (comptime isMap(T)) {
        const managed = @hasField(T, "allocator");
        var out: T = if (managed) T.init(a) else T.empty;
        for (0..w.count()) |_| {
            const key = decode(Key(T), w, a);
            const value = decode(Value(T), w, a);
            (if (managed) out.put(key, value) else out.put(a, key, value)) catch die("out of memory");
        }
        return out;
    }
    switch (@typeInfo(T)) {
        .float => |f| return @bitCast(w.int(Bits(f.bits))),
        .void => return {},
        .int => return w.int(T),
        .bool => return w.int(u1) == 1,
        .@"enum" => {
            const raw = w.int(Tag(T));
            inline for (comptime std.enums.values(T)) |v| if (@intFromEnum(v) == raw) return v;
            die("no such enum value");
        },
        .optional => |o| return if (w.int(u1) == 1) decode(o.child, w, a) else null,
        .array => |x| {
            var out: T = undefined;
            if (x.child == u8) {
                const word = w.next();
                if (word.len != 2 * x.len and !(x.len == 0 and word.len == 1)) die("wrong byte count");
                _ = std.fmt.hexToBytes(&out, if (x.len == 0) "" else word) catch die("bad hex");
            } else for (&out) |*item| {
                item.* = decode(x.child, w, a);
            }
            return out;
        },
        .@"struct" => {
            var out: T = undefined;
            inline for (comptime std.meta.fieldNames(T)) |name| @field(out, name) = decode(@FieldType(T, name), w, a);
            return out;
        },
        .@"union" => {
            const index = w.int(u8);
            inline for (comptime std.meta.fieldNames(T), 0..) |name, i| if (i == index) return @unionInit(T, name, decode(@FieldType(T, name), w, a));
            die("no such union member");
        },
        .pointer => |p| switch (p.size) {
            .one => {
                const at = a.create(p.child) catch die("out of memory");
                at.* = decode(p.child, w, a);
                return at;
            },
            .slice => {
                if (p.child == u8) {
                    const word = w.next();
                    if (std.mem.eql(u8, word, "-")) return a.alloc(u8, 0) catch die("out of memory");
                    const bytes = a.alloc(u8, word.len / 2) catch die("out of memory");
                    _ = std.fmt.hexToBytes(bytes, word) catch die("bad hex");
                    return bytes;
                }
                const items = a.alloc(p.child, w.count()) catch die("out of memory");
                for (items) |*item| item.* = decode(p.child, w, a);
                return items;
            },
            else => @compileError("the unit oracle cannot build a " ++ @typeName(T)),
        },
        else => @compileError("the unit oracle cannot build a " ++ @typeName(T)),
    }
}

/// The entries of a map have no order of their own, so their texts are sorted. A function such as
/// `deinit` leaves its argument undefined; reading that is no answer, like a panic.
fn encodeMap(comptime T: type, map: T, out: *Out) void {
    const a = std.heap.c_allocator;
    out.count(map.count());
    const first = out.len;
    const texts = a.alloc([]const u8, map.count()) catch unit_raise();
    defer a.free(texts);
    var at: usize = 0;
    var entries = map.iterator();
    while (entries.next()) |e| : (at += 1) {
        const start = out.len;
        encode(Key(T), e.key_ptr.*, out);
        encode(Value(T), e.value_ptr.*, out);
        texts[at] = a.dupe(u8, out.buffer[start..out.len]) catch unit_raise();
    }
    std.mem.sort([]const u8, texts, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    out.len = first;
    for (texts) |text| {
        out.put(text);
        a.free(text);
    }
}

fn encode(comptime T: type, value: T, out: *Out) void {
    if (comptime isAllocator(T)) return;
    if (comptime isList(T)) return encode(Items(T), value.items, out);
    if (comptime isMap(T)) return encodeMap(T, value, out);
    switch (@typeInfo(T)) {
        // Which NaN an operation makes is up to the processor.
        .float => |f| out.int(Bits(f.bits), @bitCast(if (value != value) std.math.nan(T) else value)),
        .void => {},
        .int => out.int(T, value),
        .bool => out.put(if (value) " 1" else " 0"),
        .@"enum" => out.int(Tag(T), @intFromEnum(value)),
        .optional => |o| if (value) |v| {
            out.put(" 1");
            encode(o.child, v, out);
        } else out.put(" 0"),
        .array => |x| if (x.child == u8) {
            out.put(if (x.len == 0) " -" else " ");
            out.hex(&value);
        } else for (value) |item| encode(x.child, item, out),
        .@"struct" => {
            inline for (comptime std.meta.fieldNames(T)) |name| encode(@FieldType(T, name), @field(value, name), out);
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                inline for (comptime std.meta.fieldNames(T), 0..) |name, i| if (comptime std.mem.eql(u8, name, @tagName(tag))) out.count(i);
                encode(@TypeOf(payload), payload, out);
            },
        },
        .pointer => |p| switch (p.size) {
            .one => encode(p.child, value.*, out),
            .slice => if (p.child == u8) {
                out.put(if (value.len == 0) " -" else " ");
                out.hex(value);
            } else {
                out.count(value.len);
                for (value) |item| encode(p.child, item, out);
            },
            else => @compileError("the unit oracle cannot print a " ++ @typeName(T)),
        },
        else => @compileError("the unit oracle cannot print a " ++ @typeName(T)),
    }
}

/// ExceedsGasLimit becomes EXCEEDS_GAS_LIMIT, and P256Failed becomes P256_FAILED.
fn code(name: []const u8, out: *Out) void {
    for (name, 0..) |c, i| {
        const upper = std.ascii.isUpper(c);
        const after = i > 0 and !std.ascii.isUpper(name[i - 1]) and name[i - 1] != '_';
        const before = i > 0 and name[i - 1] != '_' and i + 1 < name.len and std.ascii.isLower(name[i + 1]);
        if (upper and (after or before)) out.put("_");
        out.put(&.{std.ascii.toUpper(c)});
    }
}

/// The type of every parameter as JSON, for the case generator.
fn describe(comptime T: type, out: *Out) void {
    if (comptime isAllocator(T)) return out.put("{\"k\":\"none\"}");
    if (comptime isList(T)) return describe(Items(T), out);
    if (comptime isMap(T)) {
        out.put("{\"k\":\"map\",\"key\":");
        describe(Key(T), out);
        out.put(",\"of\":");
        describe(Value(T), out);
        return out.put("}");
    }
    switch (@typeInfo(T)) {
        .float => |f| {
            out.put("{\"k\":\"float\",\"bits\":");
            out.number(f.bits, 10);
            out.put("}");
        },
        .void => out.put("{\"k\":\"none\"}"),
        .int => |i| {
            out.put(if (i.signedness == .signed) "{\"k\":\"int\",\"signed\":true,\"bits\":" else "{\"k\":\"int\",\"bits\":");
            out.number(i.bits, 10);
            out.put("}");
        },
        .bool => out.put("{\"k\":\"bool\"}"),
        .@"enum" => {
            // Only named values are generated, so an enum that allows others is never asked completely.
            const info = @typeInfo(T).@"enum";
            const open = if (@hasField(@TypeOf(info), "mode")) info.mode == .nonexhaustive else !info.is_exhaustive;
            out.put(if (open) "{\"k\":\"enum\",\"open\":true,\"values\":[" else "{\"k\":\"enum\",\"values\":[");
            inline for (comptime std.enums.values(T), 0..) |v, i| {
                out.put(if (i == 0) "\"" else ",\"");
                const from = out.len;
                out.int(Tag(T), @intFromEnum(v));
                // Without the space that separates words.
                out.len -= 1;
                std.mem.copyForwards(u8, out.buffer[from..out.len], out.buffer[from + 1 .. out.len + 1]);
                out.put("\"");
            }
            out.put("]}");
        },
        .optional => |o| {
            out.put("{\"k\":\"optional\",\"of\":");
            describe(o.child, out);
            out.put("}");
        },
        .array => |x| {
            out.put(if (x.child == u8) "{\"k\":\"bytes\",\"n\":" else "{\"k\":\"array\",\"n\":");
            out.number(x.len, 10);
            if (x.child != u8) {
                out.put(",\"of\":");
                describe(x.child, out);
            }
            out.put("}");
        },
        .@"struct" => {
            out.put("{\"k\":\"struct\",\"fields\":[");
            inline for (comptime std.meta.fieldNames(T), 0..) |name, i| {
                if (i > 0) out.put(",");
                describe(@FieldType(T, name), out);
            }
            out.put("]}");
        },
        .@"union" => {
            out.put("{\"k\":\"union\",\"of\":[");
            inline for (comptime std.meta.fieldNames(T), 0..) |name, i| {
                if (i > 0) out.put(",");
                describe(@FieldType(T, name), out);
            }
            out.put("]}");
        },
        .pointer => |p| if (p.size == .one) describe(p.child, out) else if (p.child == u8) out.put("{\"k\":\"blob\"}") else {
            out.put("{\"k\":\"list\",\"of\":");
            describe(p.child, out);
            out.put("}");
        },
        else => @compileError("the unit oracle cannot describe a " ++ @typeName(T)),
    }
}

/// Types nest this far at most; one that contains a pointer to itself never ends.
const max_depth = 20;

/// Why no value of T can be written in words, or null.
fn refusal(comptime T: type, comptime depth: u8) ?[]const u8 {
    if (isAllocator(T)) return null;
    if (depth == 0) return "nested too deeply";
    const name = @typeName(T);
    if (isList(T)) return refusal(Items(T), depth - 1);
    // A hash context with state would have to be given too.
    if (isMap(T)) return if (@hasField(T, "ctx") and @sizeOf(@FieldType(T, "ctx")) > 0) name else refusal(Key(T), depth - 1) orelse refusal(Value(T), depth - 1);
    for ([_][]const u8{ "array_list", "hash_map", "array_hash_map", "ArrayList", "HashMap", "mem.Allocator", "Io" }) |x| if (std.mem.startsWith(u8, name, x)) return name;
    switch (@typeInfo(T)) {
        .void, .int, .bool, .@"enum" => return null,
        .float => |f| return if (f.bits == 32 or f.bits == 64) null else name,
        .optional => |o| return refusal(o.child, depth - 1),
        .array => |x| return if (x.len > 4096) "large array" else refusal(x.child, depth - 1),
        .@"struct", .@"union" => {
            if (@typeInfo(T) == .@"union" and @typeInfo(T).@"union".tag_type == null) return name;
            for (std.meta.fieldNames(T)) |f| if (refusal(@FieldType(T, f), depth - 1)) |why| return why;
            return null;
        },
        .pointer => |p| return if (p.size == .slice or (p.size == .one and @typeInfo(p.child) != .@"fn" and @typeInfo(p.child) != .@"opaque")) (if (p.sentinel_ptr != null) name else refusal(p.child, depth - 1)) else name,
        else => return name,
    }
}
fn Typed(comptime T: type) type {
    return if (T == comptime_int) u256 else T;
}
fn refused(comptime F: type) ?[]const u8 {
    @setEvalBranchQuota(1_000_000);
    if (F == type) return "type";
    if (@typeInfo(F) != .@"fn") return refusal(Typed(F), max_depth);
    const f = @typeInfo(F).@"fn";
    // Also a function with a comptime parameter, although all its types are known.
    if (f.is_generic or f.return_type == null) return "generic";
    const result = if (@typeInfo(f.return_type.?) == .error_union) @typeInfo(f.return_type.?).error_union.payload else f.return_type.?;
    if (@typeInfo(result) == .noreturn or result == type) return @typeName(result);
    if (refusal(result, max_depth)) |why| return why;
    if (@hasField(@TypeOf(f), "params")) {
        for (f.params) |p| if (p.type) |T| (if (refusal(T, max_depth)) |why| return why) else return "generic";
    } else for (f.param_types) |p| if (p) |T| (if (refusal(T, max_depth)) |why| return why) else return "generic";
    return null;
}

fn mutable(comptime T: type) bool {
    if (@typeInfo(T) != .pointer) return false;
    const p = @typeInfo(T).pointer;
    return !(if (@hasField(@TypeOf(p), "is_const")) p.is_const else p.attrs.@"const");
}

var arena_state: std.heap.ArenaAllocator = undefined;

fn Runner(comptime entry: anytype) type {
    const f = entry[1];
    const F = @TypeOf(f);
    const constant = @typeInfo(F) != .@"fn";
    const Args = if (constant) struct {} else std.meta.ArgsTuple(F);
    return struct {
        const Self = @This();
        args: Args,
        out: *Out,

        fn run(context: *anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(context));
            unit_watching = 1;
            // Typed by the call, because an inline function has no error set of its own before that.
            const result = if (constant) @as(Typed(F), f) else @call(.auto, f, self.args);
            unit_watching = 0;
            const value = if (@typeInfo(@TypeOf(result)) == .error_union) result catch |e| {
                self.out.put(" err ");
                return code(@errorName(e), self.out);
            } else result;
            self.out.put(" ok");
            const start = self.out.len;
            encode(@TypeOf(value), value, self.out);
            if (self.out.len == start) self.out.put(" -");
            inline for (0..if (constant) 0 else self.args.len) |i| if (comptime mutable(@TypeOf(self.args[i]))) encode(@TypeOf(self.args[i]), self.args[i], self.out);
        }

        fn answer(w: *Words, out: *Out) void {
            const a = arena_state.allocator();
            var self: Self = .{ .args = undefined, .out = out };
            inline for (0..if (constant) 0 else self.args.len) |i| self.args[i] = decode(@TypeOf(self.args[i]), w, a);
            if (w.rest.len != 0) die("trailing words");
            const from = out.len;
            const why = unit_guard(run, &self);
            if (why != 0) {
                out.len = from;
                out.put(if (why == 2) " err HANG" else " err PANIC");
            }
            const seen = unit_edges();
            if (edges_only) {
                out.len = from;
                out.put(" ok ");
                out.number(seen, 16);
            }
        }

        fn types(out: *Out) void {
            out.put("[");
            const args: Args = undefined;
            inline for (0..if (constant) 0 else args.len) |i| {
                if (i > 0) out.put(",");
                describe(@TypeOf(args[i]), out);
            }
            out.put("]");
        }
    };
}

pub export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    const cap = 1 << 28;
    var out = Out{ .buffer = (malloc(cap) orelse die("out of memory"))[0..cap] };
    arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    if (unit_guard_init() == 0) die("signals");
    if (argc > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "edges")) edges_only = true else if (argc > 1) {
        // Any other argument asks for the parameter types instead, or why a function cannot be called.
        out.put("{");
        inline for (list, 0..) |entry, i| {
            out.put((if (i == 0) "\"" else ",\"") ++ entry[0] ++ "\":");
            if (comptime refused(@TypeOf(entry[1]))) |why| out.put("\"" ++ why ++ "\"") else Runner(entry).types(&out);
        }
        out.put("}\n");
        flush(&out);
        return 0;
    }
    if (types_only) die("built to report types only") else return serve(&out);
}

fn serve(out: *Out) c_int {
    const cap = out.buffer.len;
    const buffer = (malloc(cap) orelse die("out of memory"))[0..cap];
    var len: usize = 0;
    while (len < cap) {
        const n = read(0, buffer.ptr + len, cap - len);
        if (n < 0) die("read");
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len == cap) die("input too long");
    out.put("vibelang-parity 1 zig-units ");
    inline for (list, 0..) |entry, i| out.put((if (i == 0) "" else ",") ++ entry[0]);
    out.put("\n");
    var count: u64 = 0;
    var lines = std.mem.tokenizeScalar(u8, buffer[0..len], '\n');
    while (lines.next()) |line| : (count += 1) {
        var w = Words{ .rest = line };
        out.put(w.next());
        const name = w.next();
        inline for (list) |entry| {
            if (std.mem.eql(u8, name, entry[0])) {
                if (comptime refused(@TypeOf(entry[1])) == null) Runner(entry).answer(&w, out) else die("this function cannot be driven");
                break;
            }
        } else die("unknown operation");
        out.put("\n");
        _ = arena_state.reset(.retain_capacity);
    }
    out.put("end ");
    out.number(count, 10);
    out.put("\n");
    flush(out);
    return 0;
}

fn flush(out: *Out) void {
    var at: usize = 0;
    while (at < out.len) {
        const n = write(1, out.buffer.ptr + at, out.len - at);
        if (n <= 0) die("write");
        at += @intCast(n);
    }
}
