BeforeAll {
  . "$PSScriptRoot/../lib/Remove-EdgeExtension.Policy.ps1"
  # Pester 6 strictly separates Discovery from Run: a plain variable set
  # directly in a Describe/Context body only exists during Discovery and is
  # $null/empty by the time an It block actually runs. Shared test data
  # must live in BeforeAll (Run phase) and be script-scoped.
  $script:ExtId = 'a' * 32
  $script:OtherExtId = 'b' * 32
}

Describe 'Test-EdgeExtensionId' {
  It 'accepts well-formed 32-char a-p extension ids' {
    Test-EdgeExtensionId 'aeblfdkhhhdcdjpifhhbdiojplfjncoa' | Should -BeTrue
    Test-EdgeExtensionId ('a' * 32) | Should -BeTrue
    Test-EdgeExtensionId ('p' * 32) | Should -BeTrue
  }

  It 'rejects malformed or non-string ids' {
    Test-EdgeExtensionId '' | Should -BeFalse
    Test-EdgeExtensionId $null | Should -BeFalse
    Test-EdgeExtensionId 123 | Should -BeFalse
    Test-EdgeExtensionId ('a' * 31) | Should -BeFalse
    Test-EdgeExtensionId ('a' * 33) | Should -BeFalse
    Test-EdgeExtensionId ('q' * 32) | Should -BeFalse
    Test-EdgeExtensionId ('A' * 32) | Should -BeFalse
    Test-EdgeExtensionId 'not-an-extension-id-at-all-here' | Should -BeFalse
  }
}

Describe 'ConvertTo-EdgeExtensionIdNormalized' {
  It 'lowercases a mixed-case id' {
    ConvertTo-EdgeExtensionIdNormalized ('A' * 32) | Should -Be ('a' * 32)
  }

  It 'returns empty string for non-string input' {
    ConvertTo-EdgeExtensionIdNormalized $null | Should -Be ''
    ConvertTo-EdgeExtensionIdNormalized 123 | Should -Be ''
  }
}

Describe 'Test-EdgeRealUserProfileName' {
  It 'accepts ordinary usernames' {
    Test-EdgeRealUserProfileName 'jdoe' | Should -BeTrue
    Test-EdgeRealUserProfileName 'j.doe' | Should -BeTrue
  }

  It 'rejects Windows template/system pseudo-profiles' {
    Test-EdgeRealUserProfileName 'Default' | Should -BeFalse
    Test-EdgeRealUserProfileName 'default' | Should -BeFalse
    Test-EdgeRealUserProfileName 'Default User' | Should -BeFalse
    Test-EdgeRealUserProfileName 'Public' | Should -BeFalse
    Test-EdgeRealUserProfileName 'All Users' | Should -BeFalse
    Test-EdgeRealUserProfileName 'WDAGUtilityAccount' | Should -BeFalse
  }

  It 'rejects hidden/dotfile-style names and empty input' {
    Test-EdgeRealUserProfileName '.config' | Should -BeFalse
    Test-EdgeRealUserProfileName '' | Should -BeFalse
    Test-EdgeRealUserProfileName $null | Should -BeFalse
  }
}

Describe 'Test-EdgeProfileFolderName' {
  It 'accepts Default and Profile N' {
    Test-EdgeProfileFolderName 'Default' | Should -BeTrue
    Test-EdgeProfileFolderName 'Profile 1' | Should -BeTrue
    Test-EdgeProfileFolderName 'Profile 42' | Should -BeTrue
  }

  It 'rejects non-profile entries in User Data' {
    Test-EdgeProfileFolderName 'Local State' | Should -BeFalse
    Test-EdgeProfileFolderName 'Crash Reports' | Should -BeFalse
    Test-EdgeProfileFolderName 'Guest Profile' | Should -BeFalse
    Test-EdgeProfileFolderName '' | Should -BeFalse
    Test-EdgeProfileFolderName $null | Should -BeFalse
    Test-EdgeProfileFolderName 123 | Should -BeFalse
  }
}

