#!/usr/bin/env bash
# Host admission and offload guard for heavy factory work (Zig/Rust builds, test suites, benchmarks).
#
# Why: 15+ parallel agents compiled on the MacBook (load 79.7, 6 GiB free disk) while nyc-01 and
# nyc-02 sat mostly idle. Every heavy command goes through this guard first. It answers one
# question: run here, run on which remote host, or wait.
#
# Usage:
#   scripts/factory-host-guard.sh [admit] [--kind build|bench|light] [--json]
#   scripts/factory-host-guard.sh run [--kind K] [--wait SECONDS] -- <cmd> [args...]
#   scripts/factory-host-guard.sh offload [--kind K] [--host H] -- <cmd> [args...]
#   scripts/factory-host-guard.sh status
#   scripts/factory-host-guard.sh --self-test
#
# Exit codes of `admit`:  0 = run locally   10 = offload (stdout names the host)   20 = deny, wait
# `run` executes <cmd> in a local slot when admitted and otherwise exits 10 or 20 without running.
# `offload` rsyncs the workspace to the chosen host and runs <cmd> there under scripts/agent-env.sh.
#
# Admission rules (all thresholds are environment overrides, shown with defaults):
#   local  disk free      >= FACTORY_DISK_FLOOR_GB=30        (every kind, including light)
#   local  load1 / ncpu   <= FACTORY_LOAD_MAX=1.0            (build)  FACTORY_BENCH_LOAD_MAX=0.25 (bench)
#   local  free RAM       >= FACTORY_MEM_FLOOR_GB=8
#   local  heavy procs    <  FACTORY_HEAVY_CAP=6             (zig, rustc, cargo, clang, lld, lean)
#   local  guard slots    <  FACTORY_SLOT_CAP=3              (commands started through `run`)
#   remote idle threads   >= FACTORY_REMOTE_IDLE_MIN=4       (inside the cpuset a build really gets)
#   remote free RAM       >= FACTORY_REMOTE_MEM_FLOOR_GB=16
#   remote disk free      >= FACTORY_REMOTE_DISK_FLOOR_GB=50
#
# Remote ranking: most idle threads in the host's build cpuset, then lower load, then more free RAM.
# The cpuset matters more than the load average: a cron job on each host (`~/lanes/bin/cpu-slices.sh`)
# re-pins every process by its working directory. On nyc-01 lane work gets 8-23,32-47 (32 threads);
# on nyc-02 anything outside a migration drive gets 43-47 (5 threads). Override per host with
# FACTORY_CPUSET_<host with - as _>, for example FACTORY_CPUSET_nyc_02=0-47.

set -uo pipefail

HOSTS="${FACTORY_HOSTS:-nyc-01,nyc-02}"
DISK_FLOOR_GB="${FACTORY_DISK_FLOOR_GB:-30}"
LOAD_MAX="${FACTORY_LOAD_MAX:-1.0}"
BENCH_LOAD_MAX="${FACTORY_BENCH_LOAD_MAX:-0.25}"
MEM_FLOOR_GB="${FACTORY_MEM_FLOOR_GB:-8}"
HEAVY_CAP="${FACTORY_HEAVY_CAP:-6}"
SLOT_CAP="${FACTORY_SLOT_CAP:-3}"
REMOTE_IDLE_MIN="${FACTORY_REMOTE_IDLE_MIN:-4}"
REMOTE_MEM_FLOOR_GB="${FACTORY_REMOTE_MEM_FLOOR_GB:-16}"
REMOTE_DISK_FLOOR_GB="${FACTORY_REMOTE_DISK_FLOOR_GB:-50}"
GUARD_DIR="${FACTORY_GUARD_DIR:-$HOME/.cache/factory-host-guard}"
REMOTE_ROOT="${FACTORY_REMOTE_ROOT:-/tmp/factory-offload}"
HEAVY_PATTERN='^(zig|rustc|cargo|clang|clang\+\+|cc1|cc1plus|ld\.lld|lld|lean|lake)$'
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

