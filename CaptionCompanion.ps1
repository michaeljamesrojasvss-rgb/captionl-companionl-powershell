#Requires -Version 5.1
<#
.SYNOPSIS
    Launcher for Caption Companion (PowerShell edition).

.DESCRIPTION
    Loads the .NET assemblies at runtime, then loads CaptionCompanion.Core.ps1
    (which defines the classes) and starts the app. Keep both files in the same
    folder.

.EXAMPLE
    powershell.exe -STA -ExecutionPolicy Bypass -File .\CaptionCompanion.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($assembly in 'System.Windows.Forms', 'System.Drawing', 'UIAutomationClient', 'UIAutomationTypes') {
    Add-Type -AssemblyName $assembly
}

. (Join-Path $PSScriptRoot 'CaptionCompanion.Core.ps1')

Start-CaptionCompanion
