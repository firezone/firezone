@echo off
rem Intune runs this as a 32-bit process, which only sees the native architecture in PROCESSOR_ARCHITEW6432.
set arch=%PROCESSOR_ARCHITEW6432%
if not defined arch set arch=%PROCESSOR_ARCHITECTURE%
if /i "%arch%"=="ARM64" (set msi=firezone-arm64.msi) else (set msi=firezone-x64.msi)
msiexec.exe /i "%~dp0%msi%" /qn /norestart
exit /b %ERRORLEVEL%