Describe 'Get-EdgeRegistryAction' {
  It 'already blocked -> noop' {
    Get-EdgeRegistryAction 'blocked' | Should -Be 'noop'
  }

  It 'no entry, or a different mode -> set' {
    Get-EdgeRegistryAction $null | Should -Be 'set'
    Get-EdgeRegistryAction 'allowed' | Should -Be 'set'
    Get-EdgeRegistryAction 'force_installed' | Should -Be 'set'
  }
}

Describe 'Get-EdgeExtensionSettingsMode' {
  It 'reads the mode for a matching id' {
    $json = "{`"$($script:ExtId)`":{`"installation_mode`":`"blocked`"}}"
    Get-EdgeExtensionSettingsMode $json $script:ExtId | Should -Be 'blocked'
  }

  It 'ignores other ids present in the same policy' {
    $json = "{`"$($script:OtherExtId)`":{`"installation_mode`":`"blocked`"}}"
    Get-EdgeExtensionSettingsMode $json $script:ExtId | Should -BeNullOrEmpty
  }

  It 'returns $null for missing JSON, malformed JSON, or a missing field' {
    Get-EdgeExtensionSettingsMode $null $script:ExtId | Should -BeNullOrEmpty
    Get-EdgeExtensionSettingsMode '' $script:ExtId | Should -BeNullOrEmpty
    Get-EdgeExtensionSettingsMode 'not json' $script:ExtId | Should -BeNullOrEmpty
    Get-EdgeExtensionSettingsMode "{`"$($script:ExtId)`":{`"update_url`":`"https://example.com`"}}" $script:ExtId | Should -BeNullOrEmpty
  }
}

Describe 'Set-EdgeExtensionSettingsBlocked' {
  It 'creates a fresh policy blob when none exists' {
    $result = Set-EdgeExtensionSettingsBlocked $null $script:ExtId
    (Get-EdgeExtensionSettingsMode $result $script:ExtId) | Should -Be 'blocked'
  }

  It 'adds an entry without disturbing other ids already present' {
    $existing = "{`"$($script:OtherExtId)`":{`"installation_mode`":`"force_installed`"}}"
    $result = Set-EdgeExtensionSettingsBlocked $existing $script:ExtId
    (Get-EdgeExtensionSettingsMode $result $script:ExtId) | Should -Be 'blocked'
    (Get-EdgeExtensionSettingsMode $result $script:OtherExtId) | Should -Be 'force_installed'
  }

  It 'overwrites an existing entry for the same id to blocked' {
    $existing = "{`"$($script:ExtId)`":{`"installation_mode`":`"allowed`"}}"
    $result = Set-EdgeExtensionSettingsBlocked $existing $script:ExtId
    (Get-EdgeExtensionSettingsMode $result $script:ExtId) | Should -Be 'blocked'
  }

  It 'recovers from malformed existing JSON rather than throwing' {
    { Set-EdgeExtensionSettingsBlocked 'not json' $script:ExtId } | Should -Not -Throw
    $result = Set-EdgeExtensionSettingsBlocked 'not json' $script:ExtId
    (Get-EdgeExtensionSettingsMode $result $script:ExtId) | Should -Be 'blocked'
  }
}

