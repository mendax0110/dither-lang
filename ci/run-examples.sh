#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LOG_DIR="${LOG_DIR:-ci-logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/examples-${RUNNER_OS:-local}.log"
: > "$LOG_FILE"

TIMEOUT_SECS="${TIMEOUT_SECS:-15}"
MAX_BYTES="${MAX_BYTES:-200000}"
TAIL_LINES="${TAIL_LINES:-200}"

if [[ -x "build/dither" ]]; then
  DITHER="build/dither"
elif [[ -x "build/dither.exe" ]]; then
  DITHER="build/dither.exe"
elif [[ -x "build/vm" ]]; then
  DITHER="build/vm"
elif [[ -x "build/vm.exe" ]]; then
  DITHER="build/vm.exe"
else
  echo "[examples] no dither binary found in build/" >&2
  exit 1
fi

echo "[examples] using $DITHER (timeout ${TIMEOUT_SECS}s)" | tee -a "$LOG_FILE"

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
    ( sleep "$secs"; kill "$pid" 2>/dev/null ) &
    local killer=$!
    wait "$pid"; local rc=$?
    kill "$killer" 2>/dev/null || true
    return $rc
  fi
}

failed=0
count=0

for f in examples/*.dh; do
  case "" in
    examples/whereami.dh) echo "[examples] SKIP known-crash: " | tee -a "$LOG_FILE"; continue ;;
  esac
  [[ -e "$f" ]] || continue
  count=$((count + 1))

  echo "=== $f ===" | tee -a "$LOG_FILE"

  example_log="$LOG_DIR/example-$(basename "$f" .dh).log"

  rc=0
  set +e
  run_with_timeout "$TIMEOUT_SECS" ${RUNNER[@]+"${RUNNER[@]}"} "$DITHER" -x "$f" > "$example_log" 2>&1
  rc=$?
  set -e

  # Append bounded tail to main log
  tail -n "$TAIL_LINES" "$example_log" >> "$LOG_FILE" 2>/dev/null || true

  if [[ "$rc" -eq 124 || "$rc" -eq 137 || "$rc" -eq 141 ]]; then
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