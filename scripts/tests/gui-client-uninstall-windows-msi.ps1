# Uninstalls the installed Firezone MSI and checks that it left nothing behind.

param([Parameter(Mandatory)][string]$Msi)

$ErrorActionPreference = "Stop"

$msi = (Resolve-Path $Msi).Path

Write-Output "==> Uninstalling..."
$proc = Start-Process -FilePath "msiexec.exe" `
    -ArgumentList "/x", "`"$msi`"", "/l*v!", "uninstall.log", "/qn" `
    -Wait -PassThru -NoNewWindow
if ($proc.ExitCode -ne 0) {
    Write-Error "msiexec /x exited with $($proc.ExitCode)"
    exit 1
}

$installed = @(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" |
    Where-Object { $_.DisplayName -eq "Firezone" })
if ($installed.Count -ne 0) {
    Write-Error "Firezone is still registered as installed"
    exit 1
}

$null = sc.exe query FirezoneClientTunnelService
if ($LASTEXITCODE -eq 0) {
    Write-Error "FirezoneClientTunnelService still exists"
    exit 1
}

if (Test-Path -LiteralPath "C:\Program Files\Firezone\Firezone.exe") {
    Write-Error "Firezone.exe is still installed"
    exit 1
}

if (Get-AppxPackage -AllUsers Firezone.Client.GUI) {
    Write-Error "The Firezone.Client.GUI package is still registered"
    exit 1
}
if (Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -eq "Firezone.Client.GUI" }) {
    Write-Error "The Firezone.Client.GUI package is still provisioned"
    exit 1
}
Write-Output "==> Uninstalled cleanly"
# `sc.exe query` above failing is the expected outcome, but its exit code would otherwise become the step's.
exit 0
