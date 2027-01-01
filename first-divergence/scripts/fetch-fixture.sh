#!/usr/bin/env bash
# Fetch the official fixture this pilot is built on, from the pinned EEST release (257 MB download).
# usage: scripts/fetch-fixture.sh <empty-directory>
set -euo pipefail
dest=${1:?usage: fetch-fixture.sh <empty-directory>}
url=https://github.com/ethereum/execution-spec-tests/releases/download/v5.4.0/fixtures_stable.tar.gz
member=fixtures/state_tests/static/state_tests/stExtCodeHash/dynamicAccountOverwriteEmpty_Paris.json
mkdir -p "$dest"
curl -fLsS --retry 3 "$url" -o "$dest/fixtures_stable.tar.gz"
echo "92cf1b47ad12fb27163261fc3c1cea5df72439cab507983d06b56c94f8741909  $dest/fixtures_stable.tar.gz" | sha256sum -c -
tar -xzf "$dest/fixtures_stable.tar.gz" -C "$dest" "$member"
echo "92bcbda8fa21e6661a54f8a3fa7dfe8a1ebd1ed48758ef0de618529133474de9  $dest/$member" | sha256sum -c -
echo "$dest/$member"
