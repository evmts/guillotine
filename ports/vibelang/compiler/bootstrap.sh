#!/bin/sh
# Build VibeLang's legacy Go CLI and the native preview used by this port.
# Run from anywhere. The last line of stdout is the absolute binary path.
set -eu

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo 'usage: sh bootstrap.sh NEW_BUILD_DIRECTORY' >&2
  exit 2
fi

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
revision=1ac0a8445f6577b0d679a575c30fc0e1915e9347
sha256=9ecbe029b5d7627f97e69b286b2af12244f9a9cb6d059ebf5f606399b182bad6
# An existing destination could contain local modifications or old Go files.
mkdir -- "$1" || { echo 'Choose a new, empty build path.' >&2; exit 1; }
work=$(CDPATH= cd -- "$1" && pwd)
archive=${VIBELANG_ARCHIVE:-}
if [ -z "$archive" ]; then
  archive="$work/vibelang.tar.gz"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    "https://codeload.github.com/smithersai/vibelang/tar.gz/$revision" -o "$archive"
fi

if command -v sha256sum >/dev/null 2>&1; then
  digest=$(sha256sum < "$archive")
else
  digest=$(shasum -a 256 < "$archive")
fi
if [ "${digest%% *}" != "$sha256" ]; then
  echo "VibeLang archive hash mismatch for $revision" >&2
  exit 1
fi

mkdir "$work/src" "$work/bin"
tar -xzf "$archive" -C "$work/src" --strip-components=1 \
  "vibelang-$revision/typescript" "vibelang-$revision/experiments" "vibelang-$revision/LICENSE"
(
  cd "$work/src"
  patch -F 0 -p1 < "$here/native-preview.patch"
  cd typescript/tsc
  go build -trimpath -o "$work/bin/vibelang" ./cmd/tsc
  "$work/bin/vibelang" --version
) >&2
printf '%s\n' "$work/bin/vibelang"
