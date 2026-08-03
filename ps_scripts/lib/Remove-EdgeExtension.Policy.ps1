# =====================================================================
# Edge extension-removal decision logic (pure, no filesystem/registry/
# process I/O).
#
# Dot-sourced standalone under Pester (see
# ps_scripts/tests/Remove-EdgeExtension.Policy.Tests.ps1) AND concatenated
# into the deployed single-file script dist/Remove-EdgeExtension.ps1 via
# ps_scripts/build.ps1 / build.sh.
# =====================================================================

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
  return ($obj | ConvertTo-Json -Compress -Depth 8)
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
#   DryRun         : bool
function Get-EdgeRunOutcome {
  param($RegistryAction, $RegistryResult, [array]$TargetResults, [bool]$DryRun)

  $stderrParts = @()
  $anyFailure = $false

  if ($RegistryAction -eq 'set' -and $RegistryResult -and $RegistryResult.Attempted -and -not $RegistryResult.Ok) {
    $anyFailure = $true
    if ($RegistryResult.Stderr) { $stderrParts += $RegistryResult.Stderr }
  }
  foreach ($t in $TargetResults) {
    if ($t.Attempted -and -not $t.Ok) {
      $anyFailure = $true
      if ($t.Stderr) { $stderrParts += $t.Stderr }
    }
  }

  if ($anyFailure) {
    return [PSCustomObject]@{
      Status  = 'failure'
      Changed = $false
      Error   = [PSCustomObject]@{
        Code    = 'EDGE_EXTENSION_REMOVE_FAILED'
        Message = 'failed to enforce Edge extension removal'
        Stderr  = ($stderrParts -join '; ')
      }
    }
  }

  if ($DryRun) {
    return [PSCustomObject]@{ Status = 'skipped'; Changed = $false; Error = $null }
  }

  $registryChanged = [bool]($RegistryAction -eq 'set' -and $RegistryResult -and $RegistryResult.Attempted -and $RegistryResult.Ok)
  $anyTargetChanged = $false
  foreach ($t in $TargetResults) {
    if ($t.Attempted -and $t.Ok -and -not $t.PathExistsAfter) { $anyTargetChanged = $true }
  }
  $changed = [bool]($registryChanged -or $anyTargetChanged)

  if (-not $changed -and $RegistryAction -eq 'noop' -and $TargetResults.Count -eq 0) {
    return [PSCustomObject]@{ Status = 'skipped'; Changed = $false; Error = $null }
  }

  return [PSCustomObject]@{ Status = 'success'; Changed = $changed; Error = $null }
}
