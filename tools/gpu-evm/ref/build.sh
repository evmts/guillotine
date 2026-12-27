#!/usr/bin/env bash
# Builds the CPU reference library of the GPU EVM: OUT/libguillotine_ref.{dylib,so}.
#
#   tools/gpu-evm/ref/build.sh [UNIT ...]
#
# Without arguments it builds everything. A unit is `revm`, `minimal` or KIND-FORK, KIND is serial, serial_jit,
# parallel (with shards) or parallel_jit (with shards_jit), FORK is cancun, prague or osaka. The library gets
# all units whose objects exist. Every unit is compiled in ReleaseFast with LLVM, because the interpreter needs
# guaranteed tail calls. A unit is compiled again when the content of one of its inputs changed.
#
#   GE_REF_OUT    output directory (default .scratch/ref)
#   GE_CACHE      Zig cache (default .scratch/cache-oracle)
#   GE_REF_JOBS   compilations at the same time (default 3)
#   GE_REF_CHECK  set: only analyze the units, emit nothing
#   GE_REF_ACCEPT set: take the existing objects as current, after a change that cannot matter to them
#   ZIG           Zig compiler (default zig)
set -euo pipefail
here=tools/gpu-evm
[ -f "$here/ref_lib.zig" ] || { echo "run build.sh from the repository root" >&2; exit 2; }
out=${GE_REF_OUT:-.scratch/ref}
zig=${ZIG:-zig}
pic=()
case $(uname -s) in
  Darwin) ext=dylib ;;
  Linux) ext=so; pic=(-fPIC) ;;
  *) echo "unsupported reference platform" >&2; exit 2 ;;
esac
export GE_CACHE=${GE_CACHE:-.scratch/cache-oracle}
export GE_REF_OUT=$out ZIG=$zig
mkdir -p "$out/obj" "$out/gen"

fingerprint() { # PATH ...: hash of names and contents of all files
  find "$@" \( -name target -o -name .zig-cache -o -name zig-out -o -name '*.md' \) -prune -o -type f -print0 |
    LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -d ' ' -f 1
}

same() { # FILE TEXT: whether the file holds the text
  [ -f "$1" ] && [ "$(cat "$1")" = "$2" ]
}

put() { # FILE: writes stdin to the file unless it already has this content
  local new="$1.$$"
  cat > "$new"
  if cmp -s "$new" "$1"; then rm "$new"; else mv "$new" "$1"; fi
}

specs() { # UNIT: the executors of a unit
  case $1 in
    minimal) echo "minimal-cancun minimal-prague minimal-osaka" ;;
    parallel-*) echo "$1 shards-${1#*-}" ;;
    parallel_jit-*) echo "$1 shards_jit-${1#*-}" ;;
    serial-* | serial_jit-*) echo "$1" ;;
    *) echo "unknown unit $1" >&2; exit 2 ;;
  esac
}

