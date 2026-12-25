#!/bin/sh
# Side-by-side build of the poster size oracle and Guillotine's vendored encoder.
# Usage: ZIG=/path/to/zig-0.17.1 sh run.sh <guillotine checkout> <output dir> [verify|controls|bench|demo|consumer|wasm|all]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
task=${3:-all}
: "${ZIG:=zig}"
export ZIG_GLOBAL_CACHE_DIR="$out/cache" ZIG_LOCAL_CACHE_DIR="$out/cache"
c=$root/lib/nitro-brotli/vendor/c

native() { # name: the vendored files, flags and optimization of lib/nitro-brotli/build.zig
    "$ZIG" build-exe -O fast -lc -femit-bin="$out/$1" \
        --dep vendored --dep poster -Mroot="$here/$1.zig" \
        -I "$c/include" -cflags -DBROTLI_ENCODER_CLEANUP_ON_OOM -DBROTLI_BUILD_PORTABLE -- \
        "$c"/common/*.c "$c"/enc/*.c \
        -Mvendored="$root/lib/nitro-brotli/encoder.zig" -Mposter="$here/poster.zig"
}

case $task in verify | all)
    native verify
    "$out/verify" "$root" "${CASES:-20000}" "${SEED:-4130}"
    ;;
esac
case $task in controls | all)
    # Each edit breaks one property on purpose; the differential check has to reject all of them.
    while IFS='|' read -r label edit; do
        mkdir -p "$out/control"
        cp "$here"/*.zig "$here/run.sh" "$out/control/"
        sed "$edit" "$here/poster.zig" >"$out/control/poster.zig"
        if cmp -s "$here/poster.zig" "$out/control/poster.zig"; then echo "control did not apply: $label" && exit 1; fi
        if CASES=6000 sh "$out/control/run.sh" "$root" "$out/control/out" verify >"$out/control/log" 2>&1; then
            echo "control was not caught: $label" && exit 1
        fi
        grep -q 'error: SizesDiffer' "$out/control/log" || { cat "$out/control/log" && exit 1; }
        echo "caught: $label"
    done <<'EDITS'
literal ties ordered by symbol|s/depths(.gapped, 256/depths(.descending, 256/
encoder quirk after a first copy dropped|s/if (first) ip - 3 else ip - 1/if (first) ip - 1 else ip - 1/
prefix frozen one byte too late|s/if (seen <= probe.split)/if (seen <= probe.split + 1)/
undo log restores wrong slots|s/= undo.old;/= undo.old | 1;/
raw-storage bound overstated by 150 bits|s/> most;/+ 150 > most;/
EDITS
    ;;
esac
case $task in bench | all)
    native bench
    "$out/bench" "$root"
    ;;
esac
case $task in demo | all)
    native demo
    "$out/demo" "$root"
    ;;
esac
case $task in consumer | all)
    # Guillotine's own fee tests, unmodified, first on its encoder and then on the oracle.
    for encoder in vendored nitro; do
        test $encoder = vendored && src=$root/lib/nitro-brotli/encoder.zig || src=$here/nitro.zig
        "$ZIG" test -O safe -lc --dep nitro_brotli -Mroot="$root/src/chains/robinhood/fees.zig" \
            --dep vendored --dep poster -Mnitro_brotli="$src" \
            -I "$c/include" -cflags -DBROTLI_ENCODER_CLEANUP_ON_OOM -DBROTLI_BUILD_PORTABLE -- \
            "$c"/common/*.c "$c"/enc/*.c \
            -Mvendored="$root/lib/nitro-brotli/encoder.zig" -Mposter="$here/poster.zig"
        echo "fees.zig tests pass on: $encoder"
    done
    ;;
esac
case $task in wasm | all)
    "$ZIG" build-exe -O small -target wasm32-freestanding -fno-entry -rdynamic -femit-bin="$out/poster.wasm" \
        --dep poster -Mroot="$here/wasm.zig" -Mposter="$here/poster.zig"
    node "$here/browser.mjs" "$out/poster.wasm" "$root"
    ;;
esac
