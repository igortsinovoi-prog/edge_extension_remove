#Requires -Version 5.1
# GENERATED FILE - DO NOT EDIT.
# Built by ps_scripts/build.sh from:
#   lib/Remove-EdgeExtension.Policy.ps1 (decision logic, unit tested under Pester)
#   lib/Remove-EdgeExtension.Runner.ps1 (OS-interaction glue, tested via mocked Pester tests)
# Edit those source files and re-run ps_scripts/build.sh (or build.ps1), not this file.

<#
.SYNOPSIS
  Removes a Microsoft Edge browser extension from every local user's every
  Edge profile on this machine, and blocks it via Edge policy so it cannot
  silently reinstall.
.DESCRIPTION
  Blocks the extension id via the HKLM ExtensionSettings registry policy
  (installation_mode=blocked) and deletes any on-disk
  Extensions\<id> folder found under every local user profile's Edge
  "User Data" (Default, Profile 1, Profile 2, ...). Never hand-edits a
  profile's Preferences/Secure Preferences JSON - Edge's own extension
  system prunes the stale reference once it notices the id's folder is
  gone. Never force-closes a running Edge unless close_running_edge is
  explicitly set true in the input payload.
.PARAMETER EncodedInput
  A single base64-encoded JSON string, positional ($args[0]):
    { "params": { "extension_id": "<32-char a-p id>",
                   "close_running_edge": false },
      "dry_run": false }
  Emits one compact JSON envelope on stdout. Diagnostics only, never
  errors, go to C:\Windows\Temp\glow\rtr.txt.
#>

# =====================================================================
# Edge extension-removal decision logic (pure, no filesystem/registry/
# process I/O).
#
# Dot-sourced standalone under Pester (see
# ps_scripts/tests/Remove-EdgeExtension.Policy.Tests.ps1) AND concatenated
# into the deployed single-file script dist/Remove-EdgeExtension.ps1 via
# ps_scripts/build.ps1 / build.sh.
# =====================================================================

# glow-template docs/reference/ps-action-script-standards.md's mandatory
# strict-mode header - placed here (not Runner.ps1) since this file is
# concatenated first into the deployed script and is also dot-sourced
# standalone under Pester, so both need it exactly once, at the very top,
# before anything else runs. StrictMode turns silent $null-miscomputation
# bugs (undeclared variable reads, missing-property access) into loud
# PropertyNotFoundException/RuntimeException instead - see the array-
# unrolling gotcha this exact class of bug can mask. ErrorActionPreference
# = Stop is what makes a non-terminating cmdlet error actually throw into
# the single top-level try/catch in Invoke-RemoveEdgeExtension, rather than
# silently continuing past a failed step. Warning/ProgressPreference
# silenced so neither leaks into RTR's stdout capture.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$WarningPreference     = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'

# Chromium/Edge extension ids: exactly 32 characters from the a-p alphabet
# (base16 digits mapped to letters). The on-disk Extensions\<id> folder name
# IS the id - no separate manifest id to reconcile, unlike JetBrains plugins.
$Script:EdgeExtensionIdRegex = [regex]'^[a-p]{32}$'

function Test-EdgeExtensionId {
  param($ExtensionId)
  if ($ExtensionId -isnot [string]) { return $false }
  return $Script:EdgeExtensionIdRegex.IsMatch($ExtensionId)
}

# Lowercases a caller-supplied extension id for validation/matching -
# Chromium always writes these lowercase on disk, but callers may pass
# mixed case by mistake.
function ConvertTo-EdgeExtensionIdNormalized {
  param($ExtensionId)
  if ($ExtensionId -isnot [string]) { return '' }
  return $ExtensionId.ToLowerInvariant()
}

# Real user profile directories under C:\Users to consider - excludes
# Windows' own template/system pseudo-profiles, which are never a real
# person's Edge data.
$Script:EdgeReservedProfileNames = @('Default', 'Default User', 'Public', 'All Users', 'WDAGUtilityAccount')

function Test-EdgeRealUserProfileName {
  param([string]$Name)
  if (-not $Name) { return $false }
  if ($Name.StartsWith('.')) { return $false }
  foreach ($reserved in $Script:EdgeReservedProfileNames) {
    if ($Name -ieq $reserved) { return $false }
  }
  return $true
}

# Edge (Chromium) profile-folder shape within "User Data": Default, or
# "Profile 1" / "Profile 2" / ... Anything else (Local State, Crash Reports,
# etc.) is not a profile.
$Script:EdgeProfileFolderRegex = [regex]'^(Default|Profile \d+)$'

function Test-EdgeProfileFolderName {
  param($Name)
  if ($Name -isnot [string]) { return $false }
  return $Script:EdgeProfileFolderRegex.IsMatch($Name)
}

# Decides whether the machine-wide ExtensionSettings registry policy needs
# to be written, given the installation_mode currently configured for this
# extension id ($null if no entry exists yet, or the entry lacks the field).
function Get-EdgeRegistryAction {
  param($CurrentMode)
  if ($CurrentMode -eq 'blocked') { return 'noop' }
  return 'set'
}

# Reads the installation_mode configured for ExtensionId out of a raw
# ExtensionSettings JSON string (as stored in the registry). Returns $null
# for missing/unparseable JSON, a missing entry, or an entry without an
# installation_mode field - never throws.
function Get-EdgeExtensionSettingsMode {
  param([string]$Json, [string]$ExtensionId)
  if (-not $Json) { return $null }
  $obj = $null
  try { $obj = $Json | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
  if ($null -eq $obj) { return $null }
  $prop = $obj.PSObject.Properties[$ExtensionId]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $null }
  $modeProp = $prop.Value.PSObject.Properties['installation_mode']
  if ($null -eq $modeProp) { return $null }
  return [string]$modeProp.Value
}

