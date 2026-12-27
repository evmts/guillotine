#!/usr/bin/env bash
set -euo pipefail
tarball=${1:?pass the packed npm tarball}
platform_tarball=${2:?pass the matching platform package tarball}
consumer=$(mktemp -d)
trap 'rm -rf "$consumer"' EXIT
printf '{"name":"guillotine-consumer","private":true,"type":"module"}\n' > "$consumer/package.json"
npm install --prefix "$consumer" --no-audit --no-fund "$tarball" "$platform_tarball"
cp sdks/typescript/scripts/packed-smoke.mjs "$consumer/"
unset GUILLOTINE_LIB_PATH GUILLOTINE_NAPI_PATH
node "$consumer/packed-smoke.mjs"
bun "$consumer/packed-smoke.mjs"
target=$(node -p 'process.platform + "-" + process.arch + (process.platform === "linux" ? "-gnu" : process.platform === "win32" ? "-msvc" : "")')
prebuild="$consumer/node_modules/@tevm/guillotine-$target"
test ! -d "$consumer/node_modules/@tevm/guillotine/prebuilds" 
case "$target" in
  darwin-*) shared=libguillotine_ffi.dylib ;;
  linux-*) shared=libguillotine_ffi.so ;;
  win32-*) shared=libguillotine_ffi.dll ;;
  *) echo "Unknown native target: $target" >&2; exit 1 ;;
esac
test -s "$prebuild/guillotine.node"
test -s "$prebuild/$shared"
GUILLOTINE_LIB_PATH="$prebuild/$shared" bun "$consumer/packed-smoke.mjs"
