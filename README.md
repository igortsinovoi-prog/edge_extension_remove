# edge_extension_remove

Managed-machine automation to remove a Microsoft Edge browser extension from
every local user's every Edge profile, for RTR-style deployment.

**Status: Windows-only so far.** This is being built and tested on Windows
first (a Windows 10 VM specifically); macOS is not implemented yet - see
"What's not built yet" below. Both direct-invocation (`windows-remote`) and
a real CrowdStrike Falcon RTR session (`windows-rtr`) are implemented and
have each run the full scenario suite clean against a real Windows 10 box,
including a real install/removal cycle against a real extension
(uBlock Origin Lite) from the actual Microsoft Edge Add-ons store.

## Design

Two things happen together whenever the target extension isn't already
fully removed/blocked:

1. **Registry policy** (durable): the extension id is written into
   `HKLM\SOFTWARE\Policies\Microsoft\Edge\ExtensionSettings` (a policy JSON
   blob) with `"installation_mode":"blocked"`. This is Edge's own supported
   enterprise-management mechanism - once set, Edge's policy engine refuses
   to (re)install the extension and uninstalls any existing copy on its own
   policy refresh. Other extension ids already present in that same JSON
   blob are read, preserved, and re-written untouched.
2. **Direct on-disk deletion** (immediate): the `Extensions\<id>` folder is
   deleted right now, wherever it's found - enumerated across every real
   local user under `C:\Users` and every Edge profile folder under that
   user's `...\Edge\User Data\` (`Default`, `Profile 1`, `Profile 2`, ...).

`ExtensionSettings` was chosen over the older `ExtensionInstallBlocklist`/
`ExtensionInstallForcelist` list-policies after checking - it's the modern,
more reliable mechanism, and it composes correctly with other policy
entries for unrelated extension ids in a way a caller can't accidentally
clobber.

**Deliberately does not hand-edit any profile's `Preferences`/
`Secure Preferences` JSON.** Chromium tamper-protects parts of those files
with MACs; hand-editing risks a "settings reset" warning or profile
corruption. Instead, this relies on Edge's own extension system reconciling
the stale reference itself, the next time it loads a profile and notices
the id's folder is gone - confirmed for real, not just assumed: after a
real removal + a real Edge relaunch, `Secure Preferences`'
`extensions.settings.<id>` entry is pruned down to an empty `{}` stub
(present but inert), not deleted outright. If you're checking Edge's own
state programmatically, check for an empty/absent entry - a raw substring
search for the id will also match an unrelated, permanent component-updater
cache entry in the separate `Preferences` file that Edge keeps regardless
of current install state.

**Never impersonates a user.** Unlike a macOS build of this tool (which
could use `launchctl asuser`), Windows has no lightweight equivalent -
paths are targeted explicitly (`C:\Users\<user>\...`) while running as
whatever identity launched the script (typically `SYSTEM` under RTR), which
already has filesystem access to every local profile.

