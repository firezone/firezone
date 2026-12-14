# Checks the Intune scripts against an installed Firezone.

param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Msi
)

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

Write-Output "==> Installing with install.ps1..."
$package = New-Item -ItemType Directory "$env:RUNNER_TEMP\intune-package"
Copy-Item "$intune\install.ps1" $package
Copy-Item $Msi "$package\firezone.msi"
Remove-ItemProperty "HKLM:\SOFTWARE\Policies\Firezone" -Name checkForUpdates -ErrorAction SilentlyContinue
# Intune runs install commands from a 32-bit process.
& "$env:SystemRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "$package\install.ps1"
if ($LASTEXITCODE -ne 0) {
    Write-Error "install.ps1 exited with $LASTEXITCODE"
    exit 1
}
if (-not (Test-Detected $Version)) {
    Write-Error "Firezone $Version is not detected after install.ps1"
    exit 1
}
$policy = Get-ItemProperty "HKLM:\SOFTWARE\Policies\Firezone"
if ($policy.checkForUpdates -ne 0) {
    Write-Error "checkForUpdates is '$($policy.checkForUpdates)', expected 0"
    exit 1
}
Write-Output "==> Intune scripts work"
