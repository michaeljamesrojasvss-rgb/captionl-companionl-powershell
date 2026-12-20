@echo off
rem Starts Caption Companion (PowerShell edition).
rem This console window stays open while the app runs: if something goes wrong,
rem the error shows here (and in data\startup-error.log). Close the app window to end it.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
title Caption Companion
"%PS%" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0CaptionCompanion.ps1" %*
if errorlevel 1 (
    echo.
    echo Caption Companion stopped with an error - see above, or data\startup-error.log
    pause
)
endlocal
