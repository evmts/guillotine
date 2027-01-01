#!/bin/sh
# Negative control: break the engine in one place at a time and require that the tests notice.
# Needs the same environment as `mix test`. Works in a copy; the sources are not touched.
#   sh test/mutants.sh <empty work directory>
# Optional: MUTANT_BUILD, a finished _build to start from; BUILD_WITH, a command prefix for the compile step.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
work=$1
survived=0

mutate() { # name, sed expression
    dir=$work/$1
    mkdir -p "$dir"
    cp -R "$here/lib" "$here/native" "$here/test" "$here/mix.exs" "$here/Makefile" "$dir/"
    sed "$2" "$here/native/kzg_engine.c" > "$dir/native/kzg_engine.c"
    if cmp -s "$here/native/kzg_engine.c" "$dir/native/kzg_engine.c"; then
        echo "$1: the edit did not apply"
        exit 1
    fi
    # Reuse the objects of the unmodified libraries.
    mkdir -p "$dir/_build"
    if [ -n "${MUTANT_BUILD:-}" ]; then cp -R -p "$MUTANT_BUILD/." "$dir/_build/"; touch "$dir/native/kzg_engine.c"; fi
    (cd "$dir" && MIX_ENV=test MIX_BUILD_PATH="$dir/_build" ${BUILD_WITH:-} mix compile) > "$dir/build.log" 2>&1
    if (cd "$dir" && MIX_BUILD_PATH="$dir/_build" timeout 250 mix test test/engine_test.exs) > "$dir/log" 2>&1; then
        echo "$1: SURVIVED"
        survived=1
    elif grep -q "test/engine_test.exs:" "$dir/log"; then
        echo "$1: caught ($(grep -E '^ +[0-9]+\) test' "$dir/log" | head -1 | sed 's/^ *//'))"
    else
        echo "$1: failed for another reason, see $dir/log"
        exit 1
    fi
}

# A failing batch is reported as valid to everybody in it.
mutate trust_batch 's/if (merge_verify(m, 0, n, \&valid) == C_KZG_OK \&\& valid) {/if (merge_verify(m, 0, n, \&valid) != C_KZG_ERROR) {/'
# After a failing batch, the answers go to the wrong callers.
mutate wrong_owner 's/merge_verify(m, i, i + 1, \&valid);/merge_verify(m, n - 1 - i, n - i, \&valid);/'
# A cancelled job still sends its answer.
mutate late_answer 's/if (atomic_compare_exchange_strong(&job->state, &expected, JOB_DONE)) {/if (true) {/'
# Urgent requests wait in line.
mutate no_urgent 's/lane_push(&core->lanes\[lane\], job);/lane_push(\&core->lanes[lane == LANE_URGENT ? LANE_NORMAL : lane], job);/'
exit $survived
