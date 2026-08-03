#!/bin/bash
# Single entry point for the whole repo's test surface: the Windows mocked
# suite, the Windows real end-to-end check, and a check that the committed
# dist/windows/ output still matches what was just built and tested.
#
# macOS is not yet implemented for this project - this script prints a
# clear "not yet implemented" note for it rather than silently omitting it.
#
# Logs land under test_logs/<timestamp>/ (and test_logs/latest/).
#
# Usage:
#   ./run_all_tests.sh --host <windows-ip> --user <windows-user> (--key <path> | --password <pw>) [--port <port>]
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

LOG_DIR="$ROOT_DIR/test_logs/$(date +%Y%m%d_%H%M%S)"
mkdir -p "$LOG_DIR"
ln -sfn "$LOG_DIR" "$ROOT_DIR/test_logs/latest"
echo "Logging each stage to $LOG_DIR (also test_logs/latest/)"

REMOTE_HOST=""
REMOTE_USER=""
REMOTE_KEY="$HOME/.ssh/utm_windows_vm"
REMOTE_PASSWORD=""
REMOTE_PORT="22"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) REMOTE_HOST="$2"; shift 2 ;;
    --user) REMOTE_USER="$2"; shift 2 ;;
    --key) REMOTE_KEY="$2"; shift 2 ;;
    --password) REMOTE_PASSWORD="$2"; shift 2 ;;
    --port) REMOTE_PORT="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --host <windows-ip> --user <windows-user> (--key <path> | --password <pw>) [--port <port>]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$REMOTE_HOST" || -z "$REMOTE_USER" ]]; then
  echo "Error: --host and --user are required (the Windows VM used for every stage)" >&2
  exit 1
fi

if [[ -n "$REMOTE_PASSWORD" ]]; then
  WIN_AUTH_ARGS=(--password "$REMOTE_PASSWORD")
else
  WIN_AUTH_ARGS=(--key "$REMOTE_KEY")
fi
WIN_AUTH_ARGS+=(--port "$REMOTE_PORT")

STAGE_NAMES=()
STAGE_RESULTS=()
STAGE_LOGS=()

run_stage() {
  local name="$1" slug="$2"; shift 2
  local log_file="$LOG_DIR/$slug.log"
  : >"$log_file"
  echo
  echo "############################################################"
  echo "### $name"
  echo "### (log: $log_file)"
  echo "############################################################"
  set +e
  "$@" 2>&1 | tee -a "$log_file"
  local status=${PIPESTATUS[0]}
  set -e
  if [[ "$status" -eq 0 ]]; then
    STAGE_RESULTS+=("PASS")
  else
    STAGE_RESULTS+=("FAIL")
  fi
  STAGE_NAMES+=("$name")
  STAGE_LOGS+=("$log_file")
}

run_stage "windows mocked suite (ps_scripts, windows-remote)" "windows_mocked" \
  "$ROOT_DIR/ps_scripts/run_all_tests.sh" --target windows-remote \
    --host "$REMOTE_HOST" --user "$REMOTE_USER" "${WIN_AUTH_ARGS[@]}"

run_stage "windows real-world check (windows-remote)" "windows_real_world" \
  "$ROOT_DIR/real_world_check_remove_edge_extension.sh" --platform windows-remote \
    --host "$REMOTE_HOST" --user "$REMOTE_USER" "${WIN_AUTH_ARGS[@]}"

echo
echo "############################################################"
echo "### dist/ freshness check"
echo "############################################################"
DIST_CHECK_LOG="$LOG_DIR/dist_freshness.log"
{
  "$ROOT_DIR/ps_scripts/build.sh"
  if diff -q "$ROOT_DIR/ps_scripts/dist/Remove-EdgeExtension.ps1" "$ROOT_DIR/dist/windows/Remove-EdgeExtension.ps1" >/dev/null 2>&1; then
    echo "OK: committed dist/windows/Remove-EdgeExtension.ps1 matches lib/ (run ./build.sh if this ever drifts)"
    exit 0
  else
    echo "FAIL: dist/windows/Remove-EdgeExtension.ps1 does not match a fresh build from lib/ - run ./build.sh and commit the result." >&2
    exit 1
  fi
} 2>&1 | tee -a "$DIST_CHECK_LOG"
DIST_STATUS=${PIPESTATUS[0]}
STAGE_NAMES+=("dist/ freshness check")
STAGE_LOGS+=("$DIST_CHECK_LOG")
if [[ "$DIST_STATUS" -eq 0 ]]; then STAGE_RESULTS+=("PASS"); else STAGE_RESULTS+=("FAIL"); fi

echo
echo "############################################################"
echo "### macOS"
echo "############################################################"
echo "Not yet implemented for this project (no js_scripts/ suite, no mac real-world check). Skipping."
STAGE_NAMES+=("macOS (mocked + real-world)")
STAGE_RESULTS+=("SKIP-NOT-IMPLEMENTED")
STAGE_LOGS+=("-")

echo
echo "############################################################"
echo "### Summary"
echo "############################################################"
overall_status=0
for i in "${!STAGE_NAMES[@]}"; do
  printf '  %-20s %-45s %s\n' "${STAGE_RESULTS[$i]}" "${STAGE_NAMES[$i]}" "${STAGE_LOGS[$i]}"
  [[ "${STAGE_RESULTS[$i]}" == "FAIL" ]] && overall_status=1
done
echo "Logs: $LOG_DIR"
echo "Latest: $ROOT_DIR/test_logs/latest/"
exit "$overall_status"
