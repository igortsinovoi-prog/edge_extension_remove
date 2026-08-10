#!/bin/bash
# Real end-to-end check against a real Windows box's real filesystem and
# real HKLM registry policy - no mocks, and the core install/remove cycle
# uses a REAL extension installed directly from the Microsoft Edge Add-ons
# store (not a synthetic fixture):
#
#   uBlock Origin Lite
#   https://microsoftedge.microsoft.com/addons/detail/ublock-origin-lite/cimighlppcgcoapaliogpjjdehbnofhn
#   extension_id: cimighlppcgcoapaliogpjjdehbnofhn
#
# It's force-installed once via the same ExtensionSettings registry policy
# mechanism Remove-EdgeExtension.ps1 itself uses ("installation_mode":
# "force_installed", "update_url": the real Edge Add-ons store endpoint),
# then a real msedge.exe is launched so Edge's own policy engine actually
# downloads and installs it from Microsoft's real servers. The script polls
# real disk state until the real Extensions\<id>\<version>\manifest.json
# shows up - if that never happens (no network, store outage, policy not
# applied), the check fails loudly rather than silently substituting a fake.
#
# That one real download is then reused (via a real on-disk copy, not a
# re-download) to seed every other scenario that needs an "already
# installed" precondition - repeating a real network install ~10 times per
# run would make the suite both slow and flaky against an external store.
# Every removal these scenarios exercise is still real Remove-Item /
# real registry-write activity against a real copy of the real extension's
# actual files.
#
# A second real (but never installed) Edge Add-on id - uBlock Origin Scope,
# epeadigopeefdedphdmpknbpjjkijlla - stands in for "some other extension's
# policy entry" in scenario 8, which only tests that our JSON merge doesn't
# clobber unrelated entries; it doesn't need to actually be installed.
#
# Self-cleaning: backs up the real ExtensionSettings registry value (and
# whether the Policies\Microsoft\Edge key existed at all) before any
# scenario runs, and restores that exact original state on every exit path.
# Also removes every extension folder/backup copy it creates and
# force-closes only msedge.exe processes it itself launched.
#
# Only "windows-remote" is implemented today (drives everything over SSH
# from this Mac; no bash-on-Windows requirement). A macOS side does not
# exist yet for this script - `--platform mac` prints a clear "not yet
# implemented" message and exits nonzero rather than silently doing nothing.
#
# Usage:
#   ./real_world_check_remove_edge_extension.sh --platform windows-remote \
#     --host <ip> --user <admin-user> (--key <path> | --password <pw>) [--port <port>]
#   ./real_world_check_remove_edge_extension.sh --platform windows-remote \
#     --host <ip> --user <admin-user> --password <pw> --scenario 3 --scenario 5
#   ./real_world_check_remove_edge_extension.sh --platform windows-rtr \
#     --host <ip> --user <admin-user> --password <pw> --device-aid <AID>
#     (still needs --host/--user for harness-side setup over plain SSH - RTR
#     is only the channel used to invoke the deployed script itself. AID
#     and FALCON_CLIENT_ID/FALCON_CLIENT_SECRET can live in .env.local -
#     see WIN_DEVICE_AID there - instead of being passed/exported each time.)
#
# Scenarios:
#   1  extension absent everywhere, not yet blocked -> success, changed=true, registry_action=set
#   2  re-run of 1 (already blocked, still absent) -> skipped, changed=false, registry_action=noop
#   -- real install from the Microsoft Edge Add-ons store happens here --
#   3  the just-installed real extension, present in Default -> success, changed=true, removed on disk + registry set
#   4  real extension present in two profiles for the same user -> both removed, removals_found=2
#   5  dry_run:true with the real extension present -> skipped, nothing deleted or written
#   6  invalid extension_id -> INVALID_PARAMS
#   7  mixed-case extension_id input still finds/removes the real lowercase on-disk folder
#   8  a second, real, unrelated extension id already present in ExtensionSettings survives our write untouched
#   9  close_running_edge:false (default) with a real msedge.exe running -> left running
#  10  close_running_edge:true with a real msedge.exe running -> force-closed, then relaunched
#  11  Policies\Microsoft\Edge registry key entirely absent (fresh-machine shape) -> key hierarchy created, still succeeds
#  12  Edge's own real profile state (Preferences/Secure Preferences - not just our on-disk folder check) no
#      longer references the extension after removal + a real relaunch to reconcile - with a positive control
#      confirming those same files do reference it right after a genuine install. Runs its own second real
#      install (a raw file copy is never registered into Preferences by Edge, so reusing the backup wouldn't
#      exercise this check meaningfully)
#  13  after removal, the resulting "blocked" policy actually prevents installation - proven by trying to force
#      the same id via a second, independent real policy (ExtensionInstallForcelist) and confirming it never
#      installs, reusing the same launch+poll machinery already proven reliable for the real install above
#  14  a file locked inside the extension folder (by a separate deterministic process, not Edge itself - see
#      the scenario's own comment for why) with a real Edge also running and close_running_edge:true -> Edge
#      still gets closed before the delete is attempted and relaunched after, but the delete still fails
#      gracefully (DELETE_FAILED, not a crash) since something else entirely holds the lock; changed is still
#      true because the registry write succeeded independently. A second run after releasing the lock succeeds.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORIG_ARGS=("$@")

# Local-only device AIDs / Falcon API credentials for --platform
# windows-rtr - see .env.local's own contents and .gitignore. set -a so
# FALCON_CLIENT_ID/FALCON_CLIENT_SECRET are actually exported (rtr_token()
# reads them from the environment), not just set in this shell.
if [[ -f "$ROOT_DIR/.env.local" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$ROOT_DIR/.env.local"
  set +a
fi

PLATFORM=""
REMOTE_HOST=""
REMOTE_USER=""
REMOTE_KEY="$HOME/.ssh/utm_windows_vm"
REMOTE_PASSWORD=""
REMOTE_PORT="22"
ONLY_SCENARIOS=()
# --platform windows-rtr only: target device AID for the real RTR session
# (see rtr_run_dist_script_windows, further down). Falcon API credentials
# come from FALCON_CLIENT_ID/FALCON_CLIENT_SECRET in the environment only,
# never a flag (shell history/process-list exposure) - see rtr_token().
# Defaults from .env.local's WIN_DEVICE_AID if present, overridable with
# --device-aid either way.
DEVICE_AID="${WIN_DEVICE_AID:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    --host) REMOTE_HOST="$2"; shift 2 ;;
    --user) REMOTE_USER="$2"; shift 2 ;;
    --key) REMOTE_KEY="$2"; shift 2 ;;
    --password) REMOTE_PASSWORD="$2"; shift 2 ;;
    --port) REMOTE_PORT="$2"; shift 2 ;;
    --scenario) ONLY_SCENARIOS+=("$2"); shift 2 ;;
    --device-aid) DEVICE_AID="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --platform windows-remote|windows-rtr --host <ip> --user <user> (--key <path> | --password <pw>) [--port <port>] [--device-aid AID] [--scenario N]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$PLATFORM" == "mac" || "$PLATFORM" == "mac-rtr" ]]; then
  echo "Platform '$PLATFORM': not yet implemented for this script - only 'windows-remote' and 'windows-rtr' exist today. Skipping." >&2
  exit 2
