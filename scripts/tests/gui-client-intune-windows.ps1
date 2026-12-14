# Checks the Intune detection and uninstall scripts against an installed Firezone.

param([Parameter(Mandatory)][string]$Version)

$ErrorActionPreference = "Stop"

$intune = "$PSScriptRoot\..\intune"

# Templates the minimum version the same way `New-FirezoneIntuneApp.ps1` does
# and runs the detection script the way Intune does.
function Test-Detected([string]$MinimumVersion) {
    $detect = "$env:RUNNER_TEMP\detect.ps1"
    (Get-Content -Raw "$intune\detect.ps1").Replace("[version]'0.0.0'", "[version]'$MinimumVersion'") |
        Set-Content -LiteralPath $detect
    $output = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $detect
    Write-Host "    minimum $MinimumVersion exited with ${LASTEXITCODE}: $output"
    return $LASTEXITCODE -eq 0 -and $output
}

Write-Output "==> Checking Firezone $Version is detected..."
if (-not (Test-Detected $Version)) {
    Write-Error "Firezone $Version is not detected"
    exit 1
}

Write-Output "==> Checking a newer minimum version is not detected..."
$newer = [version]$Version
$newer = "$($newer.Major).$($newer.Minor).$($newer.Build + 1)"
if (Test-Detected $newer) {
    Write-Error "Firezone is detected with minimum version $newer"
    exit 1
}

Write-Output "==> Uninstalling..."
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$intune\uninstall.ps1"
if ($LASTEXITCODE -ne 0) {
    Write-Error "uninstall.ps1 exited with $LASTEXITCODE"
    exit 1
}

Write-Output "==> Checking Firezone is no longer detected..."
if (Test-Detected "0.0.0") {
    Write-Error "Firezone is still detected after uninstalling"
    exit 1
}
$installed = @(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" |
        Where-Object { $_.DisplayName -eq "Firezone" })
if ($installed.Count -ne 0) {
    Write-Error "Firezone is still registered as installed"
    exit 1
}
Write-Output "==> Detection and uninstall scripts work"
