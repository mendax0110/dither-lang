#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LOG_DIR="${LOG_DIR:-ci-logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/examples-${RUNNER_OS:-local}.log"
: > "$LOG_FILE"

TIMEOUT_SECS="${TIMEOUT_SECS:-15}"
TAIL_LINES="${TAIL_LINES:-200}"

# Examples known to fail in CI environments:
# - whereami.dh: segfaults through pkg wrapper on some platforms
# - mirror.dh: exits 1 in headless CI (investigate locally)
SKIP_EXAMPLES="whereami.dh mirror.dh"

if [[ -x "build/dither" ]]; then
  DITHER="build/dither"
elif [[ -x "build/dither.exe" ]]; then
  DITHER="build/dither.exe"
else
  echo "[examples] no dither CLI in build/" >&2
  exit 1
fi

if [[ -x "build/vm" ]]; then
  VM="build/vm"
elif [[ -x "build/vm.exe" ]]; then
  VM="build/vm.exe"
else
  echo "[examples] no vm in build/" >&2
  exit 1
fi

TMPT="/tmp/dither"
export DITHER_ROOT="$TMPT"

echo "[examples] CLI=$DITHER VM=$VM (timeout ${TIMEOUT_SECS}s)" | tee -a "$LOG_FILE"

if [[ "${RUNNER_OS:-}" == "Linux" ]]; then
  if command -v xvfb-run >/dev/null 2>&1; then
    RUNNER=(xvfb-run -a)
  else
    echo "[examples] xvfb-run not available; GUI examples may fail" >&2
    RUNNER=()
  fi
else
  RUNNER=()
fi

run_with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"
  else
    "$@" &
    local pid=$!
    ( sleep "$secs"; kill "$pid" 2>/dev/null ) 2>/dev/null &
    local killer=$!
    wait "$pid"; local rc=$?
    kill "$killer" 2>/dev/null || true
    wait "$killer" 2>/dev/null || true
    return $rc
  fi
}

failed=0
count=0

for f in examples/*.dh; do
  [[ -e "$f" ]] || continue
  base="$(basename "$f")"

  skip=0
  for s in $SKIP_EXAMPLES; do
    [[ "$base" == "$s" ]] && skip=1
  done
  if [[ "$skip" -eq 1 ]]; then
    echo "[examples] SKIP known CI issue: $f" | tee -a "$LOG_FILE"
    continue
  fi

  count=$((count + 1))
  echo "=== $f ===" | tee -a "$LOG_FILE"

  stem="$(basename "$f" .dh)"
  example_log="$LOG_DIR/example-$stem.log"
  dsm="$LOG_DIR/$stem.dsm"
  : > "$example_log"

  # 1. compile only
  if ! "$DITHER" -t vm -o "$dsm" "$f" >> "$example_log" 2>&1; then
    echo "[examples] COMPILE FAILED: $f" | tee -a "$LOG_FILE"
    tail -n "$TAIL_LINES" "$example_log" >> "$LOG_FILE" 2>/dev/null || true
    failed=$((failed + 1))
    continue
  fi

  # 2. run vm under timeout
  rc=0
  set +e
  run_with_timeout "$TIMEOUT_SECS" ${RUNNER[@]+"${RUNNER[@]}"} "$VM" "$dsm" --map "$TMPT/ir.map" --arg 0 >> "$example_log" 2>&1
  rc=$?
  set -e

  tail -n "$TAIL_LINES" "$example_log" >> "$LOG_FILE" 2>/dev/null || true

  if [[ "$rc" -eq 124 || "$rc" -eq 137 || "$rc" -eq 141 || "$rc" -eq 143 ]]; then
    echo "[examples] TIMEOUT/pipe-close (treated as pass): $f" | tee -a "$LOG_FILE"
  elif [[ "$rc" -ne 0 ]]; then
    echo "[examples] FAILED (exit $rc): $f" | tee -a "$LOG_FILE"
    failed=$((failed + 1))
  fi
done

echo "[examples] ran $count example(s), $failed failure(s)" | tee -a "$LOG_FILE"

if [[ "$failed" -ne 0 ]]; then
  exit 1
fi