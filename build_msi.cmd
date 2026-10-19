@echo off
rem Wrapper so build_msi.ps1 can be run from cmd without changing the execution policy.
rem Usage: build_msi.cmd -Pull -Clean
rem    or: build_msi.cmd -SourcePath C:\path\to\XClientInstaller [-BuildType Debug] [-Clean]
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build_msi.ps1" %*
exit /b %ERRORLEVEL%
