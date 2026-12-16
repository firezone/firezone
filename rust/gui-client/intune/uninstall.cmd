@echo off
setlocal EnableDelayedExpansion
rem The ProductCode changes with every release, including those the Client installs when it
rem updates itself, so this finds the installed one by the MSI's UpgradeCode.
set code=0
for /f %%p in ('powershell.exe -NoProfile -Command "$i = New-Object -ComObject WindowsInstaller.Installer; $i.GetType().InvokeMember('RelatedProducts', 'GetProperty', $null, $i, @('{8AEF9B86-7239-57FE-9F44-5E8928AAA545}'))"') do (
    msiexec.exe /x %%p /qn /norestart
    if !ERRORLEVEL! neq 0 set code=!ERRORLEVEL!
)
reg.exe delete HKLM\Software\Policies\Firezone /v checkForUpdates /f /reg:64 >nul 2>&1
exit /b %code%
