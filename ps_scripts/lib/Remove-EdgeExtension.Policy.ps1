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
