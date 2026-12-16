@echo off
rem Intune runs this as a 32-bit process, which only sees the native architecture in PROCESSOR_ARCHITEW6432.
set arch=%PROCESSOR_ARCHITEW6432%
if not defined arch set arch=%PROCESSOR_ARCHITECTURE%
if /i "%arch%"=="ARM64" (set msi=firezone-arm64.msi) else (set msi=firezone-x64.msi)
msiexec.exe /i "%~dp0%msi%" /qn /norestart
set code=%ERRORLEVEL%
rem 3010 and 1641 mean success with a restart pending.
if not %code%==0 if not %code%==3010 if not %code%==1641 exit /b %code%
if /i "%~1"=="/disableupdates" reg.exe add HKLM\Software\Policies\Firezone /v checkForUpdates /t REG_DWORD /d 0 /f /reg:64 >nul || exit /b 1
exit /b %code%