Describe 'Get-EdgeRunOutcome' {
  It 'dry run -> skipped, regardless of what would be done' {
    $regResult = [PSCustomObject]@{ Attempted = $false; Ok = $false; Stderr = '' }
    $o = Get-EdgeRunOutcome 'set' $regResult @() $true
    $o.Status | Should -Be 'skipped'
    $o.Changed | Should -BeFalse
  }

  It 'already blocked, nothing found on disk -> skipped, not changed' {
    $o = Get-EdgeRunOutcome 'noop' $null @() $false
    $o.Status | Should -Be 'skipped'
    $o.Changed | Should -BeFalse
  }

  It 'registry needs setting, nothing found on disk -> success, changed' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = '' }
    $o = Get-EdgeRunOutcome 'set' $regResult @() $false
    $o.Status | Should -Be 'success'
    $o.Changed | Should -BeTrue
  }

  It 'already blocked, targets removed on disk -> success, changed' {
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $false })
    $o = Get-EdgeRunOutcome 'noop' $null $targets $false
    $o.Status | Should -Be 'success'
    $o.Changed | Should -BeTrue
  }

  It 'target removal attempted but path still present -> success, not changed' {
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $true })
    $o = Get-EdgeRunOutcome 'noop' $null $targets $false
    $o.Status | Should -Be 'success'
    $o.Changed | Should -BeFalse
  }

  It 'registry write fails -> failure, POLICY_WRITE_FAILED (canonical code, not a script-local one)' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $o = Get-EdgeRunOutcome 'set' $regResult @() $false
    $o.Status | Should -Be 'failure'
    $o.Error.Code | Should -Be 'POLICY_WRITE_FAILED'
    $o.Error.Message | Should -Match 'access denied'
    $o.Error.PSObject.Properties.Name | Should -Not -Contain 'Stderr'
  }

  It 'registry write fails, nothing found on disk -> failure, not changed' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $o = Get-EdgeRunOutcome 'set' $regResult @() $false
    $o.Status | Should -Be 'failure'
    $o.Changed | Should -BeFalse
  }

  It 'registry write fails BUT an on-disk target was actually deleted -> failure, still changed (partial change is still a change)' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $false })
    $o = Get-EdgeRunOutcome 'set' $regResult $targets $false
    $o.Status | Should -Be 'failure'
    $o.Error.Code | Should -Be 'POLICY_WRITE_FAILED'
    $o.Changed | Should -BeTrue
  }

  It 'one target removal fails -> failure, DELETE_FAILED, message includes its stderr' {
    $targets = @(
      [PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $false }
      [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'locked file'; PathExistsAfter = $true }
    )
    $o = Get-EdgeRunOutcome 'noop' $null $targets $false
    $o.Status | Should -Be 'failure'
    $o.Error.Code | Should -Be 'DELETE_FAILED'
    $o.Error.Message | Should -Match 'locked file'
  }

  It 'one target removal fails but another target was actually deleted -> failure, still changed' {
    $targets = @(
      [PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $false }
      [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'locked file'; PathExistsAfter = $true }
    )
    $o = Get-EdgeRunOutcome 'noop' $null $targets $false
    $o.Status | Should -Be 'failure'
    $o.Changed | Should -BeTrue
  }

  It 'on-disk removal fails BUT the registry write actually succeeded -> failure, still changed' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = '' }
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'locked file'; PathExistsAfter = $true })
    $o = Get-EdgeRunOutcome 'set' $regResult $targets $false
    $o.Status | Should -Be 'failure'
    $o.Error.Code | Should -Be 'DELETE_FAILED'
    $o.Changed | Should -BeTrue
  }

  It 'everything fails, nothing found deleted or written -> failure, not changed' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'locked file'; PathExistsAfter = $true })
    $o = Get-EdgeRunOutcome 'set' $regResult $targets $false
    $o.Status | Should -Be 'failure'
    $o.Changed | Should -BeFalse
  }

  It 'a target skipped by the safety guard (Attempted=$false) is never counted as a failure' {
    $targets = @(
      [PSCustomObject]@{ Attempted = $false; Ok = $false; Stderr = ''; PathExistsAfter = $true; Reason = 'failed_safety_guard' }
    )
    $o = Get-EdgeRunOutcome 'noop' $null $targets $false
    $o.Status | Should -Not -Be 'failure'
  }

  It 'registry failure takes priority over a same-run target failure (registry runs first)' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'locked file'; PathExistsAfter = $true })
    $o = Get-EdgeRunOutcome 'set' $regResult $targets $false
    $o.Error.Code | Should -Be 'POLICY_WRITE_FAILED'
  }

  It 'registry failure takes priority for the error code even when the on-disk side is what actually changed' {
    $regResult = [PSCustomObject]@{ Attempted = $true; Ok = $false; Stderr = 'access denied' }
    $targets = @([PSCustomObject]@{ Attempted = $true; Ok = $true; Stderr = ''; PathExistsAfter = $false })
    $o = Get-EdgeRunOutcome 'set' $regResult $targets $false
    $o.Error.Code | Should -Be 'POLICY_WRITE_FAILED'
    $o.Changed | Should -BeTrue
  }
}