list() { # NAME SPEC ...: a Zig array
  printf 'pub const %s = [_][]const u8{' "$1"
  shift
  [ $# -eq 0 ] || printf '"%s", ' "$@"
  printf '};\n'
}

module_flags() { # UNIT: the modules of the evm package as lib/voltaire/build.zig and src/modules.build.zig wire them
  local kzg=lib/voltaire/lib/c-kzg-4844
  modules=(
    -O fast -fstrip --dep ref_options --dep evm --dep voltaire "-Mroot=$here/ref_lib.zig"
    "-Mref_options=$out/gen/options-$1.zig"
    -O fast -fomit-frame-pointer --dep voltaire --dep crypto --dep precompiles --dep build_options
    --dep nitro_brotli -I lib/ark -Mevm=src/root.zig
    -O fast --dep crypto -Mvoltaire=lib/voltaire/src/primitives/root.zig
    -O fast --dep c_kzg --dep bn254_wrapper_c --dep keccak_wrapper_c --dep voltaire -I lib/voltaire/lib
    -Mcrypto=lib/voltaire/src/crypto/root.zig
    -O fast --dep voltaire --dep crypto -Mprecompiles=lib/voltaire/src/precompiles/root.zig
    "-Mbuild_options=$out/gen/build_options.zig"
    -O fast -Mnitro_brotli=lib/nitro-brotli/encoder.zig
    -O fast --dep ckzg_c --dep blst_c -I "$kzg/src" -I "$kzg/blst/bindings" "-Mc_kzg=$kzg/bindings/zig/root.zig"
    "-Mckzg_c=$out/gen/ckzg_c.zig" "-Mblst_c=$out/gen/blst_c.zig"
    "-Mbn254_wrapper_c=$out/gen/bn254_wrapper_c.zig" "-Mkeccak_wrapper_c=$out/gen/keccak_wrapper_c.zig"
  )
}

sources() { # UNIT: the files of the unit in this directory
  local name
  for name in spec api config convert; do echo "$here/ref/$name.zig"; done
  case $1 in
    minimal) echo "$here/ref/minimal.zig" ;;
    serial*) echo "$here/ref/state.zig $here/ref/serial.zig" ;;
    parallel*) echo "$here/ref/state.zig $here/ref/parallel.zig $here/ref/envelope.zig $here/ref/plan.zig" ;;
  esac
}

unit() { # UNIT: compiles one object
  if [ "$1" = revm ]; then revm; return; fi
  local names inputs begin=$SECONDS emit="-femit-bin=$out/obj/$1.new"
  names=$(specs "$1")
  # shellcheck disable=SC2046
  inputs="$GE_REF_INPUTS $(fingerprint $(sources "$1") "$here/ref_lib.zig")"
  if [ -n "${GE_REF_CHECK:-}" ]; then
    emit=-fno-emit-bin
  elif [ -s "$out/obj/$1.o" ] && same "$out/obj/$1.stamp" "$inputs"; then
    return
  fi
  if [ -n "${GE_REF_ACCEPT:-}" ]; then
    [ ! -s "$out/obj/$1.o" ] || echo "$inputs" > "$out/obj/$1.stamp"
    return
  fi
  # shellcheck disable=SC2086
  list local $names | put "$out/gen/options-$1.zig"
  module_flags "$1"
  "$zig" build-obj ${pic[@]+"${pic[@]}"} -fllvm -lc --cache-dir "$GE_CACHE" "$emit" "${modules[@]}"
  [ -z "${GE_REF_CHECK:-}" ] || return 0
  if [ "$ext" = so ]; then
    # Each fork emits its own Voltaire helpers. Only the tables in ref_lib.zig
    # cross object boundaries. Keep the other ELF definitions local.
    objcopy --wildcard --keep-global-symbol='gref_engine_*' "$out/obj/$1.new"
  fi
  # The old object stays usable until the new one is complete.
  mv "$out/obj/$1.new" "$out/obj/$1.o"
  echo "$inputs" > "$out/obj/$1.stamp"
  echo "$1: $((SECONDS - begin)) s"
}

revm() { # builds the revm library and file runner from the local cargo registry
  local inputs begin=$SECONDS target
  inputs=$(fingerprint "$here/revm")
  if [ -f "$out/libgpu_evm_revm.$ext" ] && [ -x "$out/gpu-evm-revm" ] && same "$out/obj/revm.stamp" "$inputs"; then return; fi
  target=$(cd "$out" && pwd)
  (cd "$here/revm" && RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --offline \
    -j "${GE_REF_JOBS:-3}" --target-dir "$target/revm")
  cp "$target/revm/release/libgpu_evm_revm.$ext" "$out/libgpu_evm_revm.$ext.new"
  if [ "$ext" = dylib ]; then
    install_name_tool -id "$target/libgpu_evm_revm.$ext" "$out/libgpu_evm_revm.$ext.new"
    codesign --force --sign - "$out/libgpu_evm_revm.$ext.new"
  fi
  mv "$out/libgpu_evm_revm.$ext.new" "$out/libgpu_evm_revm.$ext"
  cp "$target/revm/release/gpu-evm-revm" "$out/gpu-evm-revm.new"
  mv "$out/gpu-evm-revm.new" "$out/gpu-evm-revm"
  echo "$inputs" > "$out/obj/revm.stamp"
  echo "revm: $((SECONDS - begin)) s"
}

