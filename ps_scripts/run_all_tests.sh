#!/bin/bash
# Runs the ps_scripts Pester suite either locally or remotely over SSH.
#
# Usage:
#   ps_scripts/run_all_tests.sh --target local
#   ps_scripts/run_all_tests.sh --target windows-remote --host <ip> --user <user> (--key <path> | --password <pw>) [--port <port>]
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TARGET=""
REMOTE_HOST=""
REMOTE_USER=""
REMOTE_KEY="$HOME/.ssh/utm_windows_vm"
REMOTE_PASSWORD=""
REMOTE_PORT="22"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --host) REMOTE_HOST="$2"; shift 2 ;;
    --user) REMOTE_USER="$2"; shift 2 ;;
    --key) REMOTE_KEY="$2"; shift 2 ;;
    --password) REMOTE_PASSWORD="$2"; shift 2 ;;
    --port) REMOTE_PORT="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --target local|windows-remote [--host H --user U (--key K | --password P) --port P]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$TARGET" == "local" ]]; then
  if ! command -v pwsh >/dev/null 2>&1; then
    echo "Error: pwsh not found on PATH. Install PowerShell 7 to run locally." >&2
    exit 1
  fi
  exec pwsh -NoProfile -File "$DIR/run_all_tests.ps1"
fi

if [[ "$TARGET" != "windows-remote" ]]; then
  echo "Error: --target must be 'local' or 'windows-remote'" >&2
  exit 1
fi
if [[ -z "$REMOTE_HOST" || -z "$REMOTE_USER" ]]; then
  echo "Error: --target windows-remote requires --host and --user" >&2
  exit 1
fi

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

# Feed remote PowerShell via a real temp .ps1 + `-File`. Windows
# `powershell/pwsh -Command -` silently truncates multi-line scripts at the
# first multi-line `{` control-flow block when stdin is non-interactive.
_remote_ps_engine() {
  local engine="$1" local_script remote_script rc
  local_script="$(mktemp /tmp/edge_ps_test.XXXXXX)"
  cat >"$local_script"
  remote_script="C:\\Users\\${REMOTE_USER}\\edge_ps_test_$$_${RANDOM}.ps1"
  if ! "${SCP_PREFIX[@]}" -q "${SCP_OPTS[@]}" "$local_script" "$REMOTE:$remote_script" 1>&2; then
    rm -f "$local_script"
    return 1
  fi
  if [[ "$engine" == "powershell" ]]; then
    "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "powershell -NoProfile -ExecutionPolicy Bypass -File \"$remote_script\"" && rc=0 || rc=$?
  else
    "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "pwsh -NoProfile -ExecutionPolicy Bypass -File \"$remote_script\"" && rc=0 || rc=$?
  fi
  "${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "cmd /c del /f /q \"$remote_script\"" >/dev/null 2>&1 || true
  rm -f "$local_script"
  return "$rc"
}
remote_ps() { _remote_ps_engine powershell; }
remote_pwsh() { _remote_ps_engine pwsh; }

echo "=== Resolving remote scratch directory on $REMOTE_HOST ==="
REMOTE_TEMP="$(remote_ps <<'PS' | tr -d '\r'
[System.Environment]::GetEnvironmentVariable('TEMP')
PS
)"
if [[ -z "$REMOTE_TEMP" ]]; then
  echo "Error: could not resolve %TEMP% on $REMOTE_HOST" >&2
  exit 1
fi
REMOTE_DIR="$REMOTE_TEMP\\edge_extension_remove_ps_scripts_test"
echo "Remote scratch dir: $REMOTE_DIR"

cleanup() {
  echo "=== Cleaning up remote scratch directory ==="
  remote_ps <<PS >/dev/null 2>&1 || true
Remove-Item -Recurse -Force "$REMOTE_DIR" -ErrorAction SilentlyContinue
PS
}
trap cleanup EXIT

echo "=== Bootstrapping pwsh on $REMOTE_HOST (idempotent, skips if already present) ==="
_boot_remote="C:\\Users\\${REMOTE_USER}\\edge_bootstrap_$$_${RANDOM}.ps1"
"${SCP_PREFIX[@]}" -q "${SCP_OPTS[@]}" "$DIR/bootstrap_remote_windows.ps1" "$REMOTE:$_boot_remote"
"${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "powershell -NoProfile -ExecutionPolicy Bypass -File \"$_boot_remote\""
"${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "cmd /c del /f /q \"$_boot_remote\"" >/dev/null 2>&1 || true

echo "=== Ensuring Pester 5+ on $REMOTE_HOST (idempotent, skips if already present) ==="
PESTER_PRESENT="$(remote_pwsh <<'PS' | tr -d '\r'
Write-Output ([bool](Get-Module -ListAvailable Pester | Where-Object { $_.Version -ge [Version]"5.0.0" }))
PS
)"
if [[ "$PESTER_PRESENT" == "True" ]]; then
  echo "Pester 5+ already present, skipping."
else
  echo "Installing Pester 5+..."
  remote_pwsh <<'PS'
Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -SkipPublisherCheck -Scope CurrentUser
PS
  echo "Pester 5+ installed."
fi

echo "=== Copying lib/, tests/, run_all_tests.ps1 to $REMOTE_HOST ==="
remote_ps <<PS
New-Item -ItemType Directory -Path "$REMOTE_DIR" -Force | Out-Null
PS
"${SCP_PREFIX[@]}" -r -q "${SCP_OPTS[@]}" "$DIR/lib" "$DIR/tests" "$DIR/run_all_tests.ps1" "$REMOTE:$REMOTE_DIR/"

echo "=== Running Pester suite on $REMOTE_HOST ==="
"${SSH_PREFIX[@]}" "${SSH_OPTS[@]}" "$REMOTE" "pwsh -NoProfile -ExecutionPolicy Bypass -File \"$REMOTE_DIR\\run_all_tests.ps1\""
