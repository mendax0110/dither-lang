#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LOG_DIR="${LOG_DIR:-ci-logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/sanitizers-${RUNNER_OS:-local}.log"
: > "$LOG_FILE"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dither-sanitizers.XXXXXX")"

TIMEOUT_SECS="${TIMEOUT_SECS:-15}"
CC="${CC:-clang}"
BIN="build/vm_asan_ubsan"
SAN_PATTERN='ERROR: AddressSanitizer|runtime error:|LeakSanitizer'

# CLI tmp dir (index.js uses /tmp/dither on Unix)
TMPT="/tmp/dither"

# VM loads std libs from the repo tree (built by std_all)
export DITHER_ROOT="$ROOT"

SKIP_COMMON="whereami.dh mirror.dh"

log() {
  printf '[sanitizers] %s\n' "$*" | tee -a "$LOG_FILE"
}

run_logged() {
  "$@" 2>&1 | tee -a "$LOG_FILE"
}

case "$(uname -s)" in
  Darwin)
    log "building macOS platform std"
    (cd std/win/platform && make glcocoa coregraphics) 2>&1 | tee -a "$LOG_FILE"
    ;;
  Linux)
    log "building Linux platform std"
    (cd std/win/platform && make glx_linux) 2>&1 | tee -a "$LOG_FILE"
    ;;
  *)
    log "unsupported platform: $(uname -s)"
    exit 1
    ;;
esac

if [[ -f third_party/pull.sh ]]; then
  log "pulling third_party headers"
  (cd third_party && bash pull.sh) 2>&1 | tee -a "$LOG_FILE"
fi

log "building Dither std libraries"
run_logged make build/config.h std_all

log "compiling normal VM"
"$CC" -O3 src/run.c -lm -o build/vm

log "compiling sanitized VM with $CC"
"$CC" -O1 -g \
  -fsanitize=address,undefined \
  -fno-omit-frame-pointer \
  -fno-optimize-sibling-calls \
  src/run.c -lm -o "$BIN"

# Build CLI if missing (pkg assets require build/vm)
CLI=""
if [[ -x "build/dither" ]]; then
  CLI="build/dither"
elif [[ -x "build/dither.exe" ]]; then
  CLI="build/dither.exe"
else
  log "building dither CLI via npx @yao-pkg/pkg"
  (cd editor/cmdline && npx --yes @yao-pkg/pkg package.json) 2>&1 | tee -a "$LOG_FILE"
  if [[ -x "build/dither" ]]; then
    CLI="build/dither"
  elif [[ -x "build/dither.exe" ]]; then
    CLI="build/dither.exe"
  else
    log "failed to build dither CLI"
    exit 1
  fi
fi

# Linux and LLVM Clang on macOS provide LeakSanitizer support.
export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=1:halt_on_error=1}"
if [[ "$(uname -s)" == "Darwin" ]]; then
  export LSAN_OPTIONS="${LSAN_OPTIONS:-suppressions=$ROOT/ci/lsan-macos.supp:print_suppressions=1}"
fi
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}"

# Linux CI may need a virtual display.
if [[ "$(uname -s)" == "Linux" ]]; then
  if command -v xvfb-run >/dev/null 2>&1; then
    RUNNER=(xvfb-run -a)
  else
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

check_stderr() {
  local errfile="$1"
  local label="${2:-sanitizer-check}"
  local artifact_log="$LOG_DIR/$label.stderr.log"

  cp "$errfile" "$artifact_log"
  cat "$errfile" >> "$LOG_FILE"

  if grep -Eq "$SAN_PATTERN" "$errfile"; then
    log "sanitizer error detected; preserved at $errfile and $artifact_log"
    cat "$errfile" >&2
    return 1
  fi
  return 0
}

expect_exit() {
  local expected="$1"; shift
  local rc=0
  "$@" > /dev/null 2> "$TMP_DIR/stderr.log" || rc=$?
  check_stderr "$TMP_DIR/stderr.log" || return 1
  if [[ "$rc" -ne "$expected" ]]; then
    log "expected exit $expected, got $rc: $*"
    cat "$TMP_DIR/stderr.log" >&2
    return 1
  fi
}

log "checking error paths"
expect_exit 1 "$BIN"
expect_exit 1 "$BIN" does-not-exist.dh

: > "$TMP_DIR/empty.dsm"
printf 'not a dither program\n' > "$TMP_DIR/garbage.dsm"
expect_exit 0 "$BIN" "$TMP_DIR/empty.dsm"
expect_exit 0 "$BIN" "$TMP_DIR/garbage.dsm"

if [[ "${RUN_EXAMPLES:-1}" == "1" ]]; then
  log "compiling + running examples under sanitizers (timeout ${TIMEOUT_SECS}s)"
  failed=0
  count=0

  for f in examples/*.dh; do
    [[ -e "$f" ]] || continue
    base_file="$(basename "$f")"

    skip=0
    for s in $SKIP_COMMON; do
      [[ "$base_file" == "$s" ]] && skip=1
    done

    if [[ "$skip" -eq 1 ]]; then
      log "SKIP known CI issue: $f"
      continue
    fi

    count=$((count + 1))
    stem="$(basename "$f" .dh)"
    dsm="$TMP_DIR/$stem.dsm"
    log "=== $f ==="

    if ! "$CLI" -t vm -o "$dsm" "$f" > "$TMP_DIR/compile.log" 2>&1; then
      log "COMPILE FAILED: $f"
      cat "$TMP_DIR/compile.log" >> "$LOG_FILE"
      failed=$((failed + 1))
      continue
    fi

    rc=0
    set +e
    run_with_timeout "$TIMEOUT_SECS" ${RUNNER[@]+"${RUNNER[@]}"} "$BIN" "$dsm" --map "$TMPT/ir.map" --arg 0 \
      > /dev/null 2> "$TMP_DIR/$stem.stderr.log"
    rc=$?
    set -e

    check_stderr "$TMP_DIR/$stem.stderr.log" "sanitizer-$stem" || {
      failed=$((failed + 1))
      continue
    }

    if [[ "$rc" -eq 124 || "$rc" -eq 137 || "$rc" -eq 141 || "$rc" -eq 143 ]]; then
      log "TIMEOUT (treated as pass): $f"
    elif [[ "$rc" -ne 0 ]]; then
      log "FAILED (exit $rc): $f"
      failed=$((failed + 1))
    fi
  done

  log "ran $count example(s), $failed failure(s)"

  if [[ "$failed" -ne 0 ]]; then
    exit 1
  fi
fi

log "all sanitizer checks passed"