#!/bin/sh
# Measurements against the existing JNI binding. Run build.sh and test.sh (with BINDING) first.
#
#   BINDING=<class path> SETUP=<trusted_setup.txt> sh bench.sh <build output> <c-kzg-4844/tests> [part...]
#
# Parts: latency boundary chicory fairness cancel reload start. "boundary" needs Java 21 exactly
# (preview FFM) and NATIVE_LIB=<libckzg4844jni.so>; "chicory" needs CHICORY=<class path>.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$1" && pwd)
vectors=$(cd "$2" && pwd)
shift 2
[ $# -gt 0 ] || set -- latency fairness cancel reload start
java=${JAVA:-java}
path="$out/kzg-jvm.jar:$out/test:$BINDING"
load() { echo "# load average $(cut -d' ' -f1-3 /proc/loadavg)"; }

for part in "$@"; do
  echo "## $part"
  load
  case $part in
    latency)
      "$java" -cp "$path" kzg.jvm.Bench "$SETUP" 8 "${SAMPLES:-11}"
      ;;
    boundary)
      mkdir -p "$out/ffm"
      javac -nowarn --enable-preview --release 21 -cp "$path" -d "$out/ffm" \
        "$here/src/bench-ffm/java/kzg/jvm/FfmBench.java" 2> /dev/null
      "$java" --enable-preview -cp "$out/ffm:$path" kzg.jvm.FfmBench "$NATIVE_LIB" "$SETUP" 600
      ;;
    chicory)
      mkdir -p "$out/chicory"
      javac -cp "$path:$CHICORY" -d "$out/chicory" \
        "$here/src/bench-chicory/java/kzg/jvm/ChicoryBench.java"
      "$java" -cp "$out/chicory:$path:$CHICORY" kzg.jvm.ChicoryBench "$out/kzg.wasm" 11
      ;;
    fairness) # needs Java 21 or later
      for engine in native managed bytecode; do
        "$java" -cp "$path" kzg.jvm.Fairness "$engine" "$SETUP" 8 10
      done
      ;;
    cancel)
      for engine in native managed bytecode; do
        "$java" -cp "$path" kzg.jvm.Cancel "$engine" "$SETUP" 0 9
      done
      ;;
    reload) # the native engine is expected to crash
      for engine in native managed bytecode; do
        status=0
        "$java" -XX:-CreateCoredumpOnCrash -XX:ErrorFile=/dev/null -cp "$path" \
          kzg.jvm.Reload "$engine" "$SETUP" 3 > "$out/reload.log" 2>&1 || status=$?
        echo "$engine	exit $status	$(grep -m1 -E 'survived|SIG|Exception' "$out/reload.log" || echo 'no output')"
      done
      ;;
    start) # whole process, from launch to one verified blob
      for i in 1 2 3 4 5 6 7 8 9; do
        for engine in native bytecode; do
          t0=$(date +%s%N)
          "$java" -cp "$path" kzg.jvm.FirstCall "$engine" "$SETUP" "$vectors" > "$out/start.log"
          t1=$(date +%s%N)
          echo "$engine	process_ms=$(((t1 - t0) / 1000000))	$(cat "$out/start.log")"
        done
      done
      ;;
    *) echo "unknown part $part" >&2; exit 2 ;;
  esac
  load
done
