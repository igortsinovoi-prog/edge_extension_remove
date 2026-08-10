# Concatenates ps_scripts/lib/*.Policy.ps1 + *.Runner.ps1 pairs into a
# single deployable script under ps_scripts/dist/.
$ErrorActionPreference = 'Stop'

$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LibDir = Join-Path $Dir 'lib'
$DistDir = Join-Path $Dir 'dist'

if (Test-Path -LiteralPath $DistDir) {
  Remove-Item -LiteralPath $DistDir -Recurse -Force
}
New-Item -ItemType Directory -Path $DistDir -Force | Out-Null

$builtAny = $false
Get-ChildItem -Path $LibDir -Filter '*.Policy.ps1' | ForEach-Object {
  $policyFile = $_.FullName
  $base = $_.Name -replace '\.Policy\.ps1$', ''
  $runnerFile = Join-Path $LibDir "$base.Runner.ps1"
  if (-not (Test-Path -LiteralPath $runnerFile)) {
    Write-Error "found $policyFile but no matching $runnerFile"
  }

  $output = Join-Path $DistDir "$base.ps1"
  $header = @(
    '#Requires -Version 5.1'
    '# GENERATED FILE - DO NOT EDIT.'
    '# Built by ps_scripts/build.ps1 from:'
    "#   lib/$base.Policy.ps1 (decision logic, unit tested under Pester)"
    "#   lib/$base.Runner.ps1 (OS-interaction glue, tested via mocked Pester tests)"
    '# Edit those source files and re-run ps_scripts/build.ps1, not this file.'
    ''
    '<#'
    '.SYNOPSIS'
    "  Removes a Microsoft Edge browser extension from every local user's every"
    '  Edge profile on this machine, and blocks it via Edge policy so it cannot'
    '  silently reinstall.'
    '.DESCRIPTION'
    '  Blocks the extension id via the HKLM ExtensionSettings registry policy'
    '  (installation_mode=blocked) and deletes any on-disk'
    '  Extensions\<id> folder found under every local user profile''s Edge'
    '  "User Data" (Default, Profile 1, Profile 2, ...). Never hand-edits a'
    "  profile's Preferences/Secure Preferences JSON - Edge's own extension"
    "  system prunes the stale reference once it notices the id's folder is"
    '  gone. Never force-closes a running Edge unless close_running_edge is'
    '  explicitly set true in the input payload.'
    '.PARAMETER EncodedInput'
    '  A single base64-encoded JSON string, positional ($args[0]):'
    '    { "params": { "extension_id": "<32-char a-p id>",'
    '                   "close_running_edge": false },'
    '      "dry_run": false }'
    '  Emits one compact JSON envelope on stdout. Diagnostics only, never'
    '  errors, go to C:\Windows\Temp\glow\rtr.txt.'
    '#>'
    ''
  ) -join "`r`n"

  $content = $header + (Get-Content -LiteralPath $policyFile -Raw) + "`r`n" + (Get-Content -LiteralPath $runnerFile -Raw)
  Set-Content -LiteralPath $output -Value $content -NoNewline -Encoding utf8
  Write-Output "Built $output"
  $builtAny = $true
}

if (-not $builtAny) {
  Write-Error "no lib/*.Policy.ps1 + *.Runner.ps1 pairs found under $LibDir."
}
