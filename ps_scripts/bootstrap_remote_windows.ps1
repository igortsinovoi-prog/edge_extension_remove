# Idempotent Windows-side setup: ensures PowerShell 7 (pwsh) is present.
# Must stay compatible with Windows PowerShell 5.1 syntax (the actual RTR
# runtime), since this itself runs under whatever PowerShell is already on
# a fresh box before pwsh exists.
$ErrorActionPreference = 'Stop'

if (Get-Command pwsh -ErrorAction SilentlyContinue) {
  Write-Output "pwsh already present, skipping."
} else {
  Write-Output "Installing PowerShell 7 via winget..."
  winget install --id Microsoft.PowerShell -e --silent --accept-package-agreements --accept-source-agreements
  if ($LASTEXITCODE -ne 0) {
    throw "winget install Microsoft.PowerShell failed with exit code $LASTEXITCODE"
  }
  Write-Output "PowerShell 7 installed."
}

Write-Output "Bootstrap complete."
