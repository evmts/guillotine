#!/usr/bin/env bash
set -euo pipefail
tarball=${1:?pass the packed npm tarball}
consumer=$(mktemp -d)
trap 'rm -rf "$consumer"' EXIT
printf '{"name":"guillotine-consumer","private":true,"type":"module"}\n' > "$consumer/package.json"
npm install --prefix "$consumer" --no-audit --no-fund "$tarball"
cp sdks/typescript/scripts/packed-smoke.mjs "$consumer/"
unset GUILLOTINE_LIB_PATH GUILLOTINE_NAPI_PATH
node "$consumer/packed-smoke.mjs"
bun "$consumer/packed-smoke.mjs"
prebuild="$consumer/node_modules/@tevm/guillotine/prebuilds/$(node -p 'process.platform + "-" + process.arch')"
shared=("$prebuild"/libguillotine_ffi.*)
GUILLOTINE_LIB_PATH="${shared[0]}" bun "$consumer/packed-smoke.mjs"
