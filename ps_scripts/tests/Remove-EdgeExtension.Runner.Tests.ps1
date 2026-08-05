# =====================================================================
# Automated tests for the PowerShell runner half of Remove-EdgeExtension.ps1.
# Mocks filesystem + registry seams so no real process is spawned, no real
# filesystem state is touched, and the real Windows registry is never read
# or written.
# =====================================================================

BeforeAll {
  . "$PSScriptRoot/../lib/Remove-EdgeExtension.Policy.ps1"
  . "$PSScriptRoot/../lib/Remove-EdgeExtension.Runner.ps1"

  $script:ExtId = 'aeblfdkhhhdcdjpifhhbdiojplfjncoa'
  $script:JdoeExtPath = "C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data\Default\Extensions\$($script:ExtId)"

  function New-EncodedInput {
    param($Params, [bool]$DryRun = $true)
    $payload = [PSCustomObject]@{ params = $Params; dry_run = $DryRun } | ConvertTo-Json -Compress -Depth 6
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
  }

  # Pester 6 strictly separates Discovery from Run: a function defined
  # directly in a Describe/Context body only exists during Discovery and is
  # "not recognized" by the time an It block actually runs at Run phase.
  # This helper must live in BeforeAll instead.
  function Seed-InstalledExtension {
    [void]$script:DirectoryPaths.Add('C:\Users')
    $script:ChildDirNames['C:\Users'] = @('jdoe')
    [void]$script:DirectoryPaths.Add('C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data')
    $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default')
    [void]$script:DirectoryPaths.Add($script:JdoeExtPath)
    [void]$script:ExistingPaths.Add($script:JdoeExtPath)
  }
}

