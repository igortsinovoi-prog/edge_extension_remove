# Runs the Pester test suite for the Windows/PowerShell Edge extension
# remover (ps_scripts/tests/*.Tests.ps1).
#
# Requires Pester 5+ (Install-Module Pester -Scope CurrentUser -MinimumVersion 5.0.0).
$ErrorActionPreference = 'Stop'

$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path

$pester = Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version -ge [Version]'5.0.0' } | Select-Object -First 1
if (-not $pester) {
  Write-Error 'Pester 5+ is required. Install it with: Install-Module Pester -Scope CurrentUser -MinimumVersion 5.0.0'
}

$config = New-PesterConfiguration
$config.Run.Path = Join-Path $Dir 'tests'
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'

Invoke-Pester -Configuration $config
