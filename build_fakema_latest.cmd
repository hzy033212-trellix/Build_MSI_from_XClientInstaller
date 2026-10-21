@echo off
rem Wrapper so build_fakema_latest.ps1 can be run from cmd without changing the execution policy.
rem Usage: build_fakema_latest.cmd [-Version 50.4.0.127] [-Force]
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build_fakema_latest.ps1" %*
exit /b %ERRORLEVEL%
