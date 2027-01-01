#!/bin/sh
# Regression tests for the lib/ build helpers. A stub cargo writes its archive where
# real Cargo would, so each build succeeds only if Zig links from the same place.
set -eu
unset CARGO_TARGET_DIR RUSTFLAGS GUILLOTINE_PORTABLE_RUST

lib_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ZIG=$(command -v "${ZIG:-zig}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
CARGO_LOG=$tmp/cargo.log
export ZIG CARGO_LOG

pkg=$tmp/pkg
blst=$pkg/lib/c-kzg-4844/blst
mkdir -p "$tmp/bin" "$tmp/elsewhere" "$blst/src" "$blst/build" "$blst/bindings"
cp "$lib_dir/foundry.zig" "$lib_dir/bn254.zig" "$lib_dir/blst.zig" "$pkg/lib/"
echo 'int blst_stub(void) { return 0; }' >"$blst/src/server.c"
: >"$blst/build/assembly.S"
printf '#!/bin/sh\n: >built\n' >"$blst/build.sh"
chmod +x "$blst/build.sh"

cat >"$pkg/build.zig" <<'EOF'
const std = @import("std");
const blst = @import("lib/blst.zig");
const bn254 = @import("lib/bn254.zig");
const foundry = @import("lib/foundry.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const workspace = foundry.createRustBuildStep(b, null, .fast);
    const cross = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu });
    add(b, "workspace", bn254.createBn254Library(b, target, .fast, .{}, workspace, null).?);
    add(b, "cross", bn254.createBn254Library(b, cross, .fast, .{}, null, null).?);
    add(b, "blst", blst.createBlstLibrary(b, target, .fast));
}

fn add(b: *std.Build, name: []const u8, lib: *std.Build.Step.Compile) void {
    b.step(name, name).dependOn(&b.addInstallArtifact(lib, .{}).step);
}
EOF

cat >"$tmp/bin/cargo" <<'EOF'
#!/bin/sh
set -eu
echo "args=$* rustflags=${RUSTFLAGS:-}" >"$CARGO_LOG"
triple=
profile=debug
while [ $# -gt 0 ]; do
    case $1 in
        --target) triple=$2; shift ;;
        --profile) profile=$2; shift ;;
        --release) profile=release ;;
    esac
    shift
done
out=${CARGO_TARGET_DIR:-target}/${triple:+$triple/}$profile
mkdir -p "$out"
[ "$triple" != aarch64-unknown-linux-gnu ] || set -- -target aarch64-linux-gnu
echo 'int bn254_stub(void) { return 0; }' >"$out/stub.c"
"$ZIG" cc "$@" -c "$out/stub.c" -o "$out/stub.o"
"$ZIG" ar rcs "$out/libbn254_wrapper.a" "$out/stub.o"
EOF
chmod +x "$tmp/bin/cargo"

# Build from outside the package root, as a downstream project does.
run() {
    rm -rf "$pkg/target" "$pkg/build"
    (cd "$tmp/elsewhere" && PATH="$tmp/bin:$PATH" "$ZIG" build --build-file "$pkg/build.zig" "$@")
}
fail() {
    echo "FAIL: $1" >&2
    cat "$CARGO_LOG" >&2 || :
    exit 1
}

run workspace || fail "native build"
grep -q 'target-cpu=native' "$CARGO_LOG" || fail "native build should target the host CPU"

run workspace -Dcpu=baseline || fail "-Dcpu: archive path differs from Cargo's output"
! grep -q 'target-cpu=native' "$CARGO_LOG" || fail "-Dcpu must suppress target-cpu=native"

run cross || fail "explicit target: archive path differs from Cargo's output"
grep -q -- '--target aarch64-unknown-linux-gnu' "$CARGO_LOG" || fail "explicit target not passed to Cargo"

for dir in build/rust "$tmp/rust"; do
    (export CARGO_TARGET_DIR="$dir"; run workspace) || fail "CARGO_TARGET_DIR=$dir"
done

run blst || fail "blst build from outside the package root"
[ -f "$blst/built" ] || fail "blst build.sh did not run in the package"

echo "lib build helper tests passed"
