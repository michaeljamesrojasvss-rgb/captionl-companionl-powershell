#Requires -Version 5.1
<#
.SYNOPSIS
    Launcher for Caption Companion (PowerShell edition).

.DESCRIPTION
    Start it with "Start Caption Companion.bat" (it passes -STA and -ExecutionPolicy Bypass).
    Loads the .NET assemblies first, because PowerShell classes are type-checked when their
    file is loaded, then loads src\*.ps1 in dependency order and starts the app.

    Your data (call history, helpers, settings, logs) lives in .\data next to this file.
    On the very first start it copies (never moves) call-history.json, call-helpers.json and
    live-captions.ini from the AutoHotkey install (%LOCALAPPDATA%\CaptionCompanion\data), so
    both apps can run side by side without sharing one file.

    If it can't start, the reason goes to data\startup-error.log and a message box.

.PARAMETER DataDir
    Use another data folder (for testing with a copy).

.EXAMPLE
    powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\CaptionCompanion.ps1
#>
[CmdletBinding()]
param(
    [string] $DataDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$dataFolder = $DataDir
if ([string]::IsNullOrWhiteSpace($dataFolder)) { $dataFolder = Join-Path $root 'data' }

function Write-StartupError([string] $message) {
    try {
        [void][IO.Directory]::CreateDirectory($dataFolder)
        $stamp = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
        [IO.File]::AppendAllText((Join-Path $dataFolder 'startup-error.log'), "$stamp`r`n$message`r`n`r`n")
    }
    catch { }
}

try {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        throw 'PowerShell must run in STA mode for windows and the clipboard. Start it with "Start Caption Companion.bat" (or powershell.exe -STA).'
    }

    foreach ($assembly in 'System.Windows.Forms', 'System.Drawing', 'UIAutomationClient', 'UIAutomationTypes') {
        Add-Type -AssemblyName $assembly
    }

    $src = Join-Path $root 'src'
    . (Join-Path $src 'Native.ps1')
    [Native]::Load($script:NativeSource)          # optional: the app runs without it

    . (Join-Path $src 'Core.Transcript.ps1')
    . (Join-Path $src 'Core.Data.ps1')
    . (Join-Path $src 'Core.Calls.ps1')
    . (Join-Path $src 'Sources.ps1')
    . (Join-Path $src 'Ui.Captions.ps1')

    $paths = [AppPaths]::new($root, $dataFolder)
    $paths.EnsureDataDir()
    $imported = $paths.ImportFrom((Join-Path $env:LOCALAPPDATA 'CaptionCompanion\data'))
    if ($imported.Count -gt 0) {
        [CcLog]::new($paths.LogPath).Write("first start: copied from the AutoHotkey install: $($imported -join ', ')")
    }
    if (-not [Native]::Ok) {
        [CcLog]::new($paths.LogPath).Write("native helpers unavailable (the hotkey and 3CX desktop checks are off): $([Native]::Error)")
    }

    Start-CaptionCompanion -Paths $paths
}
catch {
    $err = $_
    $where = ''
    if ($null -ne $err.InvocationInfo) { $where = $err.InvocationInfo.PositionMessage }
    $message = "Caption Companion could not start:`r`n$($err.Exception.Message)`r`n`r`n$where"
    Write-StartupError $message
    Write-Host $message -ForegroundColor Red
    try {
        [void][System.Windows.Forms.MessageBox]::Show($message, 'Caption Companion', 'OK', 'Error')
    }
    catch { }
    exit 1
}