# Returns a new compact ExtensionSettings JSON string with ExtensionId's
# entry set to {"installation_mode":"blocked"}, preserving every other
# entry untouched. Tolerant of missing/malformed input JSON (starts fresh
# rather than throwing) - written without -AsHashtable (unavailable on
# Windows PowerShell 5.1, the real RTR runtime).
function Set-EdgeExtensionSettingsBlocked {
  param([string]$Json, [string]$ExtensionId)
  $obj = $null
  if ($Json) {
    try { $obj = $Json | ConvertFrom-Json -ErrorAction Stop } catch { $obj = $null }
  }
  if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) {
    $obj = New-Object System.Management.Automation.PSObject
  }
  $entry = [PSCustomObject]@{ installation_mode = 'blocked' }
  $existing = $obj.PSObject.Properties[$ExtensionId]
  if ($existing) {
    $existing.Value = $entry
  } else {
    $obj | Add-Member -NotePropertyName $ExtensionId -NotePropertyValue $entry
  }
  return ($obj | ConvertTo-Json -Compress -Depth 12)
}

# Aggregates the registry-policy result and every discovered on-disk
# removal target's result into one outcome, mirroring the
# status/changed/error shape used by the other removal scripts in this
# family.
#
#   RegistryAction : 'noop' | 'set' (from Get-EdgeRegistryAction)
#   RegistryResult : $null, or @{ Attempted; Ok; Stderr } (only set when
#                    RegistryAction -eq 'set')
#   TargetResults  : array of @{ Attempted; Ok; Stderr; PathExistsAfter },
#                    one per extension_id folder actually found on disk -
#                    profiles where it was absent are never included here.
#                    A target skipped by the safety guard (Reason =
#                    'failed_safety_guard') has Attempted=$false and is
#                    never counted as a failure here - per the fleet's own
#                    "guard failure -> skipped, never abort the run" rule.
#   DryRun         : bool
#
# Error code: the registry write and the on-disk deletions are two
# genuinely distinct failure classes with two distinct registered codes
# (glow-template docs/reference/uniformity-conventions.md's closed
# error.code vocabulary) - POLICY_WRITE_FAILED vs DELETE_FAILED - rather
# than one script-local catch-all. Registry is written first in the
# actual execution order, so a registry failure takes priority (matches
# the fleet's "top-level code = the FIRST failing thing's own
# classification" rule) over a same-run on-disk failure.
#
# `changed` is independent of `status`: the runner always attempts BOTH
# the registry write and every on-disk deletion regardless of whether the
# other one failed, so a "failure" run can still have made a real,
# durable change (registry blocked but one profile's folder delete was
# locked, or vice versa) - a caller who only checks `status` and skips a
# `changed:true` failure would miss that the machine's state already
# moved. `changed` is computed once, up front, and reused by every
# returned status (failure included) rather than being hardcoded false
# on the failure paths.
function Get-EdgeRunOutcome {
  param($RegistryAction, $RegistryResult, [array]$TargetResults, [bool]$DryRun)

  $registryFailed = [bool]($RegistryAction -eq 'set' -and $RegistryResult -and $RegistryResult.Attempted -and -not $RegistryResult.Ok)
  $failedTargets = @($TargetResults | Where-Object { $_.Attempted -and -not $_.Ok })

  $registryChanged = [bool]($RegistryAction -eq 'set' -and $RegistryResult -and $RegistryResult.Attempted -and $RegistryResult.Ok)
  $anyTargetChanged = $false
  foreach ($t in $TargetResults) {
    if ($t.Attempted -and $t.Ok -and -not $t.PathExistsAfter) { $anyTargetChanged = $true }
  }
  $changed = [bool]($registryChanged -or $anyTargetChanged)

  if ($registryFailed) {
    $msg = 'failed to write ExtensionSettings registry policy'
    if ($RegistryResult.Stderr) { $msg = "${msg}: $($RegistryResult.Stderr)" }
    return [PSCustomObject]@{
      Status  = 'failure'
      Changed = $changed
      Error   = [PSCustomObject]@{ Code = 'POLICY_WRITE_FAILED'; Message = $msg }
    }
  }
  if ($failedTargets.Count -gt 0) {
    # First failing target's own text, not an aggregate blob of every
    # failure - matches the fleet's own row-failure propagation rule.
    $first = $failedTargets[0]
    $msg = 'failed to delete one or more Extensions folders'
    if ($first.Stderr) { $msg = "${msg}: $($first.Stderr)" }
    return [PSCustomObject]@{
      Status  = 'failure'
      Changed = $changed
      Error   = [PSCustomObject]@{ Code = 'DELETE_FAILED'; Message = $msg }
    }
  }

  if ($DryRun) {
    return [PSCustomObject]@{ Status = 'skipped'; Changed = $false; Error = $null }
  }

  if (-not $changed -and $RegistryAction -eq 'noop' -and $TargetResults.Count -eq 0) {
    return [PSCustomObject]@{ Status = 'skipped'; Changed = $false; Error = $null }
  }

  return [PSCustomObject]@{ Status = 'success'; Changed = $changed; Error = $null }
}

