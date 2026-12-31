#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LOG_DIR="${LOG_DIR:-ci-logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/sanitizers-${RUNNER_OS:-local}.log"
: > "$LOG_FILE"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dither-sanitizers.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

CC="${CC:-clang}"
BIN="build/vm_asan_ubsan"
SAN_PATTERN='ERROR: AddressSanitizer|runtime error:|LeakSanitizer'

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

log "compiling sanitized VM with $CC"
"$CC" -O1 -g \
  -fsanitize=address,undefined \
  -fno-omit-frame-pointer \
  -fno-optimize-sibling-calls \
  src/run.c -lm -o "$BIN"

# LeakSanitizer is only supported on Linux; on macOS ARM64 it aborts immediately.
if [[ "$(uname -s)" == "Linux" ]]; then
  export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=1:halt_on_error=1}"
else
  export ASAN_OPTIONS="${ASAN_OPTIONS:-halt_on_error=1}"
fi
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}"

expect_exit() {
  local expected="$1"
  shift
  local rc=0
  "$@" > /dev/null 2> "$TMP_DIR/stderr.log" || rc=$?

  cat "$TMP_DIR/stderr.log" >> "$LOG_FILE"

  if grep -Eq "$SAN_PATTERN" "$TMP_DIR/stderr.log"; then
    log "sanitizer error while running: $*"
    cat "$TMP_DIR/stderr.log" >&2
    return 1
  fi

  if [[ "$rc" -ne "$expected" ]]; then
    log "expected exit $expected, got $rc: $*"
    cat "$TMP_DIR/stderr.log" >&2
    return 1
  fi
}

log "checking error paths"
expect_exit 1 "$BIN"
expect_exit 1 "$BIN" does-not-exist.dh

: > "$TMP_DIR/empty.dh"
printf 'not a dither program\n' > "$TMP_DIR/garbage.dh"
expect_exit 0 "$BIN" "$TMP_DIR/empty.dh"
expect_exit 0 "$BIN" "$TMP_DIR/garbage.dh"

if [[ "${RUN_EXAMPLES:-1}" == "1" ]]; then
  log "running examples/*.dh"
  for f in examples/*.dh; do
    [[ -e "$f" ]] || continue
    expect_exit 0 "$BIN" "$f"
  done
fi

log "all sanitizer checks passed"