Describe 'Remove-EdgeExtension.Runner' {
  BeforeEach {
    $script:RemoveLog = New-Object System.Collections.Generic.List[object]
    $script:StopProcessLog = New-Object System.Collections.Generic.List[object]
    $script:ExistingPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $script:DirectoryPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $script:ChildDirNames = @{}
    $script:MockConfig = [PSCustomObject]@{
      RemoveOk           = $true
      RegistryJson       = $null
      RegistryWriteOk    = $true
      RegistryWriteLog   = (New-Object System.Collections.Generic.List[object])
      RunningEdgePids    = @()
    }

    Mock Write-EdgeDiag { }
    Mock Test-EdgePathExists {
      param($Path)
      return $script:ExistingPaths.Contains($Path)
    }
    Mock Test-EdgeDirectoryExists {
      param($Path)
      return $script:DirectoryPaths.Contains($Path)
    }
    Mock Get-EdgeChildDirectoryNames {
      param($Path)
      if ($script:ChildDirNames.ContainsKey($Path)) { return $script:ChildDirNames[$Path] }
      return @()
    }
    Mock Remove-EdgePath {
      param($Path)
      $script:RemoveLog.Add($Path)
      if (-not $script:MockConfig.RemoveOk) { return $false }
      [void]$script:ExistingPaths.Remove($Path)
      [void]$script:DirectoryPaths.Remove($Path)
      return $true
    }
    Mock Get-EdgeRegistryValue {
      return $script:MockConfig.RegistryJson
    }
    Mock Set-EdgeRegistryValue {
      param($Json)
      $script:MockConfig.RegistryWriteLog.Add($Json)
      if (-not $script:MockConfig.RegistryWriteOk) { return $false }
      $script:MockConfig.RegistryJson = $Json
      return $true
    }
    Mock Get-EdgeProcessIds {
      return $script:MockConfig.RunningEdgePids
    }
    Mock Stop-Process {
      # Real Stop-Process declares -Id as [int[]], so Pester's mock proxy
      # (which mirrors the real cmdlet's parameter types) coerces even a
      # scalar caller argument into a single-element array before this
      # scriptblock sees it - flatten so the log holds plain ints, matching
      # what Should -Contain expects.
      param($Id)
      foreach ($i in @($Id)) { $script:StopProcessLog.Add($i) }
    }
    $script:GracefulCloseLog = New-Object System.Collections.Generic.List[object]
    # Default: simulate the graceful close actually working (the process
    # exits in response to CloseMainWindow) - matches the common real-world
    # case. A dedicated test overrides this to leave RunningEdgePids
    # populated instead, exercising the force-kill fallback.
    Mock Invoke-EdgeCloseMainWindow {
      param($ProcessId)
      $script:GracefulCloseLog.Add($ProcessId)
      $script:MockConfig.RunningEdgePids = @()
    }
    Mock Start-Sleep { }
  }

  Context 'Find-EdgeExtensionTargets' {
    It 'finds an extension installed in a real user profile' {
      Seed-InstalledExtension
      $targets = @(Find-EdgeExtensionTargets $script:ExtId)
      $targets.Count | Should -Be 1
      $targets[0].User | Should -Be 'jdoe'
      $targets[0].ProfileName | Should -Be 'Default'
      $targets[0].ExtensionPath | Should -Be $script:JdoeExtPath
    }

    It 'skips reserved pseudo-profiles like Default and Public' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('Default', 'Public', 'jdoe')
      # No Edge User Data dir seeded for jdoe -> nothing found, but must not
      # even attempt Default/Public.
      $targets = @(Find-EdgeExtensionTargets $script:ExtId)
      $targets.Count | Should -Be 0
    }

    It 'finds the extension across multiple profiles for the same user' {
      Seed-InstalledExtension
      $secondPath = "C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data\Profile 1\Extensions\$($script:ExtId)"
      $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default', 'Profile 1')
      [void]$script:DirectoryPaths.Add($secondPath)
      [void]$script:ExistingPaths.Add($secondPath)
      $targets = @(Find-EdgeExtensionTargets $script:ExtId)
      $targets.Count | Should -Be 2
    }

    It 'finds nothing when the extension is absent everywhere' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('jdoe')
      [void]$script:DirectoryPaths.Add('C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data')
      $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default')
      $targets = @(Find-EdgeExtensionTargets $script:ExtId)
      $targets.Count | Should -Be 0
    }
  }

  Context 'Stop-EdgeProcesses' {
    It 'graceful close succeeds -> reports both pids stopped, never force-kills' {
      $script:MockConfig.RunningEdgePids = @(111, 222)
      $stopped = @(Stop-EdgeProcesses)
      $stopped | Should -Contain 111
      $stopped | Should -Contain 222
      $script:GracefulCloseLog | Should -Contain 111
      $script:GracefulCloseLog | Should -Contain 222
      # Default mock simulates the graceful close actually working -
      # Stop-Process (force) should never be needed.
      $script:StopProcessLog.Count | Should -Be 0
    }

    It 'graceful close does not stick -> falls back to force-kill after giving it its full chance' {
      $script:MockConfig.RunningEdgePids = @(111, 222)
      Mock Invoke-EdgeCloseMainWindow {
        param($ProcessId)
        $script:GracefulCloseLog.Add($ProcessId)
      }
      $stopped = @(Stop-EdgeProcesses)
      $script:GracefulCloseLog | Should -Contain 111
      Should -Invoke Start-Sleep -Times 5
      $script:StopProcessLog | Should -Contain 111
      $script:StopProcessLog | Should -Contain 222
      $stopped | Should -Contain 111
      $stopped | Should -Contain 222
    }

    It 'no running processes -> nothing stopped, graceful close never attempted' {
      $stopped = @(Stop-EdgeProcesses)
      $stopped.Count | Should -Be 0
      $script:StopProcessLog.Count | Should -Be 0
      $script:GracefulCloseLog.Count | Should -Be 0
    }
  }

  Context 'Invoke-RemoveEdgeExtension end-to-end' {
    It 'invalid extension_id -> INVALID_PARAMS failure' {
      $b64 = New-EncodedInput @{ extension_id = 'not-valid' } $true
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.error.code | Should -Be 'INVALID_PARAMS'
    }

    It 'extension not installed anywhere, not yet blocked -> success, registry set, changed' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @()
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $env.changed | Should -BeTrue
      $env.registry_action | Should -Be 'set'
      $env.removals_found | Should -Be 0
      $env.os_family | Should -Be 'windows'
    }

    It 'extension not installed anywhere, already blocked -> skipped, not changed' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @()
      $script:MockConfig.RegistryJson = "{`"$($script:ExtId)`":{`"installation_mode`":`"blocked`"}}"
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'skipped'
      $env.changed | Should -BeFalse
      $env.registry_action | Should -Be 'noop'
    }

    It 'dry_run -> skipped, nothing written or deleted' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $true
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'skipped'
      $env.dry_run | Should -BeTrue
      $script:RemoveLog.Count | Should -Be 0
      $script:MockConfig.RegistryWriteLog.Count | Should -Be 0
    }

    It 'real removal -> success, changed, registry set, on-disk folder deleted' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $env.changed | Should -BeTrue
      $env.registry_action | Should -Be 'set'
      $env.removals_found | Should -Be 1
      $env.removals_removed | Should -Be 1
      $script:RemoveLog | Should -Contain $script:JdoeExtPath
      $script:MockConfig.RegistryWriteLog.Count | Should -Be 1
      $script:MockConfig.RegistryWriteLog[0] | Should -Match $script:ExtId
      $script:MockConfig.RegistryWriteLog[0] | Should -Match 'blocked'
    }

    It 'close_running_edge=false (default) -> never touches Edge processes' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed.Count | Should -Be 0
      $script:StopProcessLog.Count | Should -Be 0
    }

    It 'close_running_edge=true and a real change happened -> stops Edge' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed | Should -Contain 999
      $script:StopProcessLog | Should -Contain 999
    }

    It 'close_running_edge=true but dry_run -> never stops Edge' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $true
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed.Count | Should -Be 0
      $script:StopProcessLog.Count | Should -Be 0
    }

    It 'mixed-case extension_id is normalized before use' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId.ToUpperInvariant() } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $env.extension_id | Should -Be $script:ExtId
      $script:RemoveLog | Should -Contain $script:JdoeExtPath
    }

    It 'registry write failure -> failure envelope, POLICY_WRITE_FAILED, no stderr key on error' {
      Seed-InstalledExtension
      $script:MockConfig.RegistryWriteOk = $false
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.error.code | Should -Be 'POLICY_WRITE_FAILED'
      $env.error.PSObject.Properties.Name | Should -Not -Contain 'stderr'
    }

    It 'on-disk removal failure -> failure envelope, DELETE_FAILED' {
      Seed-InstalledExtension
      $script:MockConfig.RemoveOk = $false
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.error.code | Should -Be 'DELETE_FAILED'
      $env.removals[0].error | Should -Match 'Remove-Item failed'
    }

    It 'a target under a symlinked/junctioned ancestor is skipped by the safety guard, never deleted, never a hard failure' {
      Seed-InstalledExtension
      Mock Test-EdgeReparsePointAncestor { $true }
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Not -Be 'failure'
      $script:RemoveLog.Count | Should -Be 0
      $env.removals[0].reason | Should -Be 'failed_safety_guard'
      $env.removals[0].ok | Should -BeFalse
    }

    It 'envelope uses snake_case field names' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $true
      $raw = Invoke-RemoveEdgeExtension $b64
      $raw | Should -Match '"os_family"'
      $raw | Should -Match '"extension_id"'
      $raw | Should -Match '"registry_action"'
      $raw | Should -Match '"removals_found"'
      $raw | Should -Not -Match '"OsFamily"'
    }

    It 'existing unrelated ExtensionSettings entries are preserved' {
      Seed-InstalledExtension
      $otherId = 'p' * 32
      $script:MockConfig.RegistryJson = "{`"$otherId`":{`"installation_mode`":`"force_installed`"}}"
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $script:MockConfig.RegistryWriteLog[0] | Should -Match $otherId
      $script:MockConfig.RegistryWriteLog[0] | Should -Match 'force_installed'
    }
  }
}