# =====================================================================
# Glow Action Script - Remove Edge Extension (Windows, PowerShell) - runner
# half.
#
# OS-interaction glue only: RTR contract, registry read/write, per-profile
# discovery, on-disk deletion, optional Edge process close. Decisions live
# in Remove-EdgeExtension.Policy.ps1 (concatenated first by
# ps_scripts/build.ps1 into dist/Remove-EdgeExtension.ps1).
#
# Removal is enforced two ways, per design decision:
#   1. Registry policy: HKLM\SOFTWARE\Policies\Microsoft\Edge\ExtensionSettings
#      gets (or already has) an entry for this id with
#      "installation_mode":"blocked" - Edge's own policy engine then refuses
#      to (re)install it and uninstalls any existing copy on its own policy
#      refresh. This is the durable, supported mechanism and survives a
#      reinstall attempt.
#   2. Direct deletion: the on-disk Extensions\<id> folder is deleted right
#      now, in every discovered local user's every Edge profile
#      (Default, "Profile 1", "Profile 2", ...), for immediate effect
#      instead of waiting on Edge's own policy refresh/restart.
#
# Deliberately does NOT hand-edit each profile's Preferences/Secure
# Preferences JSON: Chromium tamper-protects parts of that file with MACs,
# and Edge's own extension system already prunes a stale reference once it
# notices the id's folder is gone at next load - so we let Edge reconcile
# its own prefs rather than risk corrupting a MAC-protected file ourselves.
#
# Never impersonates a user (no Windows equivalent of macOS's launchctl
# asuser) - deletes each discovered path directly as the running identity
# (typically SYSTEM under RTR), which already has access to every local
# profile.
#
# RTR contract:
#   - Input  : single base64-encoded JSON as the script's first arg.
#              params: { extension_id, close_running_edge (optional, default
#              false) }
#   - Output : one compact JSON object on stdout.
#   - Stderr : SILENT. Errors live in the JSON envelope.
#   - Diag   : file-only at C:\Windows\Temp\glow\rtr.txt.
#
# Local testing (no args uses safe defaults: dry_run=true):
#   $json = '{"params":{"extension_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"dry_run":true}'
#   $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
#   .\dist\Remove-EdgeExtension.ps1 $b64
# =====================================================================

# ===== Section 0: Constants =====

$Script:ScriptVersion    = 1
$Script:OsFamily         = 'windows'
$Script:DiagFile         = 'C:\Windows\Temp\glow\rtr.txt'
$Script:RegistryPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$Script:RegistryValueName  = 'ExtensionSettings'

# ===== Section 1: Small Helpers =====

