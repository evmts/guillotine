import test from "node:test";
import assert from "node:assert/strict";
import { scan, tokenize } from "../lib/zigscan.mjs";
import { checkOffered, parseSteps } from "../lib/inventory.mjs";

test("comments, strings and multiline strings hide declarations", () => {
  const s = scan(`// test "no" {}\nconst a = "test \\"x\\" {";\nconst b =\n    \\\\test "no" {\n    \\\\}\n;\ntest "yes" { _ = a; }\n`);
  assert.deepEqual(s.tests, ["yes"]);
});
test("named, identifier, anonymous and nested tests", () => {
  const s = scan(`test {}\ntest foo {}\nconst S = struct { test "in" {} };\n`);
  assert.deepEqual(s.tests, ["<anonymous>", "foo", "S.in"]);
});
test("a field or call named test is not a test", () => {
  assert.deepEqual(scan(`fn f() void { testing.expect(true); x.test_it(); }\nconst c = .{ .@"test" = 1 };`).tests, []);
});
test("public API is qualified and private containers hide theirs", () => {
  const s = scan(`pub const A = struct { x: u8, pub fn get(self: A) u8 { const q = struct { pub fn hid() void {} }; _ = q; return self.x; } fn hidden() void {} pub const K = 1; };\nconst B = struct { pub fn no() void {} };\npub var v: u8 = 0;`);
  assert.deepEqual(s.api, ["const A", "fn A.get", "const A.K", "var v"]);
});
test("a type function exposes the container it returns", () => {
  assert.deepEqual(scan(`pub fn List(comptime T: type) type { return struct { items: []T, pub fn len(self: @This()) usize { return self.items.len; } }; }`).api, ["fn List", "fn List().len"]);
});
test("error sets and anonymous structs in a return type are not bodies", () => {
  assert.deepEqual(scan(`pub fn a() error{X, Y}!void { }\npub fn b() struct { x: u8 } { return .{ .x = 1 }; }\npub fn c() void {}`).api, ["fn a", "fn b", "fn c"]);
});
test("exports and imports", () => {
  const s = scan(`const x = @import("x.zig");\nexport fn go(a: @import("y.zig").T) callconv(.c) void {}\npub export fn stop() void {}\nextern "c" fn malloc(usize) ?*anyopaque;`);
  assert.deepEqual(s.exports, ["go", "stop"]);
  assert.deepEqual(s.imports, ["x.zig", "y.zig"]);
});
test("unreadable source fails instead of counting as empty", () => {
  assert.throws(() => tokenize(`const a = "open`), /unterminated/);
  assert.throws(() => scan(`fn f() void {`), /unbalanced/);
  assert.throws(() => scan(`}`), /unbalanced/);
});
test("build steps: literal, template, computed, and a refusal for the rest", () => {
  assert.deepEqual(parseSteps(`b.step("a", "x"); b.step(\n b.fmt("bench-{s}", .{n}), "y"); b.step(name, d);`, "f").map((s) => s.step), ["a", "bench-{s}", "<name>"]);
  assert.throws(() => parseSteps(`b.step(if (x) "a" else "b", "d");`, "f"), /cannot read the step name/);
});
test("the scanned steps are held against what zig build offers", () => {
  const steps = parseSteps(`b.step("a", "x");\n  // b.step("gone", "x");\nb.step(b.fmt("bench-{s}", .{n}), "y"); b.step(name, d);`, "build.zig").concat(parseSteps('b.step("other", "x")', "x/build.zig"));
  assert.deepEqual(steps.map((s) => s.step), ["a", "bench-{s}", "<name>", "other"]);
  const config = { suites: { a: "test", "bench-{s}": "bench", "<name>": "check", other: "test" }, stepNames: { "<name>": "^op-0x\\w+$" }, otherBuilds: ["x/build.zig"] };
  assert.deepEqual(checkOffered(steps, ["install", "a", "bench-chain-x", "op-0x1f"], config), { roles: { a: "test", "bench-chain-x": "bench", "op-0x1f": "check" }, problems: [] });
  assert.match(checkOffered(steps, ["a", "new"], config).problems.join(), /offers "new"/);
  assert.match(checkOffered(steps, ["bench-x"], config).problems.join(), /declares "a", which zig build does not offer/);
});
