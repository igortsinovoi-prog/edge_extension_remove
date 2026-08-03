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

# Returns one entry per local-user + Edge-profile combination where
# Extensions\<ExtensionId> actually exists on disk. Profiles/users where it's
# absent are never included - see Get-EdgeRunOutcome's TargetResults contract.
function Find-EdgeExtensionTargets {
  param([string]$ExtensionId)
  $results = @()
  $userNames = @(Get-EdgeChildDirectoryNames 'C:\Users')
  foreach ($user in $userNames) {
    if (-not (Test-EdgeRealUserProfileName $user)) { continue }
    $userDataDir = Get-EdgeUserDataDir $user
    if (-not (Test-EdgeDirectoryExists $userDataDir)) { continue }
    $profileNames = @(Get-EdgeChildDirectoryNames $userDataDir)
    foreach ($profileName in $profileNames) {
      if (-not (Test-EdgeProfileFolderName $profileName)) { continue }
      $extPath = Join-Path (Join-Path $userDataDir $profileName) "Extensions\$ExtensionId"
      if (Test-EdgeDirectoryExists $extPath) {
        $results += [PSCustomObject]@{ User = $user; ProfileName = $profileName; ExtensionPath = $extPath }
      }
    }
  }
  return $results
}

# ===== Section 5: Optional - close running Edge so the removal is visible
# immediately, instead of waiting for the user's next natural browser
# restart. Off by default (close_running_edge=false): forcibly killing a
# user's browser can lose open tabs/unsaved form data, so this is opt-in,
# never automatic. No relaunch is attempted - unlike an IDE, silently
# reopening someone's browser is more surprising than leaving it closed.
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

function Stop-EdgeProcesses {
  $pids = @(Get-EdgeProcessIds)
  $stopped = @()
  foreach ($processId in $pids) {
    try {
      Stop-Process -Id $processId -Force -ErrorAction Stop
      $stopped += $processId
    } catch {
      Write-EdgeDiag "WARN: failed to stop msedge.exe pid ${processId}: $_"
    }
  }
  return $stopped
}

# ===== Section 6: Input Decode & Main =====

function Get-EdgeProp {
  param($Obj, [string]$Name, $Default)
  if ($null -eq $Obj) { return $Default }
  $prop = $Obj.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
  return $prop.Value
}

function ConvertTo-EdgeBool {
  param($Value, [bool]$Default)
  if ($Value -is [bool]) { return $Value }
  if ($Value -is [string]) { return $Value -eq 'true' }
  return $Default
}

function ConvertTo-EdgeTargetsJson {
  param([array]$TargetResults)
  return @($TargetResults | ForEach-Object {
    [PSCustomObject]@{
      user    = $_.User
      profile = $_.Profile
      path    = $_.Path
      ok      = $_.Ok
      stderr  = $_.Stderr
    }
  })
}

function ConvertTo-EdgeErrorJson {
  param($ErrorResult)
  if (-not $ErrorResult) { return $null }
  return [PSCustomObject]@{
    code    = $ErrorResult.Code
    message = $ErrorResult.Message
    stderr  = $ErrorResult.Stderr
  }
}

function New-EdgeFailureEnvelope {
  param([string]$StartTime, [bool]$DryRun, [string]$Code, [string]$Message)
  Write-EdgeDiag "ERROR: ${Code}: $Message"
  $envelope = [PSCustomObject]@{
    os_family       = $Script:OsFamily
    script_version  = $Script:ScriptVersion
    status          = 'failure'
    changed         = $false
    error           = [PSCustomObject]@{ code = $Code; message = $Message; stderr = '' }
    dry_run         = $DryRun
    start_time      = $StartTime
    end_time        = (Get-EdgeNowIso)
    metadata        = [PSCustomObject]@{ hostname = $env:COMPUTERNAME; serial_number = '' }
    extension_id    = $null
    registry_action = $null
    targets_found   = 0
    targets_removed = 0
    targets         = @()
    edge_processes_closed = @()
  }
  return ($envelope | ConvertTo-Json -Compress -Depth 8)
}

function Invoke-RemoveEdgeExtension {
  param([string]$EncodedInput)

  $startTime = Get-EdgeNowIso
  $dryRun = $true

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
      return New-EdgeFailureEnvelope $startTime $dryRun 'INVALID_PARAMS' 'invalid or missing extension_id (expected 32 characters, a-p)'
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

    # --- Discover + remove on disk, across every local user/profile ---
    $targets = @(Find-EdgeExtensionTargets $extensionId)
    $targetResults = @()
    foreach ($t in $targets) {
      if ($dryRun) {
        $targetResults += [PSCustomObject]@{
          User = $t.User; Profile = $t.ProfileName; Path = $t.ExtensionPath
          Attempted = $false; Ok = $false; Stderr = ''; PathExistsAfter = $true
        }
        continue
      }
      $ok = Remove-EdgePath $t.ExtensionPath
      $existsAfter = Test-EdgePathExists $t.ExtensionPath
      $targetResults += [PSCustomObject]@{
        User = $t.User; Profile = $t.ProfileName; Path = $t.ExtensionPath
        Attempted = $true; Ok = $ok
        Stderr = if ($ok) { '' } else { "Remove-Item failed for $($t.ExtensionPath)" }
        PathExistsAfter = $existsAfter
      }
    }

    $outcome = Get-EdgeRunOutcome $registryAction $registryResult $targetResults $dryRun

    $edgeProcessesClosed = @()
    if ($outcome.Status -eq 'success' -and $outcome.Changed -and -not $dryRun -and $closeRunningEdge) {
      try {
        $edgeProcessesClosed = @(Stop-EdgeProcesses)
      } catch {
        Write-EdgeDiag "WARN: failed to close running Edge processes: $_"
      }
    }

    $envelope = [PSCustomObject]@{
      os_family       = $Script:OsFamily
      script_version  = $Script:ScriptVersion
      status          = $outcome.Status
      changed         = $outcome.Changed
      error           = (ConvertTo-EdgeErrorJson $outcome.Error)
      dry_run         = $dryRun
      start_time      = $startTime
      end_time        = (Get-EdgeNowIso)
      metadata        = [PSCustomObject]@{ hostname = $env:COMPUTERNAME; serial_number = (Get-EdgeSerialNumber) }
      extension_id    = $extensionId
      registry_action = $registryAction
      registry_path   = "$Script:RegistryPolicyPath\$Script:RegistryValueName"
      os_major_version = $osMajor
      targets_found   = $targets.Count
      targets_removed = @($targetResults | Where-Object { $_.Attempted -and $_.Ok }).Count
      targets         = (ConvertTo-EdgeTargetsJson $targetResults)
      edge_processes_closed = $edgeProcessesClosed
    }

    $json = $envelope | ConvertTo-Json -Compress -Depth 8
    Write-EdgeDiag "RESULT: $json"
    return $json
  } catch {
    return New-EdgeFailureEnvelope $startTime $dryRun 'UNHANDLED_ERROR' $_.Exception.Message
  }
}

if ($MyInvocation.InvocationName -ne '.') {
  Invoke-RemoveEdgeExtension -EncodedInput $args[0]
}
