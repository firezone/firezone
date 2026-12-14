# Installs the Firezone GUI Client with its own update checks turned off,
# because Intune manages which version is installed.
#
# The policy is set before installing so the Client never checks, and is left
# alone if already configured, e.g. through the ADMX template.

$ErrorActionPreference = 'Stop'

# Intune may run this as a 32-bit process, whose writes to the default view would be redirected.
$policies = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64').CreateSubKey('SOFTWARE\Policies\Firezone')
if ($null -eq $policies.GetValue('checkForUpdates')) {
    $policies.SetValue('checkForUpdates', 0, 'DWord')
}
$policies.Dispose()

$msiexec = Start-Process msiexec.exe -ArgumentList '/i', "`"$PSScriptRoot\firezone.msi`"", '/qn', '/norestart' -Wait -PassThru
exit $msiexec.ExitCode
