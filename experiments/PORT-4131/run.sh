#!/bin/sh
# usage: run.sh <zig> <voltaire checkout> <build dir> test|debug|build
# Builds against the owning package's own sources (evmts/voltaire packages/voltaire-zig).
# Its C libraries are not needed here, so their modules are empty stand-ins.
set -eu
zig=$1; v=$2/packages/voltaire-zig/src; out=$3; here=$(dirname "$0")
mkdir -p "$out"
for m in c_kzg build_options z_ens_normalize; do
  printf 'pub const unavailable = true;\n' > "$out/$m.zig"
done
case $4 in
  test) set -- test -O Debug ;;
  debug) set -- build-exe -O Debug -femit-bin="$out/logscope-debug" ;;
  build) set -- build-exe -O ReleaseFast -femit-bin="$out/logscope" ;;
  *) echo "test|debug|build" >&2; exit 2 ;;
esac
exec "$zig" "$@" -mcpu=x86_64_v3 --cache-dir "$out/cache" --global-cache-dir "$out/cache" \
  --dep primitives -Mroot="$here/main.zig" \
  --dep crypto --dep primitives --dep z_ens_normalize --dep build_options -Mprimitives="$v/primitives/root.zig" \
  --dep primitives --dep crypto --dep c_kzg --dep build_options -Mcrypto="$v/crypto/root.zig" \
  -Mc_kzg="$out/c_kzg.zig" -Mbuild_options="$out/build_options.zig" -Mz_ens_normalize="$out/z_ens_normalize.zig"