fi
if [[ "$PLATFORM" != "windows-remote" && "$PLATFORM" != "windows-rtr" ]]; then
  echo "Error: --platform must be 'windows-remote' or 'windows-rtr'" >&2
  exit 1
fi
if [[ -z "$REMOTE_HOST" || -z "$REMOTE_USER" ]]; then
  echo "Error: $PLATFORM requires --host and --user (windows-rtr still uses plain admin SSH for all harness-side setup/verification - RTR is only the channel used to invoke the deployed script itself)" >&2
  exit 1
fi
if [[ "$PLATFORM" == "windows-rtr" && -z "$DEVICE_AID" ]]; then
  echo "Error: --platform windows-rtr requires --device-aid <AID> (or WIN_DEVICE_AID in .env.local)" >&2
  exit 1
fi

should_run_scenario() {
  local n="$1"
  [[ ${#ONLY_SCENARIOS[@]} -eq 0 ]] && return 0
  local s
  for s in "${ONLY_SCENARIOS[@]}"; do
    [[ "$s" == "$n" ]] && return 0
  done
  return 1
}

# ----- Logging: tee full run to test_logs/<timestamp>/, plus test_logs/latest/ -----
if [[ -z "${_EDGE_RWC_TEE_ACTIVE:-}" ]]; then
  LOG_STAMP="$(date +%Y%m%d_%H%M%S)"
  LOG_DIR="$ROOT_DIR/test_logs/$LOG_STAMP"
  mkdir -p "$LOG_DIR"
  ln -sfn "$LOG_DIR" "$ROOT_DIR/test_logs/latest"
  LOG_FILE="$LOG_DIR/real_world_${PLATFORM}.log"
  : >"$LOG_FILE"
  export _EDGE_RWC_TEE_ACTIVE=1
  export _EDGE_RWC_LOG_FILE="$LOG_FILE"
  {
    echo "############################################################"
    echo "### real-world check start"
    echo "### platform=$PLATFORM host=$REMOTE_HOST"
    echo "### log=$LOG_FILE (also test_logs/latest/)"
    echo "############################################################"
  } | tee -a "$LOG_FILE" >/dev/null
  set +e
  "$0" "${ORIG_ARGS[@]}" 2>&1 | tee -a "$LOG_FILE"
  _rc=${PIPESTATUS[0]}
  set -e
  {
    echo
    echo "############################################################"
    echo "### real-world check finished rc=$_rc"
    echo "### log: $LOG_FILE"
    echo "############################################################"
  } | tee -a "$LOG_FILE"
  exit "$_rc"
fi

echo "Logging to ${_EDGE_RWC_LOG_FILE} (also test_logs/latest/)"
# LOG_DIR itself isn't exported to this re-exec'd child - only the two
# _EDGE_RWC_* vars are - so derive it here in case a scenario ever needs to
# save an extra artifact alongside the main log.
LOG_DIR="$(dirname "$_EDGE_RWC_LOG_FILE")"

# ----- SSH / SCP plumbing -----
if [[ -n "$REMOTE_PASSWORD" ]]; then
  if ! command -v sshpass >/dev/null 2>&1; then
    echo "Error: --password requires sshpass (brew install sshpass)" >&2
    exit 1
  fi
  COMMON_OPTS=(-o StrictHostKeyChecking=accept-new -o PreferredAuthentications=password -o PubkeyAuthentication=no)
  export SSHPASS="$REMOTE_PASSWORD"
  SSH_PREFIX=(sshpass -eSSHPASS ssh)
  SCP_PREFIX=(sshpass -eSSHPASS scp)
else
  COMMON_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -i "$REMOTE_KEY")
  SSH_PREFIX=(ssh)
  SCP_PREFIX=(scp)
fi
# ssh takes the port via -p, scp via -P - everything else is shared.
SSH_OPTS=("${COMMON_OPTS[@]}" -p "$REMOTE_PORT")
SCP_OPTS=("${COMMON_OPTS[@]}" -P "$REMOTE_PORT")
REMOTE="$REMOTE_USER@$REMOTE_HOST"

# Feed remote PowerShell via a real temp .ps1 + `-File`, never `-Command -`:
# Windows PowerShell reading a multi-line control-flow script from
# non-interactive piped stdin silently stops at the first multi-line `{`
# block, exit code 0, no error. `-File` reads the whole script up front.
remote_ps() {
  local local_script remote_script rc
  local_script="$(mktemp /tmp/edge_rwc_ps.XXXXXX)"
  cat >"$local_script"
  remote_script="C:\\Users\\${REMOTE_USER}\\edge_rwc_ps_$$_${RANDOM}.ps1"
  if ! "${SCP_PREFIX[@]}" -q "${SCP_OPTS[@]}" "$local_script" "$REMOTE:$remote_script" 1>&2; then
    rm -f "$local_script"
    return 1
  fi
  "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "powershell -NoProfile -ExecutionPolicy Bypass -File \"$remote_script\"" && rc=0 || rc=$?
  "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "cmd /c del /f /q \"$remote_script\"" >/dev/null 2>&1 || true
  rm -f "$local_script"
  return "$rc"
}

remote_scp_to() {
  "${SCP_PREFIX[@]}" -q "${SCP_OPTS[@]}" "$1" "$REMOTE:$2"
}

# ----- Platform-dispatch primitives (windows-remote) -----

DIST_SCRIPT_LOCAL="$ROOT_DIR/ps_scripts/dist/Remove-EdgeExtension.ps1"
DIST_SCRIPT_REMOTE=""

build_dist() {
  echo "--- Building dist script locally (no pwsh needed) ---"
  "$ROOT_DIR/ps_scripts/build.sh" >/dev/null
}

deploy_dist() {
  DIST_SCRIPT_REMOTE="C:\\Users\\${REMOTE_USER}\\edge_rwc_dist_$$_${RANDOM}.ps1"
  remote_scp_to "$DIST_SCRIPT_LOCAL" "$DIST_SCRIPT_REMOTE"
}

cleanup_deployed_script() {
  [[ -n "$DIST_SCRIPT_REMOTE" ]] || return 0
  "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "cmd /c del /f /q \"$DIST_SCRIPT_REMOTE\"" >/dev/null 2>&1 || true
}

# run_dist_script <params-json> <dry_run true|false> -> prints envelope JSON on stdout
run_dist_script() {
  local params_json="$1" dry_run="$2" payload b64
  payload="$(printf '{"params":%s,"dry_run":%s}' "$params_json" "$dry_run")"
  b64="$(printf '%s' "$payload" | base64 | tr -d '\n\r')"
  remote_ps <<PS
\$b64 = '$b64'
& "$DIST_SCRIPT_REMOTE" \$b64
PS
}

# ===== RTR (CrowdStrike Falcon) driver, --platform windows-rtr only =====
#
# Drives the actual production deployment channel a real RTR policy uses -
# not a stand-in for it: uploads the just-built dist file as a real
# put-file, opens a real RTR session against a real, sensor-enrolled
# device, stages the file there, then invokes it there and polls for the
# result. Every OTHER platform-dispatch primitive (registry read/write,
# on-disk fixture seeding, msedge process control, Preferences checks)
# still goes over the plain admin SSH connection unchanged - RTR is only
# the channel used to invoke Remove-EdgeExtension.ps1 itself, exercising
# genuinely different code (a real SYSTEM-context runscript session)
# without needing to reimplement the whole harness through RTR too.
#
# Session + put-file are set up ONCE, lazily, on run_dist_script's first
# call (gated on RTR_SESSION_ID) and reused for every subsequent call in
# this run.
#
# RTR_SESSION_ID/RTR_TOKEN are also persisted to RTR_SESSION_FILE, not just
# held as plain shell variables: confirmed on this real run that every
# scenario body invokes run_dist_script inside a `$(...)` command
# substitution (`env="$(run_dist_script ...)"`), which bash always forks a
# subshell for - a plain variable assigned inside that subshell (by
# rtr_open_session) never propagates back to the parent shell once the
# subshell exits. Without the file, every single call re-did the entire
# mint-token/clear-put-file/upload/open-session/stage sequence from
# scratch - each one still succeeded, but the intended "set up once, reuse
# for the whole run" never actually took effect. `$$` is stable across
# subshells in bash (it's always the top-level shell's PID, not the
# subshell's own), so every subshell in this same run resolves the same
# file path.
RTR_API_BASE="${FALCON_BASE:-https://api.us-2.crowdstrike.com}"
RTR_PUT_NAME="Remove-EdgeExtension-rtr-check.ps1"
RTR_REMOTE_DIR='C:\Windows\Temp\glow_rwc_rtr'
RTR_REMOTE_PATH="$RTR_REMOTE_DIR\\$RTR_PUT_NAME"
RTR_SESSION_FILE="/tmp/edge_rwc_rtr_session_state_$$"
RTR_SESSION_ID=""
RTR_TOKEN=""

# Hydrates RTR_TOKEN/RTR_SESSION_ID from RTR_SESSION_FILE if this
# (sub)shell's own copies are currently empty - see the comment above.
rtr_load_session() {
  if [[ -z "$RTR_SESSION_ID" && -f "$RTR_SESSION_FILE" ]]; then
    RTR_TOKEN="$(sed -n '1p' "$RTR_SESSION_FILE")"
    RTR_SESSION_ID="$(sed -n '2p' "$RTR_SESSION_FILE")"
  fi
}

rtr_save_session() {
  printf '%s\n%s\n' "$RTR_TOKEN" "$RTR_SESSION_ID" > "$RTR_SESSION_FILE"
}

# Mints a bearer token from FALCON_CLIENT_ID/FALCON_CLIENT_SECRET - read
# from the environment only, never a CLI flag (shell history/`ps` exposure
# to other processes on the machine).
#
# FIX (real-run): no `-f` on either curl call in this file anymore. `-f`
# makes curl fail silently on an HTTP error response - exit nonzero AND
# discard the response body entirely - confirmed real via the sibling
# vscode_extension_manager project's own real_world_check script: a real
# session-open failure there showed up as "Error: could not open an RTR
# session against device <AID>: " with NOTHING after the colon, because
# the real Falcon error body (which would have said WHY - a policy issue,
# a transient device-offline state, rate limiting, ...) was silently
# thrown away by curl itself before the script ever saw it. Neither call
# site here checks curl's own exit code anyway (both already check
# whether the field they parsed out of the response is empty), so
# dropping `-f` costs nothing on the success path and means a real
# failure's own response body actually reaches the error message that
# already prints it.
rtr_token() {
  if [[ -z "${FALCON_CLIENT_ID:-}" || -z "${FALCON_CLIENT_SECRET:-}" ]]; then
    echo "Error: --platform windows-rtr requires FALCON_CLIENT_ID and FALCON_CLIENT_SECRET in the environment" >&2
    exit 1
  fi
  local resp
  resp="$(curl -s -X POST "$RTR_API_BASE/oauth2/token" \
    -d "client_id=$FALCON_CLIENT_ID" -d "client_secret=$FALCON_CLIENT_SECRET")"
  RTR_TOKEN="$(printf '%s' "$resp" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("access_token") or "")
except Exception:
    print("")')"
  if [[ -z "$RTR_TOKEN" ]]; then
    echo "Error: could not mint a Falcon API bearer token - check FALCON_CLIENT_ID/FALCON_CLIENT_SECRET. Response: $resp" >&2
    exit 1
  fi
}

# $1 = HTTP method, $2 = path (from the API root), remaining args passed
# straight to curl (headers, -d body, -F form fields, ...). See rtr_token's
# own FIX comment above for why there is deliberately no `-f` here.
rtr_api() {
  local method="$1" path="$2"; shift 2
  curl -s -X "$method" "$RTR_API_BASE$path" -H "Authorization: Bearer $RTR_TOKEN" "$@"
}

# Clears any stale put-file already in the cloud inventory under this same
# name (e.g. left behind by an interrupted earlier run) before uploading a
# fresh one - an upload doesn't overwrite an existing entry with the same
# name, it just adds another one, so a run's own newest build could
# otherwise not be the one that actually gets staged.
rtr_clear_stale_put_file() {
  local ids id
  ids="$(rtr_api GET "/real-time-response/queries/put-files/v1?filter=name:'$RTR_PUT_NAME'" \
    | python3 -c 'import json, sys; print(" ".join(json.load(sys.stdin).get("resources") or []))')"
  for id in $ids; do
    rtr_api DELETE "/real-time-response/entities/put-files/v1?ids=$id" >/dev/null
  done
}

rtr_upload_put_file() {
  rtr_api POST "/real-time-response/entities/put-files/v1" \
    -F "name=$RTR_PUT_NAME" \
    -F "description=edge_extension_remove real-world check" \
    -F "comments_for_audit_log=automated real-world check (windows-rtr)" \
    -F "file=@$DIST_SCRIPT_LOCAL" >/dev/null
}

rtr_open_session() {
  local resp
  resp="$(rtr_api POST "/real-time-response/entities/sessions/v1" \
    -H "Content-Type: application/json" \
    -d "$(python3 -c 'import json, sys; print(json.dumps({"device_id": sys.argv[1], "origin": "adhoc", "queue_offline": False}))' "$DEVICE_AID")")"
  RTR_SESSION_ID="$(printf '%s' "$resp" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin)["resources"][0]["session_id"])
except Exception:
    print("")')"
  if [[ -z "$RTR_SESSION_ID" ]]; then
    echo "Error: could not open an RTR session against device $DEVICE_AID: $resp" >&2
    exit 1
  fi
}

# $1 = base_command (e.g. "cd", "put", "runscript"), $2 = command_string.
# Polls until the cloud_request_id reports complete. Prints the raw JSON of
# the final admin-command GET (the caller pulls stdout/stderr/complete out
# of that itself via rtr_field).
rtr_send() {
  local base_command="$1" command_string="$2" resp crid waited=0 g complete
  resp="$(rtr_api POST "/real-time-response/entities/admin-command/v1" \
    -H "Content-Type: application/json" \
    -d "$(python3 -c 'import json, sys; print(json.dumps({"base_command": sys.argv[1], "command_string": sys.argv[2], "session_id": sys.argv[3], "persist": True}))' "$base_command" "$command_string" "$RTR_SESSION_ID")")"
  crid="$(printf '%s' "$resp" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin)["resources"][0]["cloud_request_id"])
except Exception:
    print("")')"
  if [[ -z "$crid" ]]; then
    echo "Error: RTR command ($base_command) did not return a cloud_request_id: $resp" >&2
    exit 1
  fi
  while true; do
    sleep 3
    waited=$((waited + 3))
    g="$(rtr_api GET "/real-time-response/entities/admin-command/v1?cloud_request_id=$crid&sequence_id=0")"
    complete="$(printf '%s' "$g" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin)["resources"][0].get("complete"))
except Exception:
    print("False")')"
    [[ "$complete" == "True" ]] && break
    # 240s: comfortably longer than any single scenario invocation should
    # ever take - this loop must never give up before RTR's own server-side
    # timeout would, or a slow-but-still-running command gets misreported
    # as our own polling failure instead of RTR's real timeout error.
    if [[ $waited -ge 240 ]]; then
      echo "Error: RTR command ($base_command) did not complete within 240s (cloud_request_id=$crid)" >&2
      exit 1
    fi
  done
  printf '%s' "$g"
}

# $1 = command's JSON response (from rtr_send), $2 = field name
# ("stdout"/"stderr"/"complete").
rtr_field() {
  printf '%s' "$1" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin)["resources"][0].get(sys.argv[1]) or "")
except Exception:
    print("")' "$2"
}

