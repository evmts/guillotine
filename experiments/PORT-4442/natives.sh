#!/bin/sh
# Cross-compiles the unmodified JNI binding for hosts that the published jar has no library for.
# This is the route to native speed on those hosts. Only the x86_64 glibc library was loaded and
# tested here; the others are compiled, not run.
#
#   ZIG="python3 -m ziglang" JNI=<directory of jni.h> sh natives.sh <c-kzg-4844 directory> <output> [target...]
#
# <output> becomes a class path entry in the layout that the binding looks for: lib/<os.arch>/.
# musl and glibc share an os.arch, so they go to separate directories.
set -eu

[ $# -ge 2 ] || { echo "usage: sh natives.sh <c-kzg-4844 directory> <output> [target...]" >&2; exit 2; }
ckzg=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
shift 2
[ $# -gt 0 ] || set -- x86_64-linux-gnu.2.17 aarch64-linux-musl x86_64-linux-musl riscv64-linux-gnu \
  powerpc64le-linux-gnu s390x-linux-gnu

for target in "$@"; do
  case $target in
    x86_64-*) arch=amd64 ;;
    powerpc64le-*) arch=ppc64le ;;
    *) arch=${target%%-*} ;;
  esac
  case $target in
    x86_64-* | aarch64-*) blst="$ckzg/blst/src/server.c $ckzg/blst/build/assembly.S" ;;
    *) blst="-D__BLST_NO_ASM__ $ckzg/blst/src/server.c" ;; # blst has no assembly for these
  esac
  dir="$out/$target/ethereum/ckzg4844/lib/$arch"
  mkdir -p "$dir"
  # shellcheck disable=SC2086
  ${ZIG:-zig} cc -target "$target" -O2 -shared -fPIC -g0 -fno-sanitize=all -Wno-everything \
    -D__BLST_PORTABLE__ -I"$ckzg/src" -I"$ckzg/blst/bindings" -I"$JNI" -I"$JNI/linux" \
    -o "$dir/libckzg4844jni.so" "$ckzg/bindings/java/ckzg_jni.c" "$ckzg/src/ckzg.c" $blst
  echo "$target	$(wc -c < "$dir/libckzg4844jni.so") bytes"
done
