#!/bin/sh
# Correctness, controls and planted translator bugs. Run build.sh first.
#
#   sh test.sh <output directory of build.sh> <c-kzg-4844/tests> [part...]
#
# Parts: opcodes vectors controls fallback differential mutants. Default: all but mutants, which
# is slow.
#
# Give the vendored JNI binding as well, compiled and with its native library, to compare the two
# engines on random inputs:
#
#   BINDING=<class path> SETUP=<trusted_setup.txt> sh test.sh ...
set -eu

[ $# -ge 2 ] || { echo "usage: sh test.sh <build output> <c-kzg-4844/tests> [part...]" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$1" && pwd)
vectors=$(cd "$2" && pwd)
shift 2
[ $# -gt 0 ] || set -- opcodes vectors controls fallback differential
mkdir -p "$out/test"

if [ -n "${BINDING:-}" ]; then
  javac --release 11 -Xlint:all -Werror -cp "$out/kzg-jvm.jar:$out/tool:$BINDING" -d "$out/test" \
    "$here"/src/test/java/kzg/jvm/*.java "$here"/src/compat/java/kzg/compat/*.java \
    "$here"/src/bench/java/kzg/jvm/*.java
else
  javac --release 11 -Xlint:all -Werror -cp "$out/kzg-jvm.jar:$out/tool" -d "$out/test" \
    "$here/src/test/java/kzg/jvm/Fixture.java" "$here/src/test/java/kzg/jvm/Vectors.java" \
    "$here/src/test/java/kzg/jvm/Conformance.java" "$here/src/test/java/kzg/jvm/Samples.java" \
    "$here/src/test/java/kzg/jvm/Controls.java" "$here/src/test/java/kzg/jvm/Opcodes.java"
fi

for part in "$@"; do
  case $part in
    opcodes) # the translator, operator by operator, and eight planted bugs that must be noticed
      java -cp "$out/kzg-jvm.jar:$out/tool:$out/test" kzg.jvm.Opcodes "$out/opcodes.wasm"
      ;;
    vectors)
      java -cp "$out/kzg-jvm.jar:$out/test" kzg.jvm.Conformance "$vectors"
      ;;
    controls)
      java -cp "$out/kzg-jvm.jar:$out/test" kzg.jvm.Controls
      ;;
    differential)
      [ -n "${BINDING:-}" ] || { echo "differential: skipped, no BINDING"; continue; }
      java -cp "$out/kzg-jvm.jar:$out/test:$BINDING" kzg.jvm.Differential "$SETUP" 24 "$vectors"
      ;;
    fallback)
      [ -n "${BINDING:-}" ] || { echo "fallback: skipped, no BINDING"; continue; }
      java -cp "$out/kzg-jvm.jar:$out/test:$BINDING" kzg.jvm.Fallback "$SETUP" "$out/setups" 2> /dev/null
      ;;
    mutants) # informative: which of the planted bugs would the consensus vectors alone notice?
      for opcode in ${MUTANTS:-0x35 0x2d 0x49 0x54 0x76 0x88 0xad 0x77}; do
        mutant="$out/mutant-$opcode"
        mkdir -p "$mutant"
        java -cp "$out/tool" kzg.build.Translate "$out/kzg.wasm" "$mutant" "$out/obj/mutant.mem" \
          "$opcode" > /dev/null
        status=0
        for set in "$vectors/verify_blob_kzg_proof" "$vectors"; do
          [ "$status" -eq 0 ] || break
          timeout 200 java -cp "$mutant:$out/kzg-jvm.jar:$out/test" kzg.jvm.Conformance "$set" \
            > "$mutant/log" 2>&1 || status=$?
        done
        case $status in
          0) verdict="NOT noticed" ;;
          124) verdict="no answer within 200 s, inconclusive" ;;
          *) verdict="noticed, $(grep -m1 -oE 'passed.*failed [0-9]+|[A-Za-z.]*(Exception|Error)' "$mutant/log" || echo "exit $status")" ;;
        esac
        echo "vectors against planted bug $opcode: $verdict"
      done
      ;;
    *) echo "unknown part $part" >&2; exit 2 ;;
  esac
done