function Get-EdgeNowIso {
  return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Write-EdgeDiag {
  param([string]$Message)
  try {
    $dir = Split-Path -Path $Script:DiagFile -Parent
    if (-not (Test-Path -LiteralPath $dir)) {
      New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $line = "[$(Get-EdgeNowIso)] $Message`r`n"
    Add-Content -LiteralPath $Script:DiagFile -Value $line -Encoding utf8 -ErrorAction Stop
  } catch {}
}

function Get-EdgeSerialNumber {
  try {
    $sn = (Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop).SerialNumber
    if ($sn) { return $sn }
  } catch {}
  return ''
}

function Get-EdgeOSMajorVersion {
  try {
    $v = [System.Environment]::OSVersion.Version
    if ($v.Major -eq 10 -and $v.Build -ge 22000) { return 11 }
    if ($v.Major -gt 0) { return $v.Major }
  } catch {}
  Write-EdgeDiag 'WARN: could not determine Windows version'
  return 0
}

# ===== Section 2: Filesystem Helpers (mockable seams) =====

function Test-EdgePathExists {
  param([string]$Path)
  if (-not $Path) { return $false }
  return Test-Path -LiteralPath $Path
}

function Test-EdgeDirectoryExists {
  param([string]$Path)
  if (-not $Path) { return $false }
  return Test-Path -LiteralPath $Path -PathType Container
}

function Get-EdgeChildDirectoryNames {
  param([string]$Path)
  if (-not (Test-EdgeDirectoryExists $Path)) { return @() }
  return @(
    Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction SilentlyContinue |
      ForEach-Object { $_.Name }
  )
}

function Remove-EdgePath {
  param([string]$Path)
  if (-not (Test-EdgePathExists $Path)) { return $true }
  try {
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    return $true
  } catch {
    return $false
  }
}

# Generic safe-path guard (glow-template docs/reference/shared-helpers-win.md
# #3, "the fleet's most security-critical helper - every path a script
# will read, write, or delete must pass through this before the
# operation"). extension_id itself can't carry traversal chars (locked to
# the a-p regex, Test-EdgeExtensionId), and user/profile names come from
# real directory enumeration rather than caller input - but a reparse
# point anywhere in the ancestor chain (a symlinked/junction profile
# root, a redirected "Extensions" folder, ...) could still make
# Remove-Item -Recurse -Force delete something outside the real intended
# scope. Checked once per discovered target, right before deletion.
function Test-EdgeReparsePointAncestor {
  param([string]$Path)
  if (-not $Path) { return $false }
  $norm = $Path.TrimEnd('\')
  if ($norm.Length -lt 2 -or $norm[1] -ne ':') { return $false }
  $current = $norm.Substring(0, 2) + '\'
  $rest = if ($norm.Length -gt 3) { $norm.Substring(3) } else { '' }
  $segments = $rest.Split('\') | Where-Object { $_ }
  foreach ($segment in $segments) {
    $current = Join-Path $current $segment
    if (Test-EdgePathExists $current) {
      try {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
        if ($item.LinkType) { return $true }
      } catch {
        # Can't inspect it - fail closed, same as a confirmed reparse point.
        return $true
      }
    }
  }
  return $false
}

# ===== Section 3: Registry Helpers (mockable seams) =====

function Get-EdgeRegistryValue {
  try {
    $item = Get-ItemProperty -Path $Script:RegistryPolicyPath -Name $Script:RegistryValueName -ErrorAction Stop
    return [string]$item.$($Script:RegistryValueName)
  } catch {
    return $null
  }
}

function Set-EdgeRegistryValue {
  param([string]$Json)
  try {
    if (-not (Test-Path -LiteralPath $Script:RegistryPolicyPath)) {
      New-Item -Path $Script:RegistryPolicyPath -Force -ErrorAction Stop | Out-Null
    }
    New-ItemProperty -Path $Script:RegistryPolicyPath -Name $Script:RegistryValueName `
      -Value $Json -PropertyType String -Force -ErrorAction Stop | Out-Null
    return $true
  } catch {
    return $false
  }
}

# ===== Section 4: Discover install locations across all local profiles =====

function Get-EdgeUserDataDir {
  param([string]$User)
  return "C:\Users\$User\AppData\Local\Microsoft\Edge\User Data"
}

# Test-Path/Test-EdgeDirectoryExists both return $false for BOTH
# "genuinely absent" and "exists but access denied"
# (glow-template docs/reference/rtr-capabilities-and-limits.md rule 3) -
# collapsing those in Find-EdgeExtensionTargets below would mean a
# permission-denied profile directory looks identical to "this user has
# no Edge profile at all," so a genuinely-installed extension sitting
# behind it could be silently skipped and reported as fully
# removed/never-existed. Mirrors vscode_extension_manager's own
# Test-VSCodePathAccess shape (Exists/AccessDenied), not a fleet-wide
# shared function per se (docs/reference/shared-helpers-win.md's own
# "copy-paste, not import" rule), but the same job.
function Test-EdgeDirectoryAccessible {
  param([string]$Path)
  try {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    return [PSCustomObject]@{ Exists = [bool]$item.PSIsContainer; AccessDenied = $false }
  } catch [System.UnauthorizedAccessException] {
    return [PSCustomObject]@{ Exists = $false; AccessDenied = $true }
  } catch {
    return [PSCustomObject]@{ Exists = $false; AccessDenied = $false }
  }
}

# User enumeration is a plain Get-ChildItem -Directory scan of C:\Users
# (Test-EdgeRealUserProfileName filters reserved/dot-prefixed names),
# deliberately simpler than the fleet's own Win32_UserProfile canon
# (glow-template docs/reference/shared-helpers-win.md #9) - that helper's
# own hard-won gotcha (a $env:USERPROFILE fallback silently resolving to
# SYSTEM's own machine profile under real RTR) does not apply here: this
# function has no single-profile fallback path at all, it always sweeps
# every real C:\Users entry uniformly, every run. A stale leftover folder
# from a since-deleted profile would cost one wasted (and harmless) scan
# of a folder that will not have the extension, not a wrong result.
#
# Returns { Targets; AccessDeniedPaths }. Targets: one entry per local-user
# + Edge-profile combination where Extensions\<ExtensionId> actually
# exists on disk - profiles/users where it's genuinely absent are never
# included, see Get-EdgeRunOutcome's TargetResults contract.
# AccessDeniedPaths: every path this run could not even confirm
# absent-vs-present for (permission denied) - reported in the envelope
# distinct from "not found" rather than silently folded into it.
function Find-EdgeExtensionTargets {
  param([string]$ExtensionId)
  $results = @()
  $accessDenied = @()
  $userNames = @(Get-EdgeChildDirectoryNames 'C:\Users')
  foreach ($user in $userNames) {
    if (-not (Test-EdgeRealUserProfileName $user)) { continue }
    $userDataDir = Get-EdgeUserDataDir $user
    $userDataAccess = Test-EdgeDirectoryAccessible $userDataDir
    if ($userDataAccess.AccessDenied) {
      Write-EdgeDiag "WARN: access denied checking ${userDataDir} - cannot confirm whether $user has this extension installed"
      $accessDenied += $userDataDir
      continue
    }
    if (-not $userDataAccess.Exists) { continue }
    $profileNames = @(Get-EdgeChildDirectoryNames $userDataDir)
    foreach ($profileName in $profileNames) {
      if (-not (Test-EdgeProfileFolderName $profileName)) { continue }
      $extPath = Join-Path (Join-Path $userDataDir $profileName) "Extensions\$ExtensionId"
      $extAccess = Test-EdgeDirectoryAccessible $extPath
      if ($extAccess.AccessDenied) {
        Write-EdgeDiag "WARN: access denied checking ${extPath} - cannot confirm whether it holds the extension"
        $accessDenied += $extPath
        continue
      }
      if ($extAccess.Exists) {
        $results += [PSCustomObject]@{ User = $user; ProfileName = $profileName; ExtensionPath = $extPath }
      }
    }
  }
  return [PSCustomObject]@{ Targets = $results; AccessDeniedPaths = $accessDenied }
}

# ===== Section 5: Optional - close running Edge so the removal is visible
# immediately, instead of waiting for the user's next natural browser
# restart, AND so a running Edge can't hold its own extension files open
# and make Remove-Item fail. Off by default (close_running_edge=false):
# forcibly killing a user's browser can lose open tabs/unsaved form data,
# so this is opt-in, never automatic. Closed BEFORE the on-disk delete
# loop runs (not after), and relaunched afterward regardless of whether
# the delete itself succeeded - see Invoke-RemoveEdgeExtension and
# Invoke-EdgeRelaunch below.
#
# Real-world caveat: under an actual RTR run this script executes as
# SYSTEM (see this file's own header, "Never impersonates a user"), and a
# process SYSTEM starts lands in Session 0 - invisible to any
# interactively logged-on user. So the relaunch step cannot visibly "give
# the user their browser back" in that context; it only does so when this
# script is itself already running in the interactive user's own session
# (e.g. this repo's own SSH-based real-world test harness). This is a
# real, currently-unsolved limitation, not a bug - solving it for real
# RTR would require the same per-user impersonation this file already
# deliberately avoids doing for file deletion.
function Get-EdgeProcessIds {
  try {
    return @(
      Get-CimInstance -ClassName Win32_Process -Filter "Name = 'msedge.exe'" -ErrorAction Stop |
        ForEach-Object { $_.ProcessId }
    )
  } catch {
    return @()
  }
}

# Captured as its own function (rather than folding ExecutablePath into
# Get-EdgeProcessIds's own return shape) so every existing caller/test of
# Get-EdgeProcessIds keeps its current plain-pid-array contract unchanged.
# Used only to know what to relaunch after Stop-EdgeProcesses closes
# whatever this returned - called BEFORE closing, since after closing
# there is no running msedge.exe left to query the path from.
function Get-EdgeProcessExecutablePaths {
  try {
    return @(
      Get-CimInstance -ClassName Win32_Process -Filter "Name = 'msedge.exe'" -ErrorAction Stop |
        ForEach-Object { $_.ExecutablePath } |
        Where-Object { $_ } |
        Select-Object -Unique
    )
  } catch {
    return @()
  }
}

# Wrapped as its own function (not Get-Process + .CloseMainWindow()
# inlined at the call site) so it's mockable as a single unit in tests -
# a real Process object's own CloseMainWindow() is a .NET object method,
# not a PowerShell command, so Pester's Mock can't intercept it directly.
function Invoke-EdgeCloseMainWindow {
  param([int]$ProcessId)
  try {
    $proc = Get-Process -Id $ProcessId -ErrorAction Stop
    if ($proc.MainWindowHandle -ne 0) { [void]$proc.CloseMainWindow() }
  } catch {}
}

# Graceful-then-force kill ladder (glow-template docs/reference/
# shared-helpers-win.md #2's canonical Stop-Browser pattern):
# CloseMainWindow() (WM_CLOSE - lets Edge save session/tabs) first, wait,
# THEN Stop-Process -Force on whatever survives - reduces exactly the
# "lose open tabs/unsaved form data" risk this whole feature is opt-in
# because of (see this file's own header) instead of going straight to a
# force-kill. Helper/renderer/GPU child processes don't own a visible
# main window, so they never respond to the graceful step and are always
# swept by the force pass - expected, not a bug.
function Stop-EdgeProcesses {
  $pids = @(Get-EdgeProcessIds)
  if ($pids.Count -eq 0) { return @() }

  foreach ($processId in $pids) {
    Invoke-EdgeCloseMainWindow $processId
  }
  $waited = 0
  # @() wraps the WHOLE pipeline result, not just Get-EdgeProcessIds's own
  # call - Where-Object filtering down to exactly 0 or 1 matches collapses
  # its own output to $null/a bare scalar regardless of what fed into it,
  # and a bare scalar has no .Count at all under Set-StrictMode (confirmed
  # real: this exact line threw PropertyNotFoundException against a real
  # single-remaining-process case once StrictMode was turned on).
  while (@(@(Get-EdgeProcessIds) | Where-Object { $pids -contains $_ }).Count -gt 0 -and $waited -lt 5) {
    Start-Sleep -Seconds 1
    $waited++
  }

  $stillRunning = @(@(Get-EdgeProcessIds) | Where-Object { $pids -contains $_ })
  $stopped = @()
  foreach ($processId in $pids) {
    if ($stillRunning -contains $processId) {
      try {
        Stop-Process -Id $processId -Force -ErrorAction Stop
      } catch {
        Write-EdgeDiag "WARN: failed to stop msedge.exe pid ${processId}: $_"
        continue
      }
    }
    $stopped += $processId
  }
  return $stopped
}

# Best-effort relaunch of whatever Edge binaries Get-EdgeProcessExecutablePaths
# found running right before Stop-EdgeProcesses closed them. Called from
# BOTH Invoke-RemoveEdgeExtension's normal return path and its outer catch
# block, so a mid-run exception (e.g. mid-way through the delete loop)
# still gets a relaunch attempt instead of silently leaving Edge closed
# with nothing ever trying to reopen it. Deliberately unconditional on
# whether the deletion itself succeeded - see Section 5's own comment for
# why. Never throws; a failed relaunch is logged and just means Edge
# stays closed.
#
# WMI/CIM Win32_Process::Create, not Start-Process: a process started via
# Start-Process is a child of THIS script's own process and inherits
# whatever job object/session ties that process to (an RTR runscript
# session, this repo's own SSH-based real-world test harness, ...) - it
# gets killed the instant that invoking session ends, possibly before a
# human ever sees it. Confirmed for real via this repo's own
# real_world_check_remove_edge_extension.sh: its launch_edge helper hit
# this exact issue launching Edge for a real install and had to switch to
# WMI/CIM for the same reason. CIM spawns outside that job, so the
# relaunched Edge actually survives after this script itself exits.
function Invoke-EdgeRelaunch {
  param([array]$ExecutablePaths)
  $relaunched = $false
  foreach ($path in $ExecutablePaths) {
    try {
      $cmd = "`"$path`""
      $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } -ErrorAction Stop
      if ($result.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($result.ReturnValue)" }
      $relaunched = $true
    } catch {
      Write-EdgeDiag "WARN: failed to relaunch Edge (${path}): $_"
    }
  }
  return $relaunched
}

# ===== Section 6: Input Decode & Main =====

function Get-EdgeProp {
  param($Obj, [string]$Name, $Default)
  if ($null -eq $Obj) { return $Default }
  $prop = $Obj.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
  return $prop.Value
}

# Strict dry_run cast (glow-template docs/reference/uniformity-conventions.md
# "dry_run (R1)"): a real bool passes through as-is; of strings, ONLY the
# exact lowercase literal "true" is truthy - -ceq (case-sensitive), not
# -eq, which would wrongly accept "True"/"TRUE" too. A caller who intends
# a safe dry-run test but supplies a case-mismatched string should NOT
# accidentally trigger a real removal.
function ConvertTo-EdgeBool {
  param($Value, [bool]$Default)
  if ($Value -is [bool]) { return $Value }
  if ($Value -is [string]) { return $Value -ceq 'true' }
  return $Default
}

# "removals[]" (not "targets[]") per the fleet's own naming rule - name
# the array after what one element is: a removal record, not an upgrade
# target. Per-record error is a STRING (or $null), not a nested object -
# structured {code,message} classification lives only at the envelope
# level. `reason` is set only for a record the safety guard skipped
# (Attempted=$false) - contract-standards.md's "Path safety guard on
# every delete" rule: never a hard failure, just a distinctly-flagged skip.
#
# Callers MUST wrap every call to this function in @(...) - e.g.
# `removals = @(ConvertTo-EdgeRemovalsJson $x)` - never bare
# `(ConvertTo-EdgeRemovalsJson $x)`. This @() already inside the function
# does not survive `return`: PowerShell unrolls an array onto the output
# stream, so a 0-result call yields nothing and a 1-result call yields
# that single object, and a caller capturing via bare parens gets $null
# or a bare object instead of an array - only ConvertTo-Json'ing 2+
# results would look like a JSON array. Confirmed on a real Windows box:
# bare parens serialize a 1-item result as {"removals":{...}} instead of
# {"removals":[{...}]}. The @() at the call site re-collects whatever
# came off the output stream into a real array regardless of count.
function ConvertTo-EdgeRemovalsJson {
  param([array]$TargetResults)
  return @($TargetResults | ForEach-Object {
    [PSCustomObject]@{
      user    = $_.User
      profile = $_.Profile
      path    = $_.Path
      ok      = $_.Ok
      error   = if ($_.Stderr) { $_.Stderr } else { $null }
      reason  = if ($_.Reason) { $_.Reason } else { $null }
      # contract-standards.md's multi-target removal payload convention -
      # detail fields on a failed record, never the top-level error. Read
      # via Get-EdgeProp (strict-mode-safe: a record that predates these
      # fields, e.g. an older test fixture, defaults cleanly instead of
      # throwing PropertyNotFoundException under Set-StrictMode).
      partial_delete  = Get-EdgeProp $_ 'PartialDelete' $false
      remaining_paths = @(Get-EdgeProp $_ 'RemainingPaths' @())
    }
  })
}

# Canonical envelope-level error shape is exactly {code, message} - no
# stderr key (deprecated fleet-wide, see glow-template docs/reference/
# uniformity-conventions.md D18). A removal record's own error text lives
# in removals[].error (a different, still-real field) - see
# ConvertTo-EdgeRemovalsJson above.
function ConvertTo-EdgeErrorJson {
  param($ErrorResult)
  if (-not $ErrorResult) { return $null }
  return [PSCustomObject]@{
    code    = $ErrorResult.Code
    message = $ErrorResult.Message
  }
}

# THE single envelope-construction site (glow-template docs/reference/
# code-style-guide.md section 5's own hard rule: "one envelope/target-
# result BUILDER function per script, called at every construction site -
# never a repeated inline object literal"). Both the success path
# (Invoke-RemoveEdgeExtension) and the failure path
# (New-EdgeFailureEnvelope, below) call this - neither builds its own
# independent [PSCustomObject] literal - so the two shapes cannot drift
# apart from each other the way a second hand-written literal always
# eventually does (a field added to one and forgotten in the other).
function New-EdgeEnvelope {
  param(
    [string]$Status, [bool]$Changed, $ErrorValue,
    [string]$StartTime, [bool]$DryRun,
    [string]$ExtensionId = $null,
    [string]$RegistryAction = $null,
    $OsMajor = $null,
    [array]$Removals = @(),
    [array]$EdgeProcessesClosed = @(),
    [bool]$EdgeRelaunched = $false,
    [array]$AccessDeniedPaths = @()
  )
  return [PSCustomObject]@{
    os_family       = $Script:OsFamily
    script_version  = $Script:ScriptVersion
    status          = $Status
    changed         = $Changed
    error           = $ErrorValue
    dry_run         = $DryRun
    start_time      = $StartTime
    end_time        = (Get-EdgeNowIso)
    metadata        = [PSCustomObject]@{ hostname = $env:COMPUTERNAME; serial_number = (Get-EdgeSerialNumber) }
    extension_id    = $ExtensionId
    registry_action = $RegistryAction
    registry_path   = "$Script:RegistryPolicyPath\$Script:RegistryValueName"
    os_major_version = $OsMajor
    removals_found   = $Removals.Count
    removals_removed = @($Removals | Where-Object { $_.Ok }).Count
    removals         = @(ConvertTo-EdgeRemovalsJson $Removals)
    edge_processes_closed = @($EdgeProcessesClosed)
    edge_relaunched  = $EdgeRelaunched
    # rtr-capabilities-and-limits.md rule 3: absent and access-denied must
    # never collapse into the same signal - this is the distinct "we
    # could not even confirm absence" list, always present (empty when
    # nothing was denied), never folded into removals_found/skipped.
    access_denied_paths = @($AccessDeniedPaths)
  }
}

# Mirrors the success envelope's own full field list - whatever of these
# the caller had already figured out before the failure is passed
# through as-is; anything not yet reached is left at these "not yet
# known" defaults instead of just being absent from a differently-shaped
# object, so a caller never has to special-case a failure envelope's
# shape vs. a success one's. Guaranteed by construction now: this and the
# success path both build via New-EdgeEnvelope above.
function New-EdgeFailureEnvelope {
  param(
    [string]$StartTime, [bool]$DryRun, [string]$Code, [string]$Message,
    [string]$ExtensionId = $null,
    [string]$RegistryAction = $null,
    $OsMajor = $null,
    [array]$Removals = @(),
    [array]$EdgeProcessesClosed = @(),
    [bool]$EdgeRelaunched = $false,
    [array]$AccessDeniedPaths = @()
  )
  Write-EdgeDiag "ERROR: ${Code}: $Message"
  $envelope = New-EdgeEnvelope -Status 'failure' -Changed $false `
    -ErrorValue ([PSCustomObject]@{ code = $Code; message = $Message }) `
    -StartTime $StartTime -DryRun $DryRun -ExtensionId $ExtensionId -RegistryAction $RegistryAction `
    -OsMajor $OsMajor -Removals $Removals -EdgeProcessesClosed $EdgeProcessesClosed -EdgeRelaunched $EdgeRelaunched `
    -AccessDeniedPaths $AccessDeniedPaths
  # Explicit -Depth, minimum 12 per fleet convention - ConvertTo-Json's
  # default depth (2) silently truncates anything nested deeper with no
  # warning.
  return ($envelope | ConvertTo-Json -Compress -Depth 12)
}

function Invoke-RemoveEdgeExtension {
  param([string]$EncodedInput)

  $startTime = Get-EdgeNowIso
  $dryRun = $true

  # Initialized here (rather than at first assignment inside the try
  # block) so the outer catch can still report whatever of these WAS
  # figured out before an unhandled failure - see New-EdgeFailureEnvelope's
  # own comment.
  $extensionId = $null
  $registryAction = $null
  $osMajor = $null
  $targetResults = @()
  $edgeProcessesClosed = @()
  $edgeExecutablePaths = @()
  $accessDeniedPaths = @()

  try {
    $inputObj = $null
    if ($EncodedInput) {
      $bytes      = [Convert]::FromBase64String($EncodedInput)
      $decodedRaw = [System.Text.Encoding]::UTF8.GetString($bytes)
      $inputObj   = $decodedRaw | ConvertFrom-Json -ErrorAction Stop
      $dryRun     = ConvertTo-EdgeBool (Get-EdgeProp $inputObj 'dry_run' $false) $false
    }
    $params = Get-EdgeProp $inputObj 'params' ([PSCustomObject]@{})

    $extensionId = Get-EdgeProp $params 'extension_id' $null
    $extensionId = if ($null -eq $extensionId) { '' } else { ConvertTo-EdgeExtensionIdNormalized ([string]$extensionId) }
    if (-not (Test-EdgeExtensionId $extensionId)) {
      return New-EdgeFailureEnvelope $startTime $dryRun 'INVALID_PARAMS' 'invalid or missing extension_id (expected 32 characters, a-p)' `
        -ExtensionId $extensionId
    }
    $closeRunningEdge = ConvertTo-EdgeBool (Get-EdgeProp $params 'close_running_edge' $false) $false

    $osMajor = Get-EdgeOSMajorVersion

    # --- Registry policy (ExtensionSettings) ---
    $currentJson    = Get-EdgeRegistryValue
    $currentMode    = Get-EdgeExtensionSettingsMode $currentJson $extensionId
    $registryAction = Get-EdgeRegistryAction $currentMode
    $registryResult = $null
    if ($registryAction -eq 'set') {
      if ($dryRun) {
        $registryResult = [PSCustomObject]@{ Attempted = $false; Ok = $false; Stderr = '' }
      } else {
        $newJson = Set-EdgeExtensionSettingsBlocked $currentJson $extensionId
        $ok = Set-EdgeRegistryValue $newJson
        $registryResult = [PSCustomObject]@{
          Attempted = $true
          Ok        = $ok
          Stderr    = if ($ok) { '' } else { 'failed to write ExtensionSettings registry value' }
        }
      }
    }

    # --- Discover on-disk targets first: closing Edge is only worth doing
    # if there's actually something to delete, and only Edge itself can be
    # holding a lock on its own extension files. ---
    $discovery = Find-EdgeExtensionTargets $extensionId
    $targets = @($discovery.Targets)
    $accessDeniedPaths = @($discovery.AccessDeniedPaths)

    # --- Close Edge BEFORE deleting, not after a successful delete: the
    # whole point of this opt-in feature is that a running Edge can hold
    # its own extension files open, making Remove-Item fail even though
    # nothing else is wrong - gating the close on the delete having
    # already succeeded (the old behavior) defeated that purpose entirely,
    # since the exact case that needs Edge closed first is the one where
    # the delete would otherwise fail. Captures each running process's own
    # exe path before closing, purely so Invoke-EdgeRelaunch can try to
    # reopen the same binary afterward - see Section 5's own comment.
    if ($closeRunningEdge -and -not $dryRun -and $targets.Count -gt 0) {
      $edgeExecutablePaths = @(Get-EdgeProcessExecutablePaths)
      try {
        $edgeProcessesClosed = @(Stop-EdgeProcesses)
      } catch {
        Write-EdgeDiag "WARN: failed to close running Edge processes: $_"
      }
    }

    # --- Discover + remove on disk, across every local user/profile ---
    $targetResults = @()
    foreach ($t in $targets) {
      # Safety guard first, before EITHER the dry-run short-circuit or a
      # real delete - contract-standards.md's "Path safety guard on every
      # delete" rule: guard failure records a skip (Attempted=$false,
      # Reason=failed_safety_guard), never a hard failure, and never
      # aborts the rest of the run.
      if (Test-EdgeReparsePointAncestor $t.ExtensionPath) {
        Write-EdgeDiag "WARN: skipping $($t.ExtensionPath) - failed the reparse-point safety guard"
        $targetResults += [PSCustomObject]@{
          User = $t.User; Profile = $t.ProfileName; Path = $t.ExtensionPath
          Attempted = $false; Ok = $false; Stderr = ''; PathExistsAfter = $true
          Reason = 'failed_safety_guard'; PartialDelete = $false; RemainingPaths = @()
        }
        continue
      }
      if ($dryRun) {
        $targetResults += [PSCustomObject]@{
          User = $t.User; Profile = $t.ProfileName; Path = $t.ExtensionPath
          Attempted = $false; Ok = $false; Stderr = ''; PathExistsAfter = $true
          Reason = $null; PartialDelete = $false; RemainingPaths = @()
        }
        continue
      }
      $ok = Remove-EdgePath $t.ExtensionPath
      $existsAfter = Test-EdgePathExists $t.ExtensionPath
      # contract-standards.md's multi-target removal payload convention:
      # a failed delete reports partial_delete (does the target still
      # exist at all) + remaining_paths (what specifically survived
      # inside it) - an operator reading DELETE_FAILED needs to know
      # whether Remove-Item -Recurse got partway through or never started,
      # not just that it failed. Only computed on actual failure - a
      # recursive listing is wasted work (and a second scan of whatever
      # AV/locking already made this slow) on the success path, where
      # both fields are always false/empty anyway.
      $partialDelete = $false
      $remainingPaths = @()
      if (-not $ok -and $existsAfter) {
        $partialDelete = $true
        $remainingPaths = @(
          Get-ChildItem -LiteralPath $t.ExtensionPath -Recurse -Force -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty FullName
        )
      }
      $targetResults += [PSCustomObject]@{
        User = $t.User; Profile = $t.ProfileName; Path = $t.ExtensionPath
        Attempted = $true; Ok = $ok
        Stderr = if ($ok) { '' } else { "Remove-Item failed for $($t.ExtensionPath)" }
        PathExistsAfter = $existsAfter
        Reason = $null; PartialDelete = $partialDelete; RemainingPaths = $remainingPaths
      }
    }

    $outcome = Get-EdgeRunOutcome $registryAction $registryResult $targetResults $dryRun

    # Relaunch whatever Edge binaries were closed above, regardless of
    # whether the deletion itself ended up succeeding - see Section 5 and
    # Invoke-EdgeRelaunch's own comments.
    $edgeRelaunched = Invoke-EdgeRelaunch $edgeExecutablePaths

    $envelope = New-EdgeEnvelope -Status $outcome.Status -Changed $outcome.Changed `
      -ErrorValue (ConvertTo-EdgeErrorJson $outcome.Error) `
      -StartTime $startTime -DryRun $dryRun -ExtensionId $extensionId -RegistryAction $registryAction `
      -OsMajor $osMajor -Removals $targetResults -EdgeProcessesClosed $edgeProcessesClosed `
      -EdgeRelaunched $edgeRelaunched -AccessDeniedPaths $accessDeniedPaths

    # Explicit -Depth, minimum 12 per fleet convention - see
    # New-EdgeFailureEnvelope's own comment on why.
    $json = $envelope | ConvertTo-Json -Compress -Depth 12
    Write-EdgeDiag "RESULT: $json"
    return $json
  } catch {
    # Same relaunch attempt as the normal return path (not a finally
    # block: a failure envelope's edge_relaunched value has to be known
    # BEFORE the envelope is built, and finally would only run after this
    # catch already returned) - guarantees Edge still gets a relaunch
    # attempt even if the exception happened mid-delete-loop, after it was
    # already closed above.
    $edgeRelaunched = Invoke-EdgeRelaunch $edgeExecutablePaths
    return New-EdgeFailureEnvelope $startTime $dryRun 'UNHANDLED_ERROR' $_.Exception.Message `
      -ExtensionId $extensionId -RegistryAction $registryAction -OsMajor $osMajor -Removals $targetResults `
      -EdgeProcessesClosed $edgeProcessesClosed -EdgeRelaunched $edgeRelaunched -AccessDeniedPaths $accessDeniedPaths
  }
}

if ($MyInvocation.InvocationName -ne '.') {
  Invoke-RemoveEdgeExtension -EncodedInput $args[0]
}