FACTORY_CPUSET_nyc_01="${FACTORY_CPUSET_nyc_01:-8-23,32-47}"
FACTORY_CPUSET_nyc_02="${FACTORY_CPUSET_nyc_02:-43-47}"

le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 <= b + 0) }'; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }
hostvar() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }

# ---- local probe: prints "disk_gb load1 ncpu mem_gb heavy slots" ---------------------------------

# A slot is a symlink whose target is "<pid>:<kind>". `ln -s` creates it atomically with its owner,
# so a reaper never sees a slot without a pid. live_slots prints "<all> <bench>".
live_slots() {
  local n=0 b=0 d owner pid
  [ -d "$GUARD_DIR/slots" ] || { echo "0 0"; return; }
  for d in "$GUARD_DIR"/slots/*; do
    [ -L "$d" ] || continue
    owner="$(readlink "$d" 2>/dev/null || true)"
    pid="${owner%%:*}"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      n=$((n + 1))
      [ "${owner#*:}" = "bench" ] && b=$((b + 1))
    else
      rm -f "$d"
    fi
  done
  echo "$n $b"
}

probe_local() {
  if [ -n "${FACTORY_GUARD_FAKE_LOCAL:-}" ]; then
    echo "$FACTORY_GUARD_FAKE_LOCAL"
    return
  fi
  local disk load ncpu mem heavy
  disk="$(df -Pk "$ROOT" | awk 'NR == 2 { printf "%d", $4 / 1048576 }')"
  if [ "$(uname -s)" = "Darwin" ]; then
    load="$(sysctl -n vm.loadavg | awk '{ print $2 }')"
    ncpu="$(sysctl -n hw.ncpu)"
    mem="$(vm_stat | awk -v ps="$(sysctl -n hw.pagesize)" '
      /Pages free|Pages inactive|Pages speculative|Pages purgeable/ { gsub("\\.", "", $NF); p += $NF }
      END { printf "%d", p * ps / 1073741824 }')"
  else
    load="$(cut -d' ' -f1 /proc/loadavg)"
    ncpu="$(nproc)"
    mem="$(awk '/MemAvailable/ { printf "%d", $2 / 1048576 }' /proc/meminfo)"
  fi
  heavy="$(ps -axo comm= | awk -F/ -v re="$HEAVY_PATTERN" '$NF ~ re { n++ } END { print n + 0 }')"
  echo "$disk $load $ncpu $mem $heavy $(live_slots)"
}

# ---- remote probe: prints "ok idle_threads set_threads load1 mem_gb disk_gb" or "down" -----------

REMOTE_PROBE='
set=$1
python3 - "$set" <<PY
import sys, time
def cpus(spec):
    out = set()
    for part in spec.split(","):
        a, _, b = part.partition("-")
        out.update(range(int(a), int(b or a) + 1))
    return out
def snap():
    d = {}
    for line in open("/proc/stat"):
        f = line.split()
        if f[0].startswith("cpu") and f[0] != "cpu":
            v = list(map(int, f[1:9]))
            d[int(f[0][3:])] = (sum(v), v[3] + v[4])
    return d
a = snap(); time.sleep(1.0); b = snap()
want = cpus(sys.argv[1]) & set(a) if sys.argv[1] != "all" else set(a)
idle = sum(1 for c in want if (b[c][1] - a[c][1]) >= 0.7 * max(1, b[c][0] - a[c][0]))
load = open("/proc/loadavg").read().split()[0]
mem = next(int(l.split()[1]) for l in open("/proc/meminfo") if l.startswith("MemAvailable")) // 1048576
import os
st = os.statvfs("/tmp")
print("ok", idle, len(want), load, mem, st.f_bavail * st.f_frsize // 2**30)
PY
'

probe_remote() {
  local host="$1" var fake set
  var="FACTORY_GUARD_FAKE_REMOTE_$(hostvar "$host")"
  fake="${!var:-}"
  if [ -n "$fake" ]; then
    echo "$fake"
    return
  fi
  if [ -n "${FACTORY_GUARD_FAKE_LOCAL:-}" ]; then
    echo "down"
    return
  fi
  var="FACTORY_CPUSET_$(hostvar "$host")"
  set="${!var:-all}"
  ssh -o BatchMode=yes -o ConnectTimeout=6 "$host" "bash -s -- $set" <<< "$REMOTE_PROBE" 2>/dev/null || echo "down"
}

# ---- decision ------------------------------------------------------------------------------------

VERDICT=""; TARGET=""; REASONS=""; LOCAL_JSON=""; REMOTE_JSON=""

note() { REASONS="${REASONS:+$REASONS; }$1"; }

decide() {
  local kind="$1" disk load ncpu mem heavy slots bench_slots local_ok=1 per
  VERDICT=""; TARGET=""; REASONS=""; REMOTE_JSON=""
  read -r disk load ncpu mem heavy slots bench_slots <<< "$(probe_local)"
  bench_slots="${bench_slots:-0}"
  per="$(awk -v l="$load" -v n="$ncpu" 'BEGIN { printf "%.2f", l / (n > 0 ? n : 1) }')"
  LOCAL_JSON="{\"disk_free_gb\":$disk,\"load1\":$load,\"ncpu\":$ncpu,\"load_per_cpu\":$per,\"mem_free_gb\":$mem,\"heavy_procs\":$heavy,\"slots\":$slots,\"bench_slots\":$bench_slots}"

  if lt "$disk" "$DISK_FLOOR_GB"; then
    local_ok=0
    note "local disk ${disk} GiB is under the ${DISK_FLOOR_GB} GiB floor"
  fi
  if [ "$kind" != "light" ]; then
    local cap="$LOAD_MAX"
    [ "$kind" = "bench" ] && cap="$BENCH_LOAD_MAX"
    if ! le "$per" "$cap"; then local_ok=0; note "local load ${load} on ${ncpu} cpus (${per}/cpu) is over ${cap}/cpu"; fi
    if lt "$mem" "$MEM_FLOOR_GB"; then local_ok=0; note "local free RAM ${mem} GiB is under ${MEM_FLOOR_GB} GiB"; fi
    if ! lt "$heavy" "$HEAVY_CAP"; then local_ok=0; note "${heavy} compiler processes already run locally (cap ${HEAVY_CAP})"; fi
    if ! lt "$slots" "$SLOT_CAP"; then local_ok=0; note "${slots} guard slots are held (cap ${SLOT_CAP})"; fi
    if [ "$kind" = "bench" ] && [ "$slots" != "0" ]; then local_ok=0; note "a guarded command is running; build first, then measure"; fi
    if [ "$kind" = "build" ] && [ "$bench_slots" != "0" ]; then local_ok=0; note "a guarded benchmark is running; do not build beside it"; fi
  fi
  if [ "$local_ok" = 1 ]; then
    VERDICT="local"; TARGET="local"
    return 0
  fi

  local best="" best_idle=-1 best_load=0 best_mem=0 host state idle total rload rmem rdisk ok
  for host in $(printf '%s' "$HOSTS" | tr ',' ' '); do
    read -r state idle total rload rmem rdisk <<< "$(probe_remote "$host")"
    if [ "$state" != "ok" ]; then
      REMOTE_JSON="${REMOTE_JSON:+$REMOTE_JSON,}\"$host\":{\"reachable\":false}"
      note "$host is unreachable"
      continue
    fi
    ok=1
    if lt "$idle" "$REMOTE_IDLE_MIN"; then ok=0; note "$host has ${idle}/${total} idle build threads (min ${REMOTE_IDLE_MIN})"; fi
    if lt "$rmem" "$REMOTE_MEM_FLOOR_GB"; then ok=0; note "$host free RAM ${rmem} GiB is under ${REMOTE_MEM_FLOOR_GB} GiB"; fi
    if lt "$rdisk" "$REMOTE_DISK_FLOOR_GB"; then ok=0; note "$host disk ${rdisk} GiB is under ${REMOTE_DISK_FLOOR_GB} GiB"; fi
    REMOTE_JSON="${REMOTE_JSON:+$REMOTE_JSON,}\"$host\":{\"reachable\":true,\"eligible\":$([ $ok = 1 ] && echo true || echo false),\"idle_build_threads\":$idle,\"build_threads\":$total,\"load1\":$rload,\"mem_free_gb\":$rmem,\"disk_free_gb\":$rdisk}"
    [ "$ok" = 1 ] || continue
    if [ "$idle" -gt "$best_idle" ] \
      || { [ "$idle" -eq "$best_idle" ] && lt "$rload" "$best_load"; } \
      || { [ "$idle" -eq "$best_idle" ] && le "$rload" "$best_load" && le "$best_load" "$rload" && [ "$rmem" -gt "$best_mem" ]; }; then
      best="$host"; best_idle="$idle"; best_load="$rload"; best_mem="$rmem"
    fi
  done
  if [ -n "$best" ]; then
    VERDICT="offload"; TARGET="$best"
    return 10
  fi
  VERDICT="deny"; TARGET=""
  return 20
}

emit() {
  local kind="$1" json="$2"
  if [ "$json" = 1 ]; then
    local reasons
    reasons="$(printf '%s' "$REASONS" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    printf '{"verdict":"%s","target":"%s","kind":"%s","reasons":"%s","local":%s,"remote":{%s}}\n' \
      "$VERDICT" "$TARGET" "$kind" "$reasons" "$LOCAL_JSON" "$REMOTE_JSON"
    return
  fi
  case "$VERDICT" in
    local) echo "local" ;;
    offload) echo "$TARGET"; echo "factory-host-guard: offload to $TARGET ($REASONS)" >&2 ;;
    deny) echo "deny"; echo "factory-host-guard: DENY, wait and retry ($REASONS)" >&2 ;;
  esac
}

# ---- slots ---------------------------------------------------------------------------------------

SLOT_PATH=""
acquire_slot() {
  local kind="${1:-build}" i=0 all bench
  mkdir -p "$GUARD_DIR/slots"
  live_slots >/dev/null
  while [ "$i" -lt "$SLOT_CAP" ]; do
    if ln -s "$$:$kind" "$GUARD_DIR/slots/$i" 2>/dev/null; then
      SLOT_PATH="$GUARD_DIR/slots/$i"
      # Two callers can pass admission at once. Recheck exclusivity now that the slot is visible.
      read -r all bench <<< "$(live_slots)"
      if { [ "$kind" = "bench" ] && [ "$all" != "1" ]; } || { [ "$kind" != "bench" ] && [ "$bench" != "0" ]; }; then
        release_slot
        return 1
      fi
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}
release_slot() { [ -n "$SLOT_PATH" ] && rm -f "$SLOT_PATH"; SLOT_PATH=""; }

# ---- self-test -----------------------------------------------------------------------------------

self_test() {
  local fails=0 tmp
  tmp="$(mktemp -d)"
  expect() { # name want_rc want_target kind
    local name="$1" want_rc="$2" want_target="$3" kind="$4" rc
    decide "$kind"; rc=$?
    if [ "$rc" = "$want_rc" ] && [ "$TARGET" = "$want_target" ]; then
      echo "  ok    $name -> $VERDICT ${TARGET}"
    else
      echo "  FAIL  $name: want rc=$want_rc target='$want_target', got rc=$rc target='$TARGET' ($REASONS)"
      fails=$((fails + 1))
    fi
  }
  GUARD_DIR="$tmp"
  HOSTS="nyc-01,nyc-02"
  # Fake fields. Local: disk load ncpu mem heavy slots [bench_slots]. Remote: ok idle set load mem disk.
  FACTORY_GUARD_FAKE_LOCAL="400 4.0 16 40 1 0" \
    expect "healthy Mac builds locally" 0 local build
  FACTORY_GUARD_FAKE_LOCAL="6 79.7 16 12 15 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 20 32 13.2 153 750" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="ok 3 5 74.3 77 579" \
    expect "campaign state (load 79.7, 6 GiB) offloads to nyc-01" 10 nyc-01 build
  FACTORY_GUARD_FAKE_LOCAL="29 1.0 16 40 0 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="down" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="ok 5 5 2.0 100 500" \
    expect "disk under floor blocks even light work" 10 nyc-02 light
  FACTORY_GUARD_FAKE_LOCAL="400 20.0 16 40 0 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 12 32 30.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="ok 12 32 10.0 80 700" \
    expect "equal idle threads: lower load wins" 10 nyc-02 build
  FACTORY_GUARD_FAKE_LOCAL="400 20.0 16 40 0 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 12 32 10.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="ok 12 32 10.0 150 700" \
    expect "equal idle threads and load: more RAM wins" 10 nyc-02 build
  FACTORY_GUARD_FAKE_LOCAL="400 20.0 16 40 0 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 1 32 85.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="ok 30 32 4.0 8 700" \
    expect "every host saturated or short on RAM denies" 20 "" build
  FACTORY_GUARD_FAKE_LOCAL="400 2.0 16 40 6 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 20 32 5.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="down" \
    expect "compiler-process cap reached offloads" 10 nyc-01 build
  FACTORY_GUARD_FAKE_LOCAL="400 6.0 16 40 0 0" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 20 32 5.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="down" \
    expect "benchmark needs a quiet host (load 0.38/cpu)" 10 nyc-01 bench
  FACTORY_GUARD_FAKE_LOCAL="400 79.0 16 40 0 0" \
    expect "light work ignores load" 0 local light

  # Slot accounting: cap, stale reaping, release.
  SLOT_CAP=2
  if acquire_slot build && first="$SLOT_PATH" && acquire_slot build && ! acquire_slot build; then
    echo "  ok    slot cap of 2 refuses a third holder"
  else
    echo "  FAIL  slot cap"; fails=$((fails + 1))
  fi
  rm -f "$first"; ln -s "999999999:build" "$first"
  if [ "$(live_slots)" = "1 0" ] && acquire_slot build; then
    echo "  ok    a slot whose owner died is reclaimed"
  else
    echo "  FAIL  stale slot reaping"; fails=$((fails + 1))
  fi
  if ! acquire_slot bench; then
    echo "  ok    a benchmark slot is refused while builds hold slots"
  else
    echo "  FAIL  bench exclusivity"; fails=$((fails + 1))
  fi
  rm -f "$GUARD_DIR"/slots/*
  if acquire_slot bench && ! acquire_slot build; then
    echo "  ok    a build slot is refused while a benchmark holds one"
  else
    echo "  FAIL  build beside bench"; fails=$((fails + 1))
  fi
  FACTORY_GUARD_FAKE_LOCAL="400 2.0 16 40 0 1 1" FACTORY_GUARD_FAKE_REMOTE_nyc_01="ok 20 32 5.0 90 700" \
    FACTORY_GUARD_FAKE_REMOTE_nyc_02="down" \
    expect "a running guarded benchmark sends builds elsewhere" 10 nyc-01 build
  rm -rf "$tmp"
  if [ "$fails" -gt 0 ]; then
    echo "factory-host-guard: SELF-TEST FAILED ($fails)"
    return 1
  fi
  echo "factory-host-guard: self-test passed (14 cases)"
}

# ---- main ----------------------------------------------------------------------------------------

cmd="admit"
case "${1:-}" in
  admit|run|offload|status) cmd="$1"; shift ;;
  --self-test) self_test; exit $? ;;
  -h|--help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

kind="build"; json=0; wait_s=0; force_host=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kind) kind="$2"; shift 2 ;;
    --json) json=1; shift ;;
    --wait) wait_s="$2"; shift 2 ;;
    --host) force_host="$2"; shift 2 ;;
    --hosts) HOSTS="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "factory-host-guard: unknown option $1" >&2; exit 2 ;;
  esac
done
case "$kind" in build|bench|light) ;; *) echo "factory-host-guard: --kind must be build, bench or light" >&2; exit 2 ;; esac

case "$cmd" in
  status)
    decide "$kind"; emit "$kind" 1
    exit 0
    ;;
  admit)
    decide "$kind"; rc=$?
    emit "$kind" "$json"
    exit "$rc"
    ;;
  run)
    [ $# -gt 0 ] || { echo "factory-host-guard: run needs -- <cmd>" >&2; exit 2; }
    deadline=$(( $(date +%s) + wait_s ))
    while :; do
      decide "$kind"; rc=$?
      if [ "$rc" = 0 ] && { [ "$kind" = "light" ] || acquire_slot "$kind"; }; then
        break
      fi
      [ "$rc" = 0 ] && { rc=20; VERDICT="deny"; TARGET=""; note "no free guard slot"; }
      if [ "$rc" = 10 ] || [ "$(date +%s)" -ge "$deadline" ]; then
        emit "$kind" "$json"
        exit "$rc"
      fi
      sleep 15
    done
    trap 'release_slot' EXIT
    trap 'release_slot; exit 130' INT TERM
    "$@"
    exit $?
    ;;
  offload)
    [ $# -gt 0 ] || { echo "factory-host-guard: offload needs -- <cmd>" >&2; exit 2; }
    host="$force_host"
    if [ -z "$host" ]; then
      # Rank the remotes regardless of local health: the caller already chose to leave this machine.
      FACTORY_DISK_FLOOR_GB_SAVED="$DISK_FLOOR_GB"; DISK_FLOOR_GB=999999
      decide "$kind"; rc=$?
      DISK_FLOOR_GB="$FACTORY_DISK_FLOOR_GB_SAVED"
      if [ "$rc" != 10 ]; then
        echo "factory-host-guard: DENY, no remote host has capacity ($REASONS)" >&2
        exit 20
      fi
      host="$TARGET"
    fi
    dest="$REMOTE_ROOT/$(basename "$ROOT")-$(id -un)"
    echo "factory-host-guard: offload to $host:$dest" >&2
    # One offload per checkout and host at a time: a second rsync --delete would pull the tree out
    # from under a running build. Set FACTORY_REMOTE_ROOT to a different path to run a second one.
    if ! ssh -o BatchMode=yes -o ConnectTimeout=6 "$host" "mkdir -p '$REMOTE_ROOT' && mkdir '$dest.lock'" 2>/dev/null; then
      echo "factory-host-guard: DENY, another offload of this checkout holds $host:$dest.lock (remove it if its owner died)" >&2
      exit 20
    fi
    trap 'ssh -o BatchMode=yes "$host" "rmdir '"'$dest.lock'"'" 2>/dev/null' EXIT
    ssh -o BatchMode=yes -o ConnectTimeout=6 "$host" "mkdir -p '$dest'" || exit 20
    rsync -az --delete \
      --exclude .jj --exclude .git --exclude .zig-cache --exclude zig-out --exclude zig-cache \
      --exclude target --exclude node_modules --exclude .cache --exclude .fuzz-crashes \
      "$ROOT/" "$host:$dest/" || exit 1
    quoted=""
    for arg in "$@"; do quoted="$quoted $(printf '%q' "$arg")"; done
    # Cargo and the pinned Zig are not on the non-interactive PATH of either host.
    ssh -o BatchMode=yes "$host" "cd '$dest' && PATH=\$HOME/.cargo/bin:\$HOME/.local/bin:\$PATH bash scripts/agent-env.sh --$quoted"
    rc=$?
    exit "$rc"
    ;;
esac