**Known, deliberate limitation - flagged, not silently fixed:** by default,
a successful removal never force-closes a running Edge. Killing a user's
browser can lose open tabs or unsaved form data, so that's opt-in only via
`close_running_edge: true` in `params`; even then, this script never
relaunches Edge afterward (unlike an IDE-restart pattern, silently
reopening someone's browser is more surprising than leaving it closed).
Without that flag, an already-open Edge keeps showing the extension in its
UI until the user's next natural browser restart, even though the files and
policy are already gone/set.

### Policy / runner split

- `ps_scripts/lib/Remove-EdgeExtension.Policy.ps1` - pure decision logic,
  no filesystem/registry/process I/O: extension-id validation, profile-name
  validation, `ExtensionSettings` JSON parsing/merging (a plain string
  transform - no registry access lives here), and outcome aggregation.
  Real, dependency-free unit coverage under Pester.
- `ps_scripts/lib/Remove-EdgeExtension.Runner.ps1` - everything that
  actually touches the OS: reading/writing the real registry value,
  enumerating `C:\Users` and each profile's `Extensions\` folder, deleting
  paths, optionally stopping `msedge.exe`, building the RTR JSON envelope,
  file-only diagnostics. Every OS-touching call is a small named function
  (`Get-EdgeRegistryValue`, `Set-EdgeRegistryValue`,
  `Get-EdgeChildDirectoryNames`, `Remove-EdgePath`, `Get-EdgeProcessIds`,
  `Stop-Process`, ...) so tests can mock exactly that seam and never touch
  a real file, a real registry key, or a real process.
- `ps_scripts/build.ps1` / `build.sh` concatenate the two into one
  deployable file, `ps_scripts/dist/Remove-EdgeExtension.ps1`, stamped with
  a "GENERATED - DO NOT EDIT" banner and a real PowerShell comment-based
  help block (so `Get-Help .\Remove-EdgeExtension.ps1 -Full` works on the
  deployed file with no repo checkout needed). `build.sh` exists so the
  Windows deployable can be built from this Mac without `pwsh` installed
  locally - only the remote test VM needs `pwsh` (for Pester), handled by
  `ps_scripts/bootstrap_remote_windows.ps1`.
- The top-level `build.sh` runs `ps_scripts/build.sh`, copies the single
  output file into the committed `dist/windows/`, and (re)generates
  `dist/windows/README.md` - a deploy-facing doc, not a developer doc (see
  that file for the wire contract + a growing "Build log" of real bugs
  found via real-hardware testing).

### Wire contract

Single base64-encoded JSON string as the script's first (and only)
positional CLI argument:

```json
{
  "params": { "extension_id": "aeblfdkhhhdcdjpifhhbdiojplfjncoa", "close_running_edge": false },
  "dry_run": false
}
```

One compact JSON envelope on stdout (stderr is always silent; diagnostics
only, never errors, go to `C:\Windows\Temp\glow\rtr.txt`):

```json
{"os_family":"windows","script_version":1,"status":"success","changed":true,
 "error":null,"dry_run":false,"start_time":"...","end_time":"...",
 "metadata":{"hostname":"...","serial_number":"..."},
 "extension_id":"aeblfdkhhhdcdjpifhhbdiojplfjncoa","registry_action":"set",
 "registry_path":"HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge\\ExtensionSettings",
 "os_major_version":10,"removals_found":1,"removals_removed":1,
 "removals":[{"user":"jdoe","profile":"Default","path":"...","ok":true,"error":null,"reason":null}],
 "edge_processes_closed":[]}
```

`removals[]` (not `targets[]`) - named after what one element is, per this
fleet's own array-naming convention for removal-family scripts (see
`glow-template`'s `docs/reference/uniformity-conventions.md`). Each
element's `error` is a string (or `null`), not a nested object -
structured `{code, message}` classification lives only at the envelope
level. `reason` is set only when the safety guard skipped that one path
(currently just `"failed_safety_guard"`, when a symlink/junction is found
anywhere in the target's ancestor chain) - that's always a skip, never a
hard failure, and never aborts the rest of the run.

`status` is one of:
- `"success"` - something was actually enforced (registry written and/or a
  folder deleted); `changed` says whether real state actually moved.
- `"skipped"` - either `dry_run: true`, or the machine was already fully
  compliant (extension not found anywhere, and already blocked in policy).
- `"failure"` - the registry write or a folder deletion failed; see
  `error.code` (`INVALID_PARAMS`, `POLICY_WRITE_FAILED`, `DELETE_FAILED`,
  `UNHANDLED_ERROR` - the fleet's closed error-code vocabulary, not
  script-local ones) and `error.message`. The envelope-level `error` object
  is `{code, message}` only - no `stderr` key (deprecated fleet-wide); a
  removal record's own failure text lives in that record's own `error`
  field instead, a different field.

A failure envelope carries the exact same field set as a success envelope
(safe defaults for whatever wasn't reached yet), so a caller never has to
special-case its shape.

## Building

```bash
ps_scripts/build.sh          # no pwsh required, works from this Mac
# or, on a box with pwsh:
pwsh -File ps_scripts/build.ps1

./build.sh                   # top-level: builds + collects into dist/windows/
```

## Testing

### Mocked unit suite (Pester 5+, no privileges, no network, no real registry/process touched)

```bash
# Locally, if this machine has pwsh:
ps_scripts/run_all_tests.sh --target local

# Or against a real Windows VM over SSH (bootstraps pwsh + Pester there if missing):
ps_scripts/run_all_tests.sh --target windows-remote --host <ip> --user <admin-user> --key ~/.ssh/utm_windows_vm
ps_scripts/run_all_tests.sh --target windows-remote --host <ip> --user <admin-user> --password <pw>
```

### Real-world end-to-end check (real filesystem, real HKLM registry - self-cleaning)

```bash
./real_world_check_remove_edge_extension.sh --platform windows-remote \
  --host <ip> --user <admin-user> --password <pw> --port <port>

# Real CrowdStrike Falcon RTR session (still needs --host/--user for the
# harness-side setup over plain SSH - RTR is only the channel used to
# invoke the deployed script itself):
./real_world_check_remove_edge_extension.sh --platform windows-rtr \
  --host <ip> --user <admin-user> --password <pw> --port <port> --device-aid <AID>

# Run a subset while iterating:
./real_world_check_remove_edge_extension.sh --platform windows-remote \
  --host <ip> --user <admin-user> --password <pw> --scenario 3 --scenario 5
```

This installs a **real extension from the actual Microsoft Edge Add-ons
store** - uBlock Origin Lite
(`cimighlppcgcoapaliogpjjdehbnofhn`) - once per run, via the same
`ExtensionSettings` force-install mechanism a real deployment would use,
and waits for Edge to genuinely download and install it from Microsoft's
real servers (fails loudly, not silently, if that never completes). That
one real download is then reused via a real on-disk file copy (not a
re-download) to seed the several scenarios that need an "already
installed" precondition, so the suite doesn't hammer the real store
repeatedly. It backs up the real `ExtensionSettings` registry value (and
whether the `Policies\Microsoft\Edge` key existed at all) before touching
anything, and restores that exact original state on every exit path.
Scenario 13 proves the resulting `blocked` policy actually prevents
installation - by trying to force the same id via a second, independent
real policy (`ExtensionInstallForcelist`) and confirming Edge refuses it,
not just that a registry value got set. Full scenario list lives in that
script's header comment.

`--platform windows-rtr` requires `FALCON_CLIENT_ID`/`FALCON_CLIENT_SECRET`
in the environment (or `.env.local`, git-ignored) and a `--device-aid`
(or `WIN_DEVICE_AID` in `.env.local`) for a real, sensor-enrolled device -
this validates the actual production deployment channel (a real `runscript`
session), not a stand-in for it. Every other primitive (registry,
fixture seeding, msedge process control, Preferences checks) still goes
over the plain admin SSH connection unchanged in both platforms - RTR is
only the channel used to invoke `Remove-EdgeExtension.ps1` itself.

### One command for everything

```bash
./setup_mac_test_dependencies.sh    # idempotent: sshpass + a dedicated SSH keypair
./run_all_tests.sh --host <ip> --user <admin-user> --password <pw>
```

Runs, in order: the Windows mocked suite (over `windows-remote`), the
Windows real-world check, and a check that the committed `dist/windows/`
output still matches a fresh build from `lib/` (catches a shipped `dist/`
that's silently drifted because someone rebuilt then edited `lib/` again
without rebuilding+recommitting). Every stage's output is logged under
`test_logs/<timestamp>/` (and `test_logs/latest/`), and one stage failing
doesn't stop the rest from running.

### Test VM

A Windows VM reachable over SSH is the test target - **Windows 10
specifically** (confirmed build 19045), per the current
development/testing plan. There is no stored IP (pass the current one via
`--host` each time, or export it as a shell variable for convenience);
`--port` defaults to 22 (this project's own test VM uses 2222). `--key
~/.ssh/utm_windows_vm` is the default key path if you don't pass
`--password`. It's also enrolled with a CrowdStrike Falcon sensor for
`--platform windows-rtr` testing.

### A real-world testing gotcha worth knowing if you extend this script

Every scenario body in the real-world check calls `run_dist_script` inside
a `$(...)` command substitution (`env="$(run_dist_script ...)"`), which
bash always forks a subshell for. A plain shell variable assigned inside
that subshell never propagates back to the parent once the subshell exits
- confirmed real for the `windows-rtr` platform's session/token state,
which is why it's persisted to a small temp file (`RTR_SESSION_FILE`)
keyed off `$$` (stable across subshells - it's always the top-level
shell's PID) instead of being kept as a plain variable. Any new
platform-dispatch primitive that needs to remember state across multiple
`run_dist_script` calls in the same run should do the same.

## What's not built yet

- **macOS.** No `js_scripts/` directory, no `dist/mac/`, no `mac`/`mac-rtr`
  platform in the real-world check. `real_world_check_remove_edge_extension.sh
  --platform mac` and `build.sh`'s mac step both print an explicit "not yet
  implemented" note rather than silently doing nothing.
