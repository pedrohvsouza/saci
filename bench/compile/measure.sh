#!/usr/bin/env bash
set -euo pipefail

# Measures compile time and compiled function counts for a generated app and
# CityWizard. Builds run through /home/agent/bin/spec-slot when present.
#
# Usage:
#   bench/compile/measure.sh app [LABEL]
#   bench/compile/measure.sh cw  [LABEL]
#   bench/compile/measure.sh both [LABEL]
#
# Environment:
#   APP_DIR=/tmp/saci_compile_app   generated app directory (regenerated if absent)
#   CW_DIR=/tmp/cw                  CityWizard copy (recreated from /home/agent/citywizard)
#   OUT_DIR=/tmp/saci-compile-measure
#   REGEN=1                         regenerate the generated app
#   RECOPY_CW=1                     recopy CityWizard even if CW_DIR exists
#   CRYSTAL=${CRYSTAL:-crystal}
#   SLOT=/home/agent/bin/spec-slot  slot limiter prefix (empty disables)
#   BUILD_ARGS=""                     extra crystal build flags (e.g. --release)

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
MODE=${1:-both}
LABEL=${2:-}
APP_DIR=${APP_DIR:-/tmp/saci_compile_app}
APP_NAME=${APP_NAME:-saci_compile_app}
CW_DIR=${CW_DIR:-/tmp/cw}
OUT_DIR=${OUT_DIR:-/tmp/saci-compile-measure}
REGEN=${REGEN:-0}
RECOPY_CW=${RECOPY_CW:-0}
CRYSTAL_BIN=${CRYSTAL:-crystal}
SLOT=${SLOT-/home/agent/bin/spec-slot}
BUILD_ARGS=${BUILD_ARGS:-}
WORK="$OUT_DIR/work"
mkdir -p "$OUT_DIR" "$WORK"

run_build() {
  if [ -n "$SLOT" ] && [ -x "$SLOT" ]; then
    $SLOT "$CRYSTAL_BIN" "$@"
  else
    "$CRYSTAL_BIN" "$@"
  fi
}

ensure_gen_helper() {
  local helper="$WORK/gen_app"
  if [ ! -x "$helper" ] || [ "$ROOT/bench/compile/gen_app.cr" -nt "$helper" ]; then
    run_build build "$ROOT/bench/compile/gen_app.cr" -o "$helper"
  fi
}

generate_app() {
  ensure_gen_helper
  rm -rf "$APP_DIR"
  "$WORK/gen_app" "$APP_DIR" "$APP_NAME" > "$WORK/gen.log" 2>&1 || {
    tail -40 "$WORK/gen.log" >&2
    exit 1
  }
}

ensure_app() {
  if [ "$REGEN" = "1" ] || [ ! -f "$APP_DIR/src/$APP_NAME.cr" ]; then
    generate_app
  fi
  mkdir -p "$APP_DIR/lib"
  rm -rf "$APP_DIR/lib/saci"
  ln -s "$ROOT" "$APP_DIR/lib/saci"
  if [ ! -e "$APP_DIR/lib/db" ]; then
    ln -s "$ROOT/lib/db" "$APP_DIR/lib/db"
  fi
  if [ ! -e "$APP_DIR/lib/sqlite3" ]; then
    ln -s "$ROOT/lib/sqlite3" "$APP_DIR/lib/sqlite3"
  fi
}

ensure_cw() {
  if [ "$RECOPY_CW" = "1" ] || [ ! -d "$CW_DIR" ]; then
    rm -rf "$CW_DIR"
    cp -a /home/agent/citywizard "$CW_DIR"
  fi
  rm -rf "$CW_DIR/lib/saci"
  ln -s "$ROOT" "$CW_DIR/lib/saci"
}

# build_pair NAME DIR ENTRY TOUCH_FILE
build_pair() {
  local name=$1 dir=$2 entry=$3 touch_file=$4
  local cache="$OUT_DIR/cache-$name"
  local tag="${LABEL:+.$LABEL}"
  local cold="$OUT_DIR/$name$tag.cold.stats"
  local warm="$OUT_DIR/$name$tag.warm.stats"
  local binary="$OUT_DIR/$name$tag.bin"
  local cold_time="$OUT_DIR/$name$tag.cold.time"
  local warm_time="$OUT_DIR/$name$tag.warm.time"

  echo "==> $name: cold build" >&2
  rm -rf "$cache"
  local start end
  start=$(python3 -c 'import time; print(time.time())')
  ( cd "$dir" && CRYSTAL_CACHE_DIR="$cache" run_build build $BUILD_ARGS --stats "$entry" -o "$binary" ) > "$cold" 2>&1 || {
    tail -60 "$cold" >&2
    exit 1
  }
  end=$(python3 -c 'import time; print(time.time())')
  python3 -c "print($end - $start)" > "$cold_time"

  echo "==> $name: warm build (after touching $touch_file)" >&2
  touch "$dir/$touch_file"
  start=$(python3 -c 'import time; print(time.time())')
  ( cd "$dir" && CRYSTAL_CACHE_DIR="$cache" run_build build $BUILD_ARGS --stats "$entry" -o "$binary" ) > "$warm" 2>&1 || {
    tail -60 "$warm" >&2
    exit 1
  }
  end=$(python3 -c 'import time; print(time.time())')
  python3 -c "print($end - $start)" > "$warm_time"

  nm --defined-only "$binary" > "$OUT_DIR/$name$tag.nm"
  local json="$OUT_DIR/$name$tag.json"
  python3 "$ROOT/bench/compile/summarize.py" --label "$name${tag:+ ($LABEL)}" \
    --stats "$warm" --cold-stats "$cold" \
    --wall "$(cat "$warm_time")" --cold-wall "$(cat "$cold_time")" \
    --binary "$binary" --json "$json"
  echo
}

case "$MODE" in
  app)
    ensure_app
    build_pair app "$APP_DIR" "src/$APP_NAME.cr" "src/models/account.cr"
    ;;
  cw)
    ensure_cw
    build_pair cw "$CW_DIR" "src/citywizard.cr" "src/models/application_record.cr"
    ;;
  both)
    ensure_app
    build_pair app "$APP_DIR" "src/$APP_NAME.cr" "src/models/account.cr"
    ensure_cw
    build_pair cw "$CW_DIR" "src/citywizard.cr" "src/models/application_record.cr"
    ;;
  *)
    echo "Usage: $0 app|cw|both [LABEL]" >&2
    exit 2
    ;;
esac