# The windows-rtr override for run_dist_script - same 2-arg contract
# (params-json, dry_run) as the plain windows-remote version above, so
# every scenario body calling run_dist_script works unchanged regardless
# of platform. Lazily does the one-time put-file upload + session open +
# staging on its first call (gated on RTR_SESSION_ID), then on every call
# actually invokes the staged script via `runscript -Raw=` and returns its
# stdout.
rtr_run_dist_script_windows() {
  local params_json="$1" dry_run="$2" payload b64
  payload="$(printf '{"params":%s,"dry_run":%s}' "$params_json" "$dry_run")"
  b64="$(printf '%s' "$payload" | base64 | tr -d '\n\r')"

  rtr_load_session
  if [[ -z "$RTR_SESSION_ID" ]]; then
    echo "==> [windows-rtr] Minting Falcon API token" >&2
    rtr_token
    echo "==> [windows-rtr] Clearing any stale put-file named $RTR_PUT_NAME" >&2
    rtr_clear_stale_put_file
    echo "==> [windows-rtr] Uploading $DIST_SCRIPT_LOCAL as a put-file" >&2
    rtr_upload_put_file
    echo "==> [windows-rtr] Opening an RTR session against device $DEVICE_AID" >&2
    rtr_open_session
    echo "==> [windows-rtr] Staging the script onto the target disk" >&2
    rtr_send "runscript" 'runscript -Raw=```New-Item -ItemType Directory -Force -Path "'"$RTR_REMOTE_DIR"'" | Out-Null```' >/dev/null
    rtr_send "cd" "cd $RTR_REMOTE_DIR" >/dev/null
    # `put` refuses to overwrite an existing file - force a clean slate
    # first, every time, so a leftover from an interrupted earlier run can
    # never get invoked instead of what this run just built.
    rtr_send "runscript" 'runscript -Raw=```Remove-Item -Force -ErrorAction SilentlyContinue -Path "'"$RTR_REMOTE_PATH"'"```' >/dev/null
    local put_resp put_err
    put_resp="$(rtr_send "put" "put \"$RTR_PUT_NAME\"")"
    put_err="$(rtr_field "$put_resp" stderr)"
    [[ -n "$put_err" ]] && echo "  WARNING: [windows-rtr] put reported stderr: $put_err" >&2
    # Check it actually landed before ever invoking it - a silently failed
    # put would otherwise only surface later as a confusing file-not-found.
    local check_resp check_out
    check_resp="$(rtr_send "runscript" 'runscript -Raw=```if (Test-Path "'"$RTR_REMOTE_PATH"'") { "FOUND" } else { "MISSING" }```')"
    check_out="$(rtr_field "$check_resp" stdout | tr -d '[:space:]')"
    if [[ "$check_out" != "FOUND" ]]; then
      echo "Error: [windows-rtr] put didn't stage the file at $RTR_REMOTE_PATH - stop before invoking" >&2
      exit 1
    fi
    rtr_save_session
  fi

  local invoke_cmd resp out err
  invoke_cmd='runscript -Raw=```powershell -NoProfile -ExecutionPolicy Bypass -File "'"$RTR_REMOTE_PATH"'" "'"$b64"'"```'
  resp="$(rtr_send "runscript" "$invoke_cmd")"
  out="$(rtr_field "$resp" stdout)"
  err="$(rtr_field "$resp" stderr)"
  [[ -n "$err" ]] && echo "  WARNING: [windows-rtr] runscript reported stderr: $err" >&2
  printf '%s' "$out" | tr -d '\r'
}

