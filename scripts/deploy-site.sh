#!/usr/bin/env bash
# The one sanctioned way to deploy a static site (benchmarks.tevm.sh, benchmarks.tevm.app,
# benchmarks.smithers.sh). It runs scripts/check-site-deploy.mjs first and deploys only on exit 0,
# so a corrupted app.js, invalid site-data.json or broken asset link never reaches production.
#
# Usage:
#   scripts/deploy-site.sh <site-root> [--target wrangler|vercel] [--public DIR] [--ignore PREFIX]... [--dry-run]
#
# <site-root> holds wrangler.jsonc (or the Vercel project) and the asset directory `public/`.
# --dry-run runs the gate and prints the deploy command without running it.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root=""; target="wrangler"; public=""; dry=0; gate_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    --public) public="$2"; shift 2 ;;
    --ignore) gate_args+=("--ignore" "$2"); shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "deploy-site: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$root" ] || { echo "deploy-site: unexpected argument $1" >&2; exit 2; }; root="$1"; shift ;;
  esac
done
[ -n "$root" ] && [ -d "$root" ] || { echo "deploy-site: <site-root> is missing or not a directory" >&2; exit 2; }
root="$(cd "$root" && pwd)"
if [ -z "$public" ] && [ "$target" = "wrangler" ]; then
  # Gate the directory wrangler uploads (`assets.directory`), not a guess.
  cfg=""
  for name in wrangler.jsonc wrangler.json; do [ -f "$root/$name" ] && { cfg="$root/$name"; break; }; done
  if [ -z "$cfg" ]; then
    echo "deploy-site: $root has no wrangler.jsonc; pass --public DIR so the gated directory is explicit" >&2
    exit 2
  fi
  dir="$(node -e '
    const text = require("fs").readFileSync(process.argv[1], "utf8").replace(/^\s*\/\/.*$/gm, "");
    const dir = JSON.parse(text)?.assets?.directory;
    if (typeof dir !== "string" || dir === "") process.exit(3);
    console.log(dir);' "$cfg")" || { echo "deploy-site: cannot read assets.directory from $cfg; pass --public DIR" >&2; exit 2; }
  public="$(cd "$root" && cd "$dir" && pwd)" || { echo "deploy-site: assets.directory \"$dir\" does not exist" >&2; exit 1; }
fi
public="${public:-$root/public}"

case "$target" in
  wrangler)
    if [ -x "$root/node_modules/.bin/wrangler" ]; then deploy=("$root/node_modules/.bin/wrangler" deploy); else deploy=(npx wrangler deploy); fi
    workdir="$root" ;;
  vercel) deploy=(npx vercel deploy --prod); workdir="$public" ;;
  *) echo "deploy-site: --target must be wrangler or vercel" >&2; exit 2 ;;
esac

echo "deploy-site: gate $public"
if ! node "$here/check-site-deploy.mjs" "$public" --require-data ${gate_args[@]+"${gate_args[@]}"}; then
  echo "deploy-site: NOT DEPLOYED. Fix the failures above and rerun." >&2
  exit 1
fi
if [ "$dry" = 1 ]; then
  echo "deploy-site: dry run, would run in $workdir: ${deploy[*]}"
  exit 0
fi
cd "$workdir"
exec "${deploy[@]}"
