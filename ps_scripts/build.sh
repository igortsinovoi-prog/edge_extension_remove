#!/bin/bash
# Builds ps_scripts/dist/Remove-EdgeExtension.ps1 from
# lib/Remove-EdgeExtension.{Policy,Runner}.ps1 - bash equivalent of
# build.ps1 for machines without pwsh. The comment-based help block below
# must stay byte-for-byte identical to the one build.ps1 generates - diff
# the two outputs after changing either generator.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$DIR/lib"
DIST_DIR="$DIR/dist"
BASE="Remove-EdgeExtension"

POLICY_FILE="$LIB_DIR/$BASE.Policy.ps1"
RUNNER_FILE="$LIB_DIR/$BASE.Runner.ps1"

if [[ ! -f "$POLICY_FILE" ]]; then
  echo "Error: $POLICY_FILE not found" >&2
  exit 1
fi
if [[ ! -f "$RUNNER_FILE" ]]; then
  echo "Error: found $POLICY_FILE but no matching $RUNNER_FILE" >&2
  exit 1
fi

if [[ -e "$DIST_DIR" ]]; then
  rm -rf "$DIST_DIR"
fi
mkdir -p "$DIST_DIR"

OUTPUT="$DIST_DIR/$BASE.ps1"
{
  printf '#Requires -Version 5.1\r\n'
  printf '# GENERATED FILE - DO NOT EDIT.\r\n'
  printf '# Built by ps_scripts/build.sh from:\r\n'
  printf '#   lib/%s.Policy.ps1 (decision logic, unit tested under Pester)\r\n' "$BASE"
  printf '#   lib/%s.Runner.ps1 (OS-interaction glue, tested via mocked Pester tests)\r\n' "$BASE"
  printf '# Edit those source files and re-run ps_scripts/build.sh (or build.ps1), not this file.\r\n'
  printf '\r\n'
  printf '<#\r\n'
  printf '.SYNOPSIS\r\n'
  printf '  Removes a Microsoft Edge browser extension from every local user'"'"'s every\r\n'
  printf '  Edge profile on this machine, and blocks it via Edge policy so it cannot\r\n'
  printf '  silently reinstall.\r\n'
  printf '.DESCRIPTION\r\n'
  printf '  Blocks the extension id via the HKLM ExtensionSettings registry policy\r\n'
  printf '  (installation_mode=blocked) and deletes any on-disk\r\n'
  printf '  Extensions\\<id> folder found under every local user profile'"'"'s Edge\r\n'
  printf '  "User Data" (Default, Profile 1, Profile 2, ...). Never hand-edits a\r\n'
  printf '  profile'"'"'s Preferences/Secure Preferences JSON - Edge'"'"'s own extension\r\n'
  printf '  system prunes the stale reference once it notices the id'"'"'s folder is\r\n'
  printf '  gone. Never force-closes a running Edge unless close_running_edge is\r\n'
  printf '  explicitly set true in the input payload.\r\n'
  printf '.PARAMETER EncodedInput\r\n'
  printf '  A single base64-encoded JSON string, positional ($args[0]):\r\n'
  printf '    { "params": { "extension_id": "<32-char a-p id>",\r\n'
  printf '                   "close_running_edge": false },\r\n'
  printf '      "dry_run": false }\r\n'
  printf '  Emits one compact JSON envelope on stdout. Diagnostics only, never\r\n'
  printf '  errors, go to C:\\Windows\\Temp\\glow\\rtr.txt.\r\n'
  printf '#>\r\n'
  printf '\r\n'
  cat "$POLICY_FILE"
  printf '\r\n'
  cat "$RUNNER_FILE"
} > "$OUTPUT"

echo "Built $OUTPUT"