# The windows-rtr override for cleanup_deployed_script - closes the real
# RTR session and clears the put-file from the cloud inventory, so a
# finished run doesn't leave either behind. Guarded (never lets set -e
# propagate a failure here): this runs from inside cleanup_all's EXIT trap,
# where restoring the real registry/filesystem state matters far more than
# tidying up the RTR side.
rtr_cleanup_deployed_script() {
  # This runs from cleanup_all's EXIT trap in the top-level shell, which
  # never itself ran rtr_open_session (every run_dist_script call happened
  # inside a command-substitution subshell) - load the real session/token
  # from RTR_SESSION_FILE rather than trusting this shell's own (always
  # empty) copies.
  rtr_load_session
  if [[ -n "$RTR_SESSION_ID" ]]; then
    rtr_api DELETE "/real-time-response/entities/sessions/v1?session_id=$RTR_SESSION_ID" >/dev/null 2>&1 || true
  fi
  rtr_clear_stale_put_file 2>/dev/null || true
  rm -f "$RTR_SESSION_FILE" 2>/dev/null || true
}

if [[ "$PLATFORM" == "windows-rtr" ]]; then
  # Every harness-side primitive above (registry, fixtures, msedge control,
  # Preferences checks) still goes over plain admin SSH unchanged - only
  # how the deployed script itself gets invoked differs. build_dist stays
  # local-only (no scp to %TEMP% needed): rtr_run_dist_script_windows
  # itself uploads DIST_SCRIPT_LOCAL as a put-file on its own first call.
  build_dist() {
    echo "--- Building dist script locally (no pwsh needed) ---"
    "$ROOT_DIR/ps_scripts/build.sh" >/dev/null
  }
  deploy_dist() { :; }
  # A reused RTR session can still expire mid-run - confirmed real: a long
  # real-world check with real install/wait cycles between calls leaves
  # real multi-minute gaps with zero RTR traffic on that session, and a
  # later call can come back with no cloud_request_id at all (session
  # idle/expired server-side). rtr_send's own `exit 1` only kills the
  # immediately-enclosing subshell (the `$(run_dist_script ...)` at the
  # scenario call site), so a stale session shows up here as an empty
  # response, not a crash - detect that and transparently retry once with
  # a freshly-opened session rather than leaving every remaining scenario
  # in the run failing for a reason that has nothing to do with the
  # script under test.
  run_dist_script() {
    local out
    out="$(rtr_run_dist_script_windows "$1" "$2")"
    if [[ -z "$out" ]]; then
      echo "  [windows-rtr] empty response from a reused session - it may have expired; clearing and retrying once with a fresh session" >&2
      rm -f "$RTR_SESSION_FILE" 2>/dev/null || true
      RTR_SESSION_ID=""
      RTR_TOKEN=""
      out="$(rtr_run_dist_script_windows "$1" "$2")"
    fi
    printf '%s' "$out"
  }
  cleanup_deployed_script() { rtr_cleanup_deployed_script; }
