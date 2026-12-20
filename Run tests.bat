@echo off
rem Runs the logic tests (transcript, history file safety, helpers, Salesforce, caller).
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0tests\Run-Tests.ps1"
echo.
pause
endlocal
