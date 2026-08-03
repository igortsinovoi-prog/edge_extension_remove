#!/bin/bash
# Top-level build: runs each platform's own build, then collects just the
# single deployable file per platform into this repo's committed dist/,
# and (re)generates each platform's own dist/<platform>/README.md.
#
# Windows-only for now. macOS is not yet implemented for this project - this
# script prints a clear note and skips it rather than silently doing nothing.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Building Windows deployable (ps_scripts/build.sh, no pwsh required) ==="
"$ROOT_DIR/ps_scripts/build.sh"

mkdir -p "$ROOT_DIR/dist/windows"
cp "$ROOT_DIR/ps_scripts/dist/Remove-EdgeExtension.ps1" "$ROOT_DIR/dist/windows/Remove-EdgeExtension.ps1"
echo "Collected $ROOT_DIR/dist/windows/Remove-EdgeExtension.ps1"

cat > "$ROOT_DIR/dist/windows/README.md" <<'EOF'
# Remove-EdgeExtension.ps1 (Windows)

## Design

Removes a Microsoft Edge browser extension from a managed Windows machine,
enforced two ways at once:

1. **Registry policy** - writes (or updates) an entry for the extension id
   in `HKLM\SOFTWARE\Policies\Microsoft\Edge\ExtensionSettings` with
   `"installation_mode":"blocked"`. This is Edge's own supported management
   mechanism: once set, Edge's policy engine refuses to (re)install the
   extension and uninstalls any existing copy on its own policy refresh.
   Existing entries for *other* extension ids in the same JSON blob are
   left untouched.
2. **Direct deletion** - deletes the on-disk `Extensions\<id>` folder right
   now, for *every* local user's *every* Edge profile (`Default`,
   `Profile 1`, `Profile 2`, ...) where it's found, instead of waiting for
   Edge's own policy refresh or the user's next browser restart.

**Deliberately does not hand-edit `Preferences`/`Secure Preferences`.**
Chromium tamper-protects parts of those files with MACs; instead, Edge's
own extension system reconciles the stale reference itself the next time it
loads a profile and notices the id's folder is gone - confirmed on a real
Windows 10 box: `Secure Preferences`' `extensions.settings.<id>` entry is
pruned down to an empty `{}` stub (not deleted outright) once Edge reloads
the profile after the on-disk folder is gone. The extension is fully
inactive at that point (no permissions/state left), just not a fully
absent key - if you're checking Edge's own state programmatically, check
for an empty/absent entry, not a raw absence of the id string anywhere in
the file (Chromium's own component-updater cache in the separate
`Preferences` file retains an unrelated, permanent ping-history entry for
any id it has ever downloaded, regardless of current install state).

**Never impersonates a user.** Unlike a macOS-based version of this tool
(which could use `launchctl asuser`), Windows has no lightweight equivalent
- this script deletes each discovered path directly as whatever identity
launched it (typically `SYSTEM` under RTR), which already has access to
every local user's profile.

**Known, deliberate limitation:** by default the script never force-closes
a running Edge process, even after a successful removal - killing a user's
browser can lose open tabs or unsaved form data, so that's opt-in only.
Pass `"close_running_edge": true` in `params` to force-close every running
`msedge.exe` after a real (non-dry-run) change; the script never relaunches
Edge afterward.

### Input / output contract

Single base64-encoded JSON string, passed as the script's first (and only)
positional argument:

```json
{
  "params": {
    "extension_id": "aeblfdkhhhdcdjpifhhbdiojplfjncoa",
    "close_running_edge": false
  },
  "dry_run": false
}
```

`extension_id` must be exactly 32 characters from the `a`-`p` alphabet (the
shape Chromium always uses); it is lowercased automatically before use.
`close_running_edge` and `dry_run` both default to `false` if omitted.

Emits one compact JSON envelope on stdout, e.g.:

```json
{"os_family":"windows","script_version":1,"status":"success","changed":true,
 "error":null,"dry_run":false,"start_time":"...","end_time":"...",
 "metadata":{"hostname":"...","serial_number":"..."},
 "extension_id":"aeblfdkhhhdcdjpifhhbdiojplfjncoa","registry_action":"set",
 "registry_path":"HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge\\ExtensionSettings",
 "os_major_version":10,"targets_found":1,"targets_removed":1,
 "targets":[{"user":"jdoe","profile":"Default","path":"...","ok":true,"stderr":""}],
 "edge_processes_closed":[]}
```

`status` is `"success"`, `"skipped"` (dry run, or already fully compliant -
nothing installed anywhere and already blocked), or `"failure"` (registry
write or a folder deletion failed; see `error.code`/`error.stderr`).
Stderr is always silent - every error lives in the envelope. Diagnostics
(not errors) are appended to `C:\Windows\Temp\glow\rtr.txt`.

### Deploy example

```powershell
$json = '{"params":{"extension_id":"aeblfdkhhhdcdjpifhhbdiojplfjncoa"},"dry_run":false}'
$b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
.\Remove-EdgeExtension.ps1 $b64
```

## Build log

- **Confirmed against a real install from the Microsoft Edge Add-ons
  store**, not just a synthetic fixture: force-installed uBlock Origin Lite
  (`cimighlppcgcoapaliogpjjdehbnofhn`) via the same `ExtensionSettings`
  policy mechanism this script itself uses, waited for Edge to actually
  download and install it from Microsoft's real servers, then ran this
  script against it - registry set to `blocked`, on-disk folder deleted,
  confirmed gone. Verified on both the direct-invocation path
  (`--platform windows-remote`) and a real CrowdStrike RTR `runscript`
  session (`--platform windows-rtr`) - both produce identical results.
- **Confirmed the `blocked` policy actually prevents installation**, not
  just that the registry value is set: after this script blocks an id, a
  second, independent real policy (`ExtensionInstallForcelist`) was used to
  try to force-install the same id anyway - Edge's policy engine correctly
  refused, and the extension never appeared on disk.
- **Windows 10, build 19045, confirmed the actual test target** (not 11) -
  `[System.Environment]::OSVersion.Version` reporting matters here since
  `Get-EdgeOSMajorVersion`'s Windows-11-detection check
  (`Major -eq 10 -and Build -ge 22000`) depends on reading the real build
  number, not just the major version, to tell 10 and 11 apart.
- **A process started via `Start-Process` inside an SSH session is killed
  the instant that SSH session closes** - confirmed real and load-bearing
  for any test tooling that launches Edge remotely (not a bug in the
  deployed script itself, which never launches Edge): Windows OpenSSH ties
  spawned child processes to a Job Object scoped to that SSH session, and
  closing the connection tears the whole job down. `Invoke-CimMethod
  -ClassName Win32_Process -MethodName Create` spawns via the CIM/WMI
  service instead, which isn't attached to that job, so the process
  survives past the launching SSH call returning - this is what the
  real-world check's own `launch_edge` helper uses.
- **A real RTR session can expire mid-run** - not a bug in this script
  (which never opens an RTR session itself), but load-bearing for the
  `windows-rtr` real-world check: a long run with real install/wait cycles
  between scenarios leaves real multi-minute gaps with no RTR traffic, and
  a later call against the same reused session can come back empty
  (expired). The check now detects that and transparently reopens a fresh
  session + retries once, confirmed to actually recover mid-run rather
  than failing every remaining scenario.
EOF
echo "Wrote $ROOT_DIR/dist/windows/README.md"

echo
echo "=== macOS ==="
echo "Not yet implemented for this project - no js_scripts/ or dist/mac/ yet. Skipping."