library() { # links all objects that exist
  local linked=() objects=() extra=() object stamp name=libguillotine_ref.$ext with=false
  for object in "$out"/obj/*.o; do
    # shellcheck disable=SC2207
    linked+=($(specs "$(basename "$object" .o)"))
    objects+=("$object")
  done
  if [ -f "$out/libgpu_evm_revm.$ext" ]; then extra=("$out/libgpu_evm_revm.$ext"); with=true; fi
  stamp=$(fingerprint "${objects[@]}" "$out"/native/*.a ${extra[@]+"${extra[@]}"} "$here"/ref/{library,spec,api}.zig)
  if [ -f "$out/$name" ] && same "$out/obj/library.stamp" "$stamp"; then return; fi
  { list linked "${linked[@]}"; echo "pub const revm = $with;"; } |
    put "$out/gen/options-library.zig"
  local link
  if [ "$ext" = dylib ]; then
    link=(-install_name "$(cd "$out" && pwd)/$name")
  else
    link=(--name guillotine_ref)
  fi
  "$zig" build-lib -dynamic -fllvm -lc -O fast -fstrip --cache-dir "$GE_CACHE" "-femit-bin=$out/$name.new" \
    "${link[@]}" "${objects[@]}" "$out/native/libcrypto_wrappers.a" \
    "$out/native/libckzg.a" "$out/native/libblst.a" ${extra[@]+"${extra[@]}"} \
    --dep ref_options "-Mroot=$here/ref/library.zig" "-Mref_options=$out/gen/options-library.zig"
  mv "$out/$name.new" "$out/$name"
  echo "$stamp" > "$out/obj/library.stamp"
  echo "$out/$name has ${linked[*]}$([ $with = false ] || echo ' revm')"
}

if [ "${1:-}" = --unit ]; then
  unit "$2"
  exit
fi

# The defaults of the root build.zig.
put "$out/gen/build_options.zig" <<'OPTIONS'
pub const enable_tracing: bool = false;
pub const disable_tailcall_dispatch: bool = false;
pub const hardfork: []const u8 = "OSAKA";
pub const disable_gas_checks: bool = false;
pub const enable_fusion: bool = true;
pub const fusion_mask: []const u8 = "default";
pub const fusion_tier0_jumps: bool = true;
pub const fusion_prefer_add_dup1: bool = true;
pub const fusion_trace: bool = false;
pub const optimize_strategy: []const u8 = "safe";
pub const max_call_depth: u11 = 1024;
pub const stack_size: u12 = 1024;
pub const max_bytecode_size: u32 = 24576;
pub const max_initcode_size: u32 = 49152;
pub const block_gas_limit: u64 = 30000000;
pub const memory_initial_capacity: usize = 4096;
pub const memory_limit: u64 = 16777215;
pub const arena_capacity_limit: usize = 67108864;
pub const disable_balance_checks: bool = false;
pub const llvm_jit: bool = false;
OPTIONS

"$here/ref/native.sh" "$out"
GE_REF_INPUTS="$ext $("$zig" version) $(fingerprint src lib/ark lib/nitro-brotli lib/voltaire/src lib/voltaire/lib)"
export GE_REF_INPUTS
units=("$@")
if [ ${#units[@]} -eq 0 ]; then
  units=(revm minimal serial-osaka parallel-osaka serial_jit-osaka parallel_jit-osaka serial-prague serial-cancun
    parallel-prague parallel-cancun serial_jit-prague serial_jit-cancun parallel_jit-prague parallel_jit-cancun)
fi
printf '%s\n' "${units[@]}" | xargs -P "${GE_REF_JOBS:-3}" -I NAME "$here/ref/build.sh" --unit NAME
[ -n "${GE_REF_CHECK:-}" ] || library
