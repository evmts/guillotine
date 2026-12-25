#!/bin/sh
# Where does each distribution start? Opens the library and verifies one consensus vector on
# different hosts. "any" is the native library with the bytecode engine as its fallback. The script
# never fails itself; read the table.
#
#   JAVA11=... JAVA17=... JAVA21=... JAVA25=... sh hosts.sh <jar> <tests classes> <trusted_setup.txt> \
#       <c-kzg-4844/tests> <vendored binding classes> [published jc-kzg-4844 jar]
set -u
jar=$1 tests=$2 setup=$3 vectors=$4 vendored=$5 published=${6:-}

attempt() { # label, engine, binding class path, java, options...
  label=$1 engine=$2 binding=$3 java=$4
  shift 4
  [ -n "$java" ] || { printf '%-52s %-9s %s\n' "$label" "$engine" "skipped, no such JVM given"; return; }
  output=$("$java" "$@" -cp "$jar:$tests:$binding" kzg.jvm.FirstCall "$engine" "$setup" "$vectors" 2>&1)
  if [ $? -eq 0 ]; then
    line=$(printf '%s\n' "$output" | grep verified=true)
  else
    line=$(printf '%s\n' "$output" | grep -E 'Exception|Error' | head -1 | cut -c1-170)
  fi
  printf '%-52s %-9s %s\n' "$label" "$engine" "$line"
}

all() { # label, java, options...
  host=$1 jvm=$2
  shift 2
  attempt "$host" native "$vendored" "$jvm" "$@"
  [ -z "$published" ] || attempt "$host, published jar" native "$published" "$jvm" "$@"
  attempt "$host" bytecode "$vendored" "$jvm" "$@"
  attempt "$host" any "$vendored" "$jvm" "$@"
}

all "Java 11" "${JAVA11:-}"
all "Java 17" "${JAVA17:-}"
all "Java 21" "${JAVA21:-}"
all "Java 25" "${JAVA25:-}"
all "Java 25, native access denied" "${JAVA25:-}" --illegal-native-access=deny
all "read-only temporary directory" "${JAVA21:-}" -Djava.io.tmpdir=/proc
all "os.arch without a binary (simulated)" "${JAVA21:-}" -Dos.arch=riscv64