fi

reg_path_exists() {
  remote_ps <<'PS' | tr -d '\r'
Write-Output ([bool](Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'))
PS
}

reg_value() {
  remote_ps <<'PS' | tr -d '\r'
try {
  $v = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name 'ExtensionSettings' -ErrorAction Stop).ExtensionSettings
  Write-Output $v
} catch {
  Write-Output '<<ABSENT>>'
}
PS
}

reg_delete_key_entirely() {
  remote_ps <<'PS' >/dev/null 2>&1 || true
Remove-Item -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Recurse -Force -ErrorAction SilentlyContinue
PS
}

reg_set_value() {
  local json="$1" b64
  b64="$(printf '%s' "$json" | base64 | tr -d '\n\r')"
  remote_ps <<PS >/dev/null
\$json = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64'))
if (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')) {
  New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Force | Out-Null
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name 'ExtensionSettings' -Value \$json -PropertyType String -Force | Out-Null
PS
}

path_exists() {
  local p="$1"
  remote_ps <<PS | tr -d '\r'
Write-Output ([bool](Test-Path -LiteralPath "$p"))
PS
}

msedge_available() {
  remote_ps <<'PS' | tr -d '\r'
$p = "$env:ProgramFiles (x86)\Microsoft\Edge\Application\msedge.exe"
if (-not (Test-Path -LiteralPath $p)) { $p = "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe" }
Write-Output ([bool](Test-Path -LiteralPath $p))
PS
}

launch_edge() {
  # Launches the real msedge.exe in the background so Edge's own policy
  # engine can process ExtensionSettings (for a real force-install) and/or
  # so scenarios 9/10 have a genuine running process to test against.
  #
  # Deliberately NOT Start-Process: confirmed on this real VM that a
  # process started via Start-Process inside an SSH session is tied to
  # that session's Windows Job Object and gets killed the instant the
  # launching SSH connection closes - msedge.exe would vanish within
  # seconds of remote_ps returning, long before it could download
  # anything. Invoke-CimMethod Win32_Process::Create spawns the process
  # via WMI/the CIM service instead, which is not attached to the SSH
  # session's job, so it survives after this remote_ps call returns.
  remote_ps <<'PS' >/dev/null
$p = "$env:ProgramFiles (x86)\Microsoft\Edge\Application\msedge.exe"
if (-not (Test-Path -LiteralPath $p)) { $p = "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe" }
$cmd = "`"$p`" --no-first-run --no-default-browser-check --new-window about:blank"
Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } | Out-Null
PS
  sleep 5
}

msedge_running() {
  remote_ps <<'PS' | tr -d '\r'
Write-Output ([bool](Get-Process -Name msedge -ErrorAction SilentlyContinue))
PS
}

# lock_file_in_extension <user> <profile> <ext_id> - opens a real exclusive
# (FileShare.None) read handle on a real file inside the extension's own
# on-disk folder, simulating "some process still has one of this
# extension's files open" (which is exactly the situation
# close_running_edge is meant to help with when that process is Edge
# itself) - independent of whatever Edge itself happens to be doing, so
# this is deterministic instead of depending on Chromium's own internal
# file-handle behavior. Sets $LOCKED_FILE_PATH (informational) and
# $LOCK_RELEASE_FILE (consumed by release_file_lock).
#
# Same WMI/CIM Win32_Process::Create technique as launch_edge, and for the
# identical reason (see its own comment): a lock-holding process started
# as a normal child of this SSH session would be killed the instant this
# function's remote_ps call returns, before the lock could ever matter to
# the scenario that runs after it.
#
# The holder script is passed via -EncodedCommand (base64 UTF-16LE)
# instead of writing an intermediate .ps1 file to disk: it sidesteps the
# multi-level quoting a written-then-invoked file would need here (this
# function is itself inside a bash heredoc, generating a PowerShell string
# that launches ANOTHER PowerShell process).
LOCKED_FILE_PATH=""
LOCK_RELEASE_FILE=""
lock_file_in_extension() {
  local user="$1" profile="$2" ext_id="$3"
  local ext_dir="C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\$profile\\Extensions\\$ext_id"

  LOCKED_FILE_PATH="$(remote_ps <<PS | tr -d '\r'
\$f = Get-ChildItem -LiteralPath "$ext_dir" -Recurse -File | Select-Object -First 1
if (\$f) { Write-Output \$f.FullName }
PS
)"
  if [[ -z "$LOCKED_FILE_PATH" ]]; then
    echo "Error: no file found under $ext_dir to lock" >&2
    return 1
  fi

  LOCK_RELEASE_FILE="C:\\Users\\${user}\\edge_rwc_lock_release_$$_${RANDOM}.flag"
  local holder_src holder_b64
  holder_src=$(cat <<EOF
\$target = '$LOCKED_FILE_PATH'
\$release = '$LOCK_RELEASE_FILE'
\$fs = [System.IO.File]::Open(\$target, 'Open', 'Read', 'None')
while (-not (Test-Path -LiteralPath \$release)) { Start-Sleep -Milliseconds 200 }
\$fs.Close()
EOF
)
  holder_b64="$(python3 -c "import base64,sys; print(base64.b64encode(sys.argv[1].encode('utf-16-le')).decode())" "$holder_src")"

  remote_ps <<PS >/dev/null
\$cmd = "powershell -NoProfile -EncodedCommand $holder_b64"
Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = \$cmd } | Out-Null
PS
  sleep 2
}

# Signals the detached holder process (from lock_file_in_extension) to
# close its handle and exit, then cleans up the release-flag file. Safe to
# call even if no lock is currently held (e.g. lock_file_in_extension
# itself failed) - it's a no-op in that case.
release_file_lock() {
  [[ -z "$LOCK_RELEASE_FILE" ]] && return 0
  remote_ps <<PS >/dev/null 2>&1 || true
New-Item -ItemType File -Path "$LOCK_RELEASE_FILE" -Force | Out-Null
PS
  sleep 2
  remote_ps <<PS >/dev/null 2>&1 || true
Remove-Item -LiteralPath "$LOCK_RELEASE_FILE" -Force -ErrorAction SilentlyContinue
PS
  LOCK_RELEASE_FILE=""
}

kill_any_msedge() {
  remote_ps <<'PS' >/dev/null 2>&1 || true
Get-Process -Name msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
PS
}

# force_install_policy <ext_id> - writes ExtensionSettings so Edge's own
# policy engine downloads and installs this id from the real Edge Add-ons
# store on next launch/policy refresh. Overwrites the whole value
# (deliberately - the original real value is fully restored at the end via
# restore_registry_state, so scenario-internal overwrites are safe).
force_install_policy() {
  local ext_id="$1"
  reg_set_value "{\"$ext_id\":{\"installation_mode\":\"force_installed\",\"update_url\":\"https://edge.microsoft.com/extensionwebstorebase/v1/crx\"}}"
}

# wait_for_extension_installed <user> <profile> <ext_id> <timeout_sec>
# Polls real disk state for a real, non-empty install (a version
# subdirectory containing manifest.json - not just an empty/partial dir a
# download-in-progress might leave). Returns 0 once found, 1 on timeout.
wait_for_extension_installed() {
  local user="$1" profile="$2" ext_id="$3" timeout="$4" waited=0
  local ext_dir="C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\$profile\\Extensions\\$ext_id"
  while [[ "$waited" -lt "$timeout" ]]; do
    local found
    found="$(remote_ps <<PS | tr -d '\r'
if (Test-Path -LiteralPath "$ext_dir") {
  \$hit = Get-ChildItem -LiteralPath "$ext_dir" -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path -LiteralPath (Join-Path \$_.FullName 'manifest.json') } |
    Select-Object -First 1
  Write-Output ([bool]\$hit)
} else {
  Write-Output 'False'
}
PS
)"
    if [[ "$found" == "True" ]]; then
      return 0
    fi
    sleep 5
    waited=$((waited+5))
    echo "  ...waiting for real install to complete (${waited}s/${timeout}s)"
  done
  return 1
}

REAL_EXT_BACKUP_DIR=""

# backup_real_extension <user> <profile> <ext_id> - copies the real,
# already-downloaded extension folder to a scratch location so later
# scenarios can reseed other profiles from it without re-downloading from
# the store.
backup_real_extension() {
  local user="$1" profile="$2" ext_id="$3"
  REAL_EXT_BACKUP_DIR="C:\\Users\\${user}\\edge_rwc_real_ext_backup_$$_${RANDOM}"
  remote_ps <<PS >/dev/null
Copy-Item -LiteralPath "C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\$profile\\Extensions\\$ext_id" -Destination "$REAL_EXT_BACKUP_DIR" -Recurse -Force
PS
}

# reseed_real_extension <user> <profile> <ext_id> - copies the real backup
# into a profile's Extensions\<id>, as if that profile had genuinely
# downloaded it too.
reseed_real_extension() {
  local user="$1" profile="$2" ext_id="$3"
  remote_ps <<PS >/dev/null
\$destParent = "C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\$profile\\Extensions"
New-Item -ItemType Directory -Path \$destParent -Force | Out-Null
Copy-Item -LiteralPath "$REAL_EXT_BACKUP_DIR" -Destination (Join-Path \$destParent "$ext_id") -Recurse -Force
PS
}

# clear_extension_everywhere <user> <ext_id> - removes any on-disk copy of
# the extension from every profile this suite touches, so each scenario
# starts from a known state.
clear_extension_everywhere() {
  local user="$1" ext_id="$2"
  remote_ps <<PS >/dev/null 2>&1 || true
Remove-Item -LiteralPath "C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\Default\\Extensions\\$ext_id" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath "C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\Profile 1\\Extensions\\$ext_id" -Recurse -Force -ErrorAction SilentlyContinue
PS
}

# edge_extension_active_in_prefs <user> <profile> <ext_id> - "True"/"False":
# does Edge's own real persisted bookkeeping (Secure Preferences, not just
# our on-disk folder check) still consider this extension installed.
#
# Confirmed on this real VM that headless-dumping edge://extensions (Edge's
# own internal WebUI page) to ask this same question is unreliable - it
# intermittently hangs indefinitely on this real box (an internal
# chrome://-scheme page under --headless=new --dump-dom, unlike an ordinary
# https:// page, which rendered fine) - hence reading Edge's own state file
# directly instead.
#
# Checks Secure Preferences' real extensions.settings.<id> entry - NOT a
# raw substring search. Confirmed on this real VM that a raw grep for the
# id across Preferences/Secure Preferences is too blunt: Preferences keeps
# an unrelated component-updater ping-cache entry (cohort/installdate/pv
# tracking) for any id Edge has EVER downloaded, permanently, regardless of
# current install state - and even Secure Preferences' own
# extensions.settings.<id> key is pruned down to an empty stub `{}` rather
# than deleted outright once Edge notices the on-disk folder is gone. Real
# "still considered installed" is: the key exists AND has actual content
# (permissions/state/etc.), not merely that the id string appears
# somewhere in either file.
edge_extension_active_in_prefs() {
  local user="$1" profile="$2" ext_id="$3"
  remote_ps <<PS | tr -d '\r'
\$path = "C:\\Users\\$user\\AppData\\Local\\Microsoft\\Edge\\User Data\\$profile\\Secure Preferences"
if (-not (Test-Path -LiteralPath \$path)) { Write-Output 'False'; exit }
try {
  \$obj = Get-Content -Raw -LiteralPath \$path | ConvertFrom-Json -ErrorAction Stop
} catch {
  Write-Output 'False'; exit
}
\$entry = \$obj.extensions.settings.PSObject.Properties["$ext_id"]
if (-not \$entry) { Write-Output 'False'; exit }
Write-Output ([bool](\$entry.Value.PSObject.Properties.Count -gt 0))
PS
}

# set_forcelist_entry / clear_forcelist_entry - a real
# ExtensionInstallForcelist entry (a separate, legacy list-policy from the
# ExtensionSettings blob our own script manages), used only to prove a
# blocked id actually resists a real, independent install attempt.
# Deliberately uses a single high, deliberately-improbable numbered value
# name ("9001") so it can never collide with a real managed entry already
# on this box - clear_forcelist_entry only ever touches that one name, not
# the whole list, so any pre-existing forcelist entries are left untouched.
set_forcelist_entry() {
  local ext_id="$1"
  remote_ps <<PS >/dev/null
if (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')) {
  New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Force | Out-Null
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name '9001' -Value "$ext_id;https://edge.microsoft.com/extensionwebstorebase/v1/crx" -PropertyType String -Force | Out-Null
PS
}

clear_forcelist_entry() {
  remote_ps <<'PS' >/dev/null 2>&1 || true
Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name '9001' -ErrorAction SilentlyContinue
PS
}

# ----- Self-cleaning setup -----
TEST_USER="$REMOTE_USER"
REAL_EXT_ID="cimighlppcgcoapaliogpjjdehbnofhn"       # uBlock Origin Lite (Microsoft Edge Add-ons store)
OTHER_REAL_EXT_ID="epeadigopeefdedphdmpknbpjjkijlla"  # uBlock Origin Scope - never installed, id only, for scenario 8

ORIG_REG_KEY_EXISTS=""
ORIG_REG_VALUE=""

backup_registry_state() {
  echo "--- Backing up real ExtensionSettings registry state ---"
  ORIG_REG_KEY_EXISTS="$(reg_path_exists)"
  if [[ "$ORIG_REG_KEY_EXISTS" == "True" ]]; then
    ORIG_REG_VALUE="$(reg_value)"
  else
    ORIG_REG_VALUE="<<ABSENT>>"
  fi
  echo "Original: key_exists=$ORIG_REG_KEY_EXISTS value=$ORIG_REG_VALUE"
}

restore_registry_state() {
  echo "--- Restoring real ExtensionSettings registry state ---"
  if [[ "$ORIG_REG_KEY_EXISTS" != "True" ]]; then
    reg_delete_key_entirely || true
    return
  fi
  if [[ "$ORIG_REG_VALUE" == "<<ABSENT>>" ]]; then
    remote_ps <<'PS' >/dev/null 2>&1 || true
Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name 'ExtensionSettings' -ErrorAction SilentlyContinue
PS
  else
    reg_set_value "$ORIG_REG_VALUE" || true
  fi
}

CLEANUP_DONE=0
cleanup_all() {
  [[ "$CLEANUP_DONE" -eq 1 ]] && return
  CLEANUP_DONE=1
  echo
  echo "=== Cleanup ==="
  release_file_lock || true
  kill_any_msedge || true
  clear_forcelist_entry || true
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID" || true
  if [[ -n "$REAL_EXT_BACKUP_DIR" ]]; then
    remote_ps <<PS >/dev/null 2>&1 || true
Remove-Item -LiteralPath "$REAL_EXT_BACKUP_DIR" -Recurse -Force -ErrorAction SilentlyContinue
PS
  fi
  restore_registry_state || true
  cleanup_deployed_script || true
}
trap cleanup_all EXIT

# ----- Assertion helpers -----
PASS_COUNT=0
FAIL_COUNT=0
assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  PASS: $desc"
    PASS_COUNT=$((PASS_COUNT+1))
  else
    echo "  FAIL: $desc (expected [$expected], got [$actual])"
    FAIL_COUNT=$((FAIL_COUNT+1))
  fi
}
json_field() {
  # json_field <json> <field> - naive single-level extraction good enough
  # for this envelope's flat/scalar fields.
  local json="$1" field="$2"
  printf '%s' "$json" | grep -oE "\"$field\":(\"[^\"]*\"|[a-zA-Z0-9_.]+)" | head -1 | sed -E "s/\"$field\"://; s/^\"//; s/\"\$//"
}
json_error_code() {
  # error is a nested {code, message} object - json_field's own
  # single-level extraction can't reach into it.
  printf '%s' "$1" | python3 -c 'import json, sys
try:
    d = json.load(sys.stdin)
    print((d.get("error") or {}).get("code") or "")
except Exception:
    print("")'
}

echo "############################################################"
echo "### Edge extension remover - real-world check ($PLATFORM)"
echo "############################################################"

build_dist
deploy_dist
backup_registry_state
kill_any_msedge
clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"

MSEDGE_AVAILABLE="$(msedge_available)"
echo "msedge.exe present on VM: $MSEDGE_AVAILABLE"
if [[ "$MSEDGE_AVAILABLE" != "True" ]]; then
  echo "FATAL: msedge.exe not found on this VM - cannot test a real install from the Edge Add-ons store." >&2
  exit 1
fi

if should_run_scenario 1; then
  echo; echo "=== Scenario 1: absent everywhere, not yet blocked -> success, changed, registry set ==="
  reg_delete_key_entirely
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "changed true" "true" "$(json_field "$env" changed)"
  assert_eq "registry_action set" "set" "$(json_field "$env" registry_action)"
  assert_eq "removals_found 0" "0" "$(json_field "$env" removals_found)"
fi

if should_run_scenario 2; then
  echo; echo "=== Scenario 2: re-run, already blocked, still absent -> skipped, changed=false ==="
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status skipped" "skipped" "$(json_field "$env" status)"
  assert_eq "changed false" "false" "$(json_field "$env" changed)"
  assert_eq "registry_action noop" "noop" "$(json_field "$env" registry_action)"
fi

echo
echo "############################################################"
echo "### Installing the REAL extension from the Microsoft Edge Add-ons store"
echo "### uBlock Origin Lite ($REAL_EXT_ID)"
echo "############################################################"
reg_delete_key_entirely
force_install_policy "$REAL_EXT_ID"
launch_edge
if ! wait_for_extension_installed "$TEST_USER" "Default" "$REAL_EXT_ID" 150; then
  echo "FATAL: real extension never appeared on disk within 150s - network issue, store issue, or policy not applied. Aborting real-world check." >&2
  exit 1
fi
echo "Real install confirmed on disk."
kill_any_msedge
backup_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
echo "Backed up real extension files to $REAL_EXT_BACKUP_DIR for reuse by later scenarios."

if should_run_scenario 3; then
  echo; echo "=== Scenario 3: the just-installed real extension, present in Default -> removed on disk + registry set ==="
  reg_delete_key_entirely
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "changed true" "true" "$(json_field "$env" changed)"
  assert_eq "removals_found 1" "1" "$(json_field "$env" removals_found)"
  assert_eq "removals_removed 1" "1" "$(json_field "$env" removals_removed)"
  exists_after="$(path_exists "C:\\Users\\$TEST_USER\\AppData\\Local\\Microsoft\\Edge\\User Data\\Default\\Extensions\\$REAL_EXT_ID")"
  assert_eq "real extension folder actually gone" "False" "$exists_after"
fi

if should_run_scenario 12; then
  echo; echo "=== Scenario 12: Edge's own real profile state (Preferences) no longer references the removed extension ==="
  echo "--- (does a second real store install specifically for this scenario - a raw file copy would never"
  echo "     have been registered into Preferences by Edge in the first place, which would make this check meaningless) ---"
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  force_install_policy "$REAL_EXT_ID"
  launch_edge
  if ! wait_for_extension_installed "$TEST_USER" "Default" "$REAL_EXT_ID" 150; then
    echo "  FAIL: second real install for scenario 12 never completed - skipping this scenario's checks"
    FAIL_COUNT=$((FAIL_COUNT+1))
  else
    kill_any_msedge
    before="$(edge_extension_active_in_prefs "$TEST_USER" "Default" "$REAL_EXT_ID")"
    assert_eq "positive control: Edge's own Preferences mention it while installed" "True" "$before"

    reg_delete_key_entirely
    env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
    assert_eq "status success" "success" "$(json_field "$env" status)"
    launch_edge
    sleep 5
    kill_any_msedge
    after="$(edge_extension_active_in_prefs "$TEST_USER" "Default" "$REAL_EXT_ID")"
    assert_eq "Edge's own Preferences no longer mention it after removal + a real relaunch to reconcile" "False" "$after"
  fi
fi

if should_run_scenario 13; then
  echo; echo "=== Scenario 13: blocked policy actually prevents installation, even when something else tries to force it ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  kill_any_msedge
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "registry_action set (now blocked)" "set" "$(json_field "$env" registry_action)"
  # The removal above already left ExtensionSettings blocking $REAL_EXT_ID. Now
  # try to install it anyway via a SEPARATE, real policy mechanism
  # (ExtensionInstallForcelist) - a genuine "try to install it and see it get
  # blocked" test, using the same launch+poll machinery already proven
  # reliable for the real install earlier, rather than trying to scrape a
  # browser-native block toast out of page HTML (it isn't page content at
  # all, so --dump-dom can never see it).
  set_forcelist_entry "$REAL_EXT_ID"
  launch_edge
  if wait_for_extension_installed "$TEST_USER" "Default" "$REAL_EXT_ID" 30; then
    echo "  FAIL: extension got installed despite being blocked - a forcelist entry incorrectly overrode the block"
    FAIL_COUNT=$((FAIL_COUNT+1))
  else
    echo "  PASS: extension did NOT install - blocked policy correctly prevented the forced install attempt"
    PASS_COUNT=$((PASS_COUNT+1))
  fi
  kill_any_msedge
  clear_forcelist_entry
fi

if should_run_scenario 4; then
  echo; echo "=== Scenario 4: real extension present in two profiles for same user -> both removed ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  reseed_real_extension "$TEST_USER" "Profile 1" "$REAL_EXT_ID"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "removals_found 2" "2" "$(json_field "$env" removals_found)"
  assert_eq "removals_removed 2" "2" "$(json_field "$env" removals_removed)"
fi

if should_run_scenario 5; then
  echo; echo "=== Scenario 5: dry_run:true, real extension present -> skipped, nothing touched ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" true)"
  assert_eq "status skipped" "skipped" "$(json_field "$env" status)"
  assert_eq "dry_run true" "true" "$(json_field "$env" dry_run)"
  exists_after="$(path_exists "C:\\Users\\$TEST_USER\\AppData\\Local\\Microsoft\\Edge\\User Data\\Default\\Extensions\\$REAL_EXT_ID")"
  assert_eq "real extension folder still present" "True" "$exists_after"
  key_after="$(reg_path_exists)"
  assert_eq "registry key still absent (never created)" "False" "$key_after"
fi

if should_run_scenario 6; then
  echo; echo "=== Scenario 6: invalid extension_id -> INVALID_PARAMS ==="
  env="$(run_dist_script "{\"extension_id\":\"not-a-valid-id\"}" false)"
  assert_eq "status failure" "failure" "$(json_field "$env" status)"
fi

if should_run_scenario 7; then
  echo; echo "=== Scenario 7: mixed-case extension_id still finds/removes real lowercase folder ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  upper_id="$(echo "$REAL_EXT_ID" | tr '[:lower:]' '[:upper:]')"
  env="$(run_dist_script "{\"extension_id\":\"$upper_id\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "extension_id normalized to lowercase" "$REAL_EXT_ID" "$(json_field "$env" extension_id)"
  assert_eq "removals_removed 1" "1" "$(json_field "$env" removals_removed)"
fi

if should_run_scenario 8; then
  echo; echo "=== Scenario 8: unrelated real extension id already in ExtensionSettings survives our write ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reg_set_value "{\"$OTHER_REAL_EXT_ID\":{\"installation_mode\":\"force_installed\"}}"
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  final_value="$(reg_value)"
  if [[ "$final_value" == *"$OTHER_REAL_EXT_ID"* && "$final_value" == *"force_installed"* ]]; then
    echo "  PASS: unrelated entry preserved"
    PASS_COUNT=$((PASS_COUNT+1))
  else
    echo "  FAIL: unrelated entry NOT preserved (value: $final_value)"
    FAIL_COUNT=$((FAIL_COUNT+1))
  fi
fi

if should_run_scenario 9; then
  echo; echo "=== Scenario 9: close_running_edge=false (default), real Edge running -> left running ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  launch_edge
  running_before="$(msedge_running)"
  assert_eq "Edge really running before" "True" "$running_before"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  running_after="$(msedge_running)"
  assert_eq "Edge still running (not closed)" "True" "$running_after"
  kill_any_msedge
fi

if should_run_scenario 10; then
  echo; echo "=== Scenario 10: close_running_edge=true, real Edge running -> force-closed, then relaunched ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  launch_edge
  running_before="$(msedge_running)"
  assert_eq "Edge really running before" "True" "$running_before"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\",\"close_running_edge\":true}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  assert_eq "edge_relaunched true" "true" "$(json_field "$env" edge_relaunched)"
  sleep 5
  running_after="$(msedge_running)"
  assert_eq "Edge is running again (relaunched)" "True" "$running_after"
  kill_any_msedge
fi

if should_run_scenario 14; then
  echo; echo "=== Scenario 14: a file locked inside the extension folder -> graceful DELETE_FAILED (not a crash), Edge still closed+relaunched, then succeeds once the lock is gone ==="
  # Real Edge, confirmed directly against this real Edge build (see the
  # commit that added this scenario), does NOT hold a lock on its own
  # Extensions\<id>\... code files merely by having the extension
  # installed/enabled, or even by browsing to one of those files via a
  # file:// URL - a full recursive delete of a real extension's folder
  # succeeded while a real Edge instance had that same extension actively
  # loaded. So this scenario locks a file with a separate, deterministic
  # process instead (lock_file_in_extension) rather than depending on
  # Chromium's own file-handle behavior, which doesn't reproduce this on
  # its own. It still runs against a REAL running Edge at the same time,
  # so it genuinely exercises: Edge gets closed before the delete is
  # attempted, the delete still fails gracefully because something ELSE
  # entirely (not Edge) holds the lock, and Edge still gets relaunched
  # despite that failure - then a second run succeeds once the lock is
  # released.
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  reseed_real_extension "$TEST_USER" "Default" "$REAL_EXT_ID"
  launch_edge
  running_before="$(msedge_running)"
  assert_eq "Edge really running before" "True" "$running_before"

  if lock_file_in_extension "$TEST_USER" "Default" "$REAL_EXT_ID"; then
    echo "  Locked: $LOCKED_FILE_PATH"

    env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\",\"close_running_edge\":true}" false)"
    assert_eq "status failure (graceful, not a crash)" "failure" "$(json_field "$env" status)"
    assert_eq "error code DELETE_FAILED" "DELETE_FAILED" "$(json_error_code "$env")"
    assert_eq "registry_action still set" "set" "$(json_field "$env" registry_action)"
    # Regression check for the separate changed-flag fix: the registry
    # write here genuinely succeeded even though the on-disk delete
    # didn't, so changed must still be true.
    assert_eq "changed true (partial change: registry succeeded even though the delete didn't)" "true" "$(json_field "$env" changed)"
    assert_eq "edge_relaunched true (Edge still gets relaunched despite the delete failing)" "true" "$(json_field "$env" edge_relaunched)"
    sleep 5
    edge_relaunched_running="$(msedge_running)"
    assert_eq "Edge is actually running again" "True" "$edge_relaunched_running"
    kill_any_msedge

    release_file_lock
    echo "  Lock released."

    reg_delete_key_entirely
    env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
    assert_eq "status success once the lock is gone" "success" "$(json_field "$env" status)"
    assert_eq "removals_removed 1 once the lock is gone" "1" "$(json_field "$env" removals_removed)"
    exists_after="$(path_exists "C:\\Users\\$TEST_USER\\AppData\\Local\\Microsoft\\Edge\\User Data\\Default\\Extensions\\$REAL_EXT_ID")"
    assert_eq "real extension folder actually gone" "False" "$exists_after"
  else
    echo "  FAIL: could not establish a file lock inside the extension folder - skipping this scenario's checks"
    FAIL_COUNT=$((FAIL_COUNT+1))
  fi
  kill_any_msedge
fi

if should_run_scenario 11; then
  echo; echo "=== Scenario 11: Policies\\Microsoft\\Edge key entirely absent -> created, succeeds ==="
  clear_extension_everywhere "$TEST_USER" "$REAL_EXT_ID"
  reg_delete_key_entirely
  key_before="$(reg_path_exists)"
  assert_eq "key absent before" "False" "$key_before"
  env="$(run_dist_script "{\"extension_id\":\"$REAL_EXT_ID\"}" false)"
  assert_eq "status success" "success" "$(json_field "$env" status)"
  key_after="$(reg_path_exists)"
  assert_eq "key created" "True" "$key_after"
fi

echo
echo "############################################################"
echo "### Results: $PASS_COUNT passed, $FAIL_COUNT failed"
echo "############################################################"
[[ "$FAIL_COUNT" -eq 0 ]]
