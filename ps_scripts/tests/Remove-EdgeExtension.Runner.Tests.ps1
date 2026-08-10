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

  # A second profile on the same user, so a run finds 2 targets instead of
  # 1 - needed to tell apart "removals[] is always an array" from the
  # coincidental case of it happening to hold exactly 2 items already.
  function Seed-TwoInstalledExtensions {
    Seed-InstalledExtension
    $script:JdoeProfile1ExtPath = "C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data\Profile 1\Extensions\$($script:ExtId)"
    $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default', 'Profile 1')
    [void]$script:DirectoryPaths.Add($script:JdoeProfile1ExtPath)
    [void]$script:ExistingPaths.Add($script:JdoeProfile1ExtPath)
  }
}

Describe 'Remove-EdgeExtension.Runner' {
  BeforeEach {
    $script:RemoveLog = New-Object System.Collections.Generic.List[object]
    $script:StopProcessLog = New-Object System.Collections.Generic.List[object]
    $script:ExistingPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $script:DirectoryPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    # Paths a test wants Test-EdgeDirectoryAccessible's mock to report as
    # access-denied (rtr-capabilities-and-limits.md rule 3) rather than
    # simply absent - separate from DirectoryPaths/ExistingPaths so a test
    # can simulate "exists but access denied" and "genuinely absent" as
    # the two distinct real-world outcomes they are.
    $script:AccessDeniedPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $script:ChildDirNames = @{}
    $script:MockConfig = [PSCustomObject]@{
      RemoveOk           = $true
      RegistryJson       = $null
      RegistryWriteOk    = $true
      RegistryWriteLog   = (New-Object System.Collections.Generic.List[object])
      RunningEdgePids    = @()
      # When $true, Remove-EdgePath's mock simulates Edge itself holding a
      # lock on the extension's files: delete fails until the 'close'
      # marker has already landed in $script:CallOrder, i.e. until
      # Stop-EdgeProcesses has actually run first.
      SimulateEdgeLock   = $false
      # When > 0, Remove-EdgePath's mock fails this many attempts before
      # succeeding - simulates a transient lock (AV/Defender scan, a not-
      # yet-released handle) clearing on its own, which the built-in
      # retry-once (shared-helpers-win.md #13) should absorb.
      RemoveFailCount    = 0
    }
    $script:RelaunchLog = New-Object System.Collections.Generic.List[object]
    # Records the relative order mocked side effects actually fire in, so
    # tests can assert "Edge was closed before any delete was attempted"
    # instead of just checking that both eventually happened.
    $script:CallOrder = New-Object System.Collections.Generic.List[object]

    Mock Write-EdgeDiag { }
    Mock Test-EdgePathExists {
      param($Path)
      return $script:ExistingPaths.Contains($Path)
    }
    Mock Test-EdgeDirectoryExists {
      param($Path)
      return $script:DirectoryPaths.Contains($Path)
    }
    Mock Test-EdgeDirectoryAccessible {
      param($Path)
      if ($script:AccessDeniedPaths.Contains($Path)) {
        return [PSCustomObject]@{ Exists = $false; AccessDenied = $true }
      }
      return [PSCustomObject]@{ Exists = $script:DirectoryPaths.Contains($Path); AccessDenied = $false }
    }
    Mock Get-EdgeChildDirectoryNames {
      param($Path)
      if ($script:ChildDirNames.ContainsKey($Path)) { return $script:ChildDirNames[$Path] }
      return @()
    }
    Mock Remove-EdgePath {
      param($Path)
      $script:RemoveLog.Add($Path)
      $script:CallOrder.Add('remove')
      if ($script:MockConfig.SimulateEdgeLock -and -not $script:CallOrder.Contains('close')) {
        return $false
      }
      if ($script:MockConfig.RemoveFailCount -gt 0) {
        $script:MockConfig.RemoveFailCount--
        return $false
      }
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
    # Real-world coupling: a machine only has an exe path to report if it
    # actually has a running msedge.exe to query it from - deriving this
    # from RunningEdgePids (rather than a second, independently-set config
    # field) keeps that coupling true in the mocks too.
    Mock Get-EdgeProcessExecutablePaths {
      if (@($script:MockConfig.RunningEdgePids).Count -gt 0) {
        return @('C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe')
      }
      return @()
    }
    # Invoke-EdgeRelaunch uses WMI/CIM (Win32_Process::Create), not
    # Start-Process - see its own comment for why. Get-EdgeSerialNumber's
    # Get-CimInstance call is a different cmdlet entirely, so mocking this
    # one doesn't touch that.
    Mock Invoke-CimMethod {
      param($ClassName, $MethodName, $Arguments)
      if ($ClassName -eq 'Win32_Process' -and $MethodName -eq 'Create') {
        $script:RelaunchLog.Add($Arguments.CommandLine)
      }
      return [PSCustomObject]@{ ReturnValue = 0 }
    }
    # Default: no target is behind a reparse point. Test-EdgeReparsePointAncestor's
    # real implementation calls the real Get-Item on the ancestor chain,
    # which isn't mocked - against these tests' fake, mock-only paths (which
    # don't exist on the real test-runner filesystem) it would throw and
    # the guard fails closed (by design, see the function's own comment),
    # silently turning every "real removal" test into a guard-skip instead
    # of an actual delete. The dedicated safety-guard test overrides this
    # back to $true.
    Mock Test-EdgeReparsePointAncestor { $false }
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
      $script:CallOrder.Add('close')
      $script:MockConfig.RunningEdgePids = @()
    }
    Mock Start-Sleep { }
  }

  Context 'Find-EdgeExtensionTargets' {
    It 'finds an extension installed in a real user profile' {
      Seed-InstalledExtension
      $discovery = Find-EdgeExtensionTargets $script:ExtId
      $targets = @($discovery.Targets)
      $targets.Count | Should -Be 1
      $targets[0].User | Should -Be 'jdoe'
      $targets[0].ProfileName | Should -Be 'Default'
      $targets[0].ExtensionPath | Should -Be $script:JdoeExtPath
      $discovery.AccessDeniedPaths.Count | Should -Be 0
    }

    It 'skips reserved pseudo-profiles like Default and Public' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('Default', 'Public', 'jdoe')
      # No Edge User Data dir seeded for jdoe -> nothing found, but must not
      # even attempt Default/Public.
      $targets = @((Find-EdgeExtensionTargets $script:ExtId).Targets)
      $targets.Count | Should -Be 0
    }

    It 'finds the extension across multiple profiles for the same user' {
      Seed-InstalledExtension
      $secondPath = "C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data\Profile 1\Extensions\$($script:ExtId)"
      $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default', 'Profile 1')
      [void]$script:DirectoryPaths.Add($secondPath)
      [void]$script:ExistingPaths.Add($secondPath)
      $targets = @((Find-EdgeExtensionTargets $script:ExtId).Targets)
      $targets.Count | Should -Be 2
    }

    It 'finds nothing when the extension is absent everywhere' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('jdoe')
      [void]$script:DirectoryPaths.Add('C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data')
      $script:ChildDirNames['C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'] = @('Default')
      $targets = @((Find-EdgeExtensionTargets $script:ExtId).Targets)
      $targets.Count | Should -Be 0
    }

    It 'a user data dir that exists but is access-denied is reported distinctly, not silently treated as absent (rtr-capabilities-and-limits.md rule 3)' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('jdoe')
      $userDataDir = 'C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'
      [void]$script:AccessDeniedPaths.Add($userDataDir)
      $discovery = Find-EdgeExtensionTargets $script:ExtId
      @($discovery.Targets).Count | Should -Be 0
      $discovery.AccessDeniedPaths | Should -Contain $userDataDir
    }

    It 'an extension folder that exists but is access-denied is reported distinctly, and does not block other, accessible targets from being found' {
      Seed-InstalledExtension
      $secondUserExtPath = 'C:\Users\bsmith\AppData\Local\Microsoft\Edge\User Data\Default\Extensions\' + $script:ExtId
      $script:ChildDirNames['C:\Users'] = @('jdoe', 'bsmith')
      [void]$script:DirectoryPaths.Add('C:\Users\bsmith\AppData\Local\Microsoft\Edge\User Data')
      $script:ChildDirNames['C:\Users\bsmith\AppData\Local\Microsoft\Edge\User Data'] = @('Default')
      [void]$script:AccessDeniedPaths.Add($secondUserExtPath)
      $discovery = Find-EdgeExtensionTargets $script:ExtId
      $targets = @($discovery.Targets)
      $targets.Count | Should -Be 1
      $targets[0].User | Should -Be 'jdoe'
      $discovery.AccessDeniedPaths | Should -Contain $secondUserExtPath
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

    It 'close_running_edge=true and a real change happened -> stops Edge and relaunches it' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed | Should -Contain 999
      # Not $script:StopProcessLog: the default Invoke-EdgeCloseMainWindow
      # mock simulates a successful graceful close, so the force-kill
      # (Stop-Process) path is correctly never reached - assert on the
      # graceful-close log instead.
      $script:GracefulCloseLog | Should -Contain 999
      $env.edge_relaunched | Should -BeTrue
      $script:RelaunchLog | Should -Contain '"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"'
    }

    It 'close_running_edge=true but dry_run -> never stops Edge, never relaunches it' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $true
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed.Count | Should -Be 0
      $script:StopProcessLog.Count | Should -Be 0
      $env.edge_relaunched | Should -BeFalse
      $script:RelaunchLog.Count | Should -Be 0
    }

    It 'close_running_edge=true but nothing found on disk -> Edge is never touched' {
      # No Seed-InstalledExtension: extension isn't installed anywhere, so
      # there's nothing on disk that closing Edge could help unlock.
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @()
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.edge_processes_closed.Count | Should -Be 0
      $env.edge_relaunched | Should -BeFalse
      $script:GracefulCloseLog.Count | Should -Be 0
      $script:RelaunchLog.Count | Should -Be 0
    }

    It 'Edge is closed before the on-disk delete is attempted, not after (ordering)' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      [void](Invoke-RemoveEdgeExtension $b64)
      $script:CallOrder.IndexOf('close') | Should -BeGreaterOrEqual 0
      $script:CallOrder.IndexOf('remove') | Should -BeGreaterOrEqual 0
      $script:CallOrder.IndexOf('close') | Should -BeLessThan $script:CallOrder.IndexOf('remove')
    }

    It 'a file locked by a running Edge is removed successfully once Edge is closed first' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $script:MockConfig.SimulateEdgeLock = $true
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $env.removals_removed | Should -Be 1
      $env.edge_relaunched | Should -BeTrue
    }

    It 'without close_running_edge, the same Edge-held lock makes the delete fail (baseline the ordering fix addresses)' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $script:MockConfig.SimulateEdgeLock = $true
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.error.code | Should -Be 'DELETE_FAILED'
      $env.removals_removed | Should -Be 0
    }

    It 'Edge is still relaunched even when the on-disk delete ultimately fails (partial failure should not leave Edge closed)' {
      Seed-InstalledExtension
      $script:MockConfig.RunningEdgePids = @(999)
      $script:MockConfig.RemoveOk = $false
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId; close_running_edge = $true } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.edge_processes_closed | Should -Contain 999
      $env.edge_relaunched | Should -BeTrue
      $script:RelaunchLog | Should -Contain '"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"'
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

    It 'on-disk removal failure -> the failed record reports partial_delete true and a remaining_paths array (contract-standards.md multi-target removal payload convention)' {
      Seed-InstalledExtension
      $script:MockConfig.RemoveOk = $false
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      # The mocked target path still exists (Remove-EdgePath never
      # actually removed it from $script:ExistingPaths since RemoveOk is
      # false) - partial_delete reflects that faithfully. remaining_paths
      # is a real Get-ChildItem -Recurse against that path; since the
      # mock has no real backing directory on disk, it comes back empty
      # here - a real run against a real partially-deleted folder would
      # list whatever survived.
      $env.removals[0].partial_delete | Should -BeTrue
      , $env.removals[0].remaining_paths | Should -BeOfType [array]
    }

    It 'successful on-disk removal -> partial_delete false, remaining_paths empty' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.removals[0].partial_delete | Should -BeFalse
      $env.removals[0].remaining_paths.Count | Should -Be 0
    }

    It 'a target skipped by the safety guard -> partial_delete false, remaining_paths empty (never attempted a delete at all)' {
      Seed-InstalledExtension
      Mock Test-EdgeReparsePointAncestor { $true }
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.removals[0].partial_delete | Should -BeFalse
      $env.removals[0].remaining_paths.Count | Should -Be 0
    }

    It 'a transient delete failure succeeds on the built-in retry (shared-helpers-win.md #13: one retry, scoped to the target)' {
      Seed-InstalledExtension
      $script:MockConfig.RemoveFailCount = 1
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'success'
      $env.removals_removed | Should -Be 1
      $env.removals[0].partial_delete | Should -BeFalse
      # Two attempts logged for the same path: the first (failed) one and
      # the retry that succeeded - not a single blind attempt.
      @($script:RemoveLog | Where-Object { $_ -eq $script:JdoeExtPath }).Count | Should -Be 2
    }

    It 'a delete that still fails after the retry -> reports failure, exactly two attempts made (not an unbounded retry loop)' {
      Seed-InstalledExtension
      $script:MockConfig.RemoveOk = $false
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.status | Should -Be 'failure'
      $env.error.code | Should -Be 'DELETE_FAILED'
      @($script:RemoveLog | Where-Object { $_ -eq $script:JdoeExtPath }).Count | Should -Be 2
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

    It 'a permission-denied user profile is reported in access_denied_paths, distinct from a genuinely absent one (rtr-capabilities-and-limits.md rule 3)' {
      [void]$script:DirectoryPaths.Add('C:\Users')
      $script:ChildDirNames['C:\Users'] = @('jdoe')
      $userDataDir = 'C:\Users\jdoe\AppData\Local\Microsoft\Edge\User Data'
      [void]$script:AccessDeniedPaths.Add($userDataDir)
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.access_denied_paths | Should -Contain $userDataDir
      # Not silently folded into "not found" - removals_found stays 0
      # (nothing WAS found), the denial is its own distinct signal.
      $env.removals_found | Should -Be 0
    }

    It 'access_denied_paths is present and empty when nothing was denied - never absent from the envelope' {
      Seed-InstalledExtension
      $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
      $env = (Invoke-RemoveEdgeExtension $b64) | ConvertFrom-Json
      $env.PSObject.Properties.Name | Should -Contain 'access_denied_paths'
      @($env.access_denied_paths).Count | Should -Be 0
    }

    # PowerShell's own ConvertTo-Json collapses a nested array property down
    # to a bare JSON object when it holds exactly 0 or 1 items, unless the
    # producing call is wrapped in @(...) at the call site - confirmed for
    # real on a Windows box: bare parens serialized 1 removal as
    # {"removals":{...}} instead of {"removals":[{...}]}. These lock in the
    # array shape at all three counts so that regression can't sneak back
    # in behind a passing test suite (the 1-item case especially: a caller
    # doing $env.removals[0] wouldn't even notice removals had silently
    # become a bare object, since PowerShell lets you index a scalar at
    # [0]).
    Context 'removals[] is a JSON array regardless of item count' {
      It '0 removals -> removals is an empty array, not null or {}' {
        [void]$script:DirectoryPaths.Add('C:\Users')
        $script:ChildDirNames['C:\Users'] = @()
        $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
        $raw = Invoke-RemoveEdgeExtension $b64
        $raw | Should -Match '"removals":\[\]'
        $env = $raw | ConvertFrom-Json
        , $env.removals | Should -BeOfType [array]
        $env.removals.Count | Should -Be 0
      }

      It '1 removal -> removals is a 1-element array, not a bare object' {
        Seed-InstalledExtension
        $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
        $raw = Invoke-RemoveEdgeExtension $b64
        $raw | Should -Match '"removals":\[\{'
        $env = $raw | ConvertFrom-Json
        , $env.removals | Should -BeOfType [array]
        $env.removals.Count | Should -Be 1
        $env.removals[0].path | Should -Be $script:JdoeExtPath
      }

      It '2 removals -> removals is a 2-element array' {
        Seed-TwoInstalledExtensions
        $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
        $raw = Invoke-RemoveEdgeExtension $b64
        $raw | Should -Match '"removals":\[\{.*\},\{.*\}\]'
        $env = $raw | ConvertFrom-Json
        $env.removals.Count | Should -Be 2
        $paths = @($env.removals | ForEach-Object { $_.path })
        $paths | Should -Contain $script:JdoeExtPath
        $paths | Should -Contain $script:JdoeProfile1ExtPath
      }

      It 'failure envelope with 1 removal -> removals is still an array' {
        Seed-InstalledExtension
        $script:MockConfig.RemoveOk = $false
        $b64 = New-EncodedInput @{ extension_id = $script:ExtId } $false
        $raw = Invoke-RemoveEdgeExtension $b64
        $raw | Should -Match '"removals":\[\{'
        $env = $raw | ConvertFrom-Json
        , $env.removals | Should -BeOfType [array]
        $env.removals.Count | Should -Be 1
      }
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
