#Requires -Version 5.1
<#
.SYNOPSIS
    What the app reads from other programs: Windows Live Captions and the 3CX softphone.
    Read-only - nothing here ever clicks or types into another program.

.DESCRIPTION
    CaptionSource / LiveCaptionsSource / CaptionMonitor
        Polled on the UI timer (reading one UI Automation property is cheap).
    LiveCaptionsStarter
        Starts LiveCaptions.exe when it isn't running (setting, on by default), with
        pauses between tries like the AHK app.
    ThreeCxWatcher
        Runs in its OWN background runspace, like the AHK app's caller-watch.ahk ran in
        its own process: searching 3CX's UI tree can take a moment, and a hang or error
        there must never freeze the captions. It hands state changes to the app through
        a queue the UI timer drains:
            ringing <TAB> FromCallerExtensionText <TAB> FromCallerNameText
            oncall  <TAB>                         <TAB> ContactName
            idle | nowindow | hidden (3CX on another desktop, state unknown)
#>

using namespace System.Windows.Automation

#region Live Captions ------------------------------------------------------------

enum ConnectionState {
    WaitingForSource
    Connected
    Reconnecting
    Error
}

# One reading of the source, handed from monitor to the rest of the app.
class CaptionSnapshot {
    [ConnectionState] $State
    [string]          $Text
    [string]          $StatusMessage
    [bool]            $Changed = $false

    CaptionSnapshot([ConnectionState] $state, [string] $text, [string] $statusMessage) {
        $this.State         = $state
        $this.Text          = $text
        $this.StatusMessage = $statusMessage
    }
}

# Contract for anything that can produce captions. PowerShell has no interfaces,
# so this is a base class whose method must be overridden.
class CaptionSource {
    [CaptionSnapshot] Poll() {
        throw [System.NotImplementedException]::new('CaptionSource.Poll must be overridden.')
    }
}

# Starts Windows Live Captions when it isn't running: at most every 20 s, every 60 s after
# 3 tries in a row. Returns the status line to show meanwhile.
class LiveCaptionsStarter {
    [bool]   $Enabled = $true
    [bool]   $Missing = $false
    [int]    $Tries = 0
    hidden [DateTime] $LastTry = [DateTime]::MinValue
    hidden [string] $ExePath
    hidden [CcLog] $Log

    LiveCaptionsStarter([CcLog] $log) {
        $this.Log = $log
        $this.ExePath = Join-Path $env:windir 'System32\LiveCaptions.exe'
    }

    [string] WhileMissing() {
        $manual = 'Waiting for Windows Live Captions (Win+Ctrl+L)...'
        if (-not $this.Enabled) { return $manual }
        if ($this.Missing) { return 'Windows Live Captions isn''t on this PC (it needs Windows 11 22H2 or newer)' }
        try {
            if (@([Diagnostics.Process]::GetProcessesByName('LiveCaptions')).Count -gt 0) { return 'Windows Live Captions is starting...' }
            $pause = 20
            if ($this.Tries -ge 3) { $pause = 60 }
            if (([DateTime]::UtcNow - $this.LastTry).TotalSeconds -lt $pause) {
                if ($this.Tries -ge 3) { return 'Couldn''t start Windows Live Captions by itself - press Win+Ctrl+L' }
                return 'Starting Windows Live Captions...'
            }
            if (-not [IO.File]::Exists($this.ExePath)) {
                $this.Missing = $true
                $this.Log.Write('live captions: LiveCaptions.exe not found on this PC')
                return $this.WhileMissing()
            }
            $this.LastTry = [DateTime]::UtcNow
            $this.Tries++
            [void][Diagnostics.Process]::Start($this.ExePath)
            $this.Log.Write("live captions: started it (try $($this.Tries))")
            return 'Starting Windows Live Captions...'
        }
        catch {
            $this.Log.Write("live captions: auto-start failed: $($_.Exception.Message)")
            return $manual
        }
    }

    [void] Connected() {
        if ($this.Tries -gt 0) { $this.Log.Write('live captions: connected') }
        $this.Tries = 0
    }
}

# Reads the Windows Live Captions window (LiveCaptions.exe) via UI Automation.
class LiveCaptionsSource : CaptionSource {
    [string] $ProcessName      = 'LiveCaptions'
    [string] $CaptionElementId = 'CaptionsTextBlock'
    hidden [AutomationElement]   $CaptionElement
    hidden [LiveCaptionsStarter] $Starter

    LiveCaptionsSource([LiveCaptionsStarter] $starter) {
        $this.Starter = $starter
    }

    [CaptionSnapshot] Poll() {
        try {
            if ($null -eq $this.CaptionElement) {
                $hwnd = $this.FindWindowHandle()
                if ($hwnd -eq [IntPtr]::Zero) {
                    return [CaptionSnapshot]::new([ConnectionState]::WaitingForSource, '', $this.Starter.WhileMissing())
                }
                if (-not $this.TryConnect($hwnd)) {
                    return [CaptionSnapshot]::new([ConnectionState]::WaitingForSource, '', 'Windows Live Captions is opening...')
                }
                $this.Starter.Connected()
            }
            $text = [string]$this.CaptionElement.Current.Name
            return [CaptionSnapshot]::new([ConnectionState]::Connected, $text.Trim(), 'Connected to Windows Live Captions')
        }
        catch {
            # The cached element goes stale when Live Captions is closed or restarted.
            $this.CaptionElement = $null
            return [CaptionSnapshot]::new([ConnectionState]::Reconnecting, '', 'Reconnecting...')
        }
    }

    hidden [bool] TryConnect([IntPtr] $hwnd) {
        $root      = [AutomationElement]::FromHandle($hwnd)
        $condition = [PropertyCondition]::new([AutomationElement]::AutomationIdProperty, $this.CaptionElementId)
        $this.CaptionElement = $root.FindFirst([TreeScope]::Descendants, $condition)
        return ($null -ne $this.CaptionElement)
    }

    hidden [IntPtr] FindWindowHandle() {
        $found = [IntPtr]::Zero
        foreach ($process in [System.Diagnostics.Process]::GetProcessesByName($this.ProcessName)) {
            if ($found -eq [IntPtr]::Zero -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
                $found = $process.MainWindowHandle
            }
            $process.Dispose()
        }
        return $found
    }
}

# Polls a CaptionSource and flags whether the caption text actually changed.
class CaptionMonitor {
    hidden [CaptionSource] $Source
    [string] $LastText = ''

    CaptionMonitor([CaptionSource] $source) {
        $this.Source = $source
    }

    [CaptionSnapshot] Poll() {
        $snapshot = $this.Source.Poll()

        # Blank captions are ignored so the last spoken text stays on screen.
        if ($snapshot.State -eq [ConnectionState]::Connected -and
            $snapshot.Text -ne '' -and
            $snapshot.Text -cne $this.LastText) {
            $snapshot.Changed = $true
            $this.LastText    = $snapshot.Text
        }
        return $snapshot
    }
}

#endregion

#region 3CX watcher (background runspace) ----------------------------------------

class ThreeCxWatcher {
    hidden [hashtable] $Shared
    hidden [powershell] $Shell
    hidden [IAsyncResult] $Handle
    hidden [string] $LogPath
    [bool] $LogRaw = $true

    ThreeCxWatcher([string] $logPath) {
        $this.LogPath = $logPath
    }

    [bool] IsRunning() {
        return ($null -ne $this.Shell -and -not $this.Handle.IsCompleted)
    }

    [void] Start() {
        if ($this.IsRunning()) { return }
        $this.Stop()
        $this.Shared = [hashtable]::Synchronized(@{
            Queue    = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            Stop     = $false
            LogPath  = $this.LogPath
            LogRaw   = $this.LogRaw
            NativeOk = [Native]::Ok
        })
        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = [Threading.ApartmentState]::MTA
        $rs.Open()
        $this.Shell = [powershell]::Create()
        $this.Shell.Runspace = $rs
        [void]$this.Shell.AddScript([ThreeCxWatcher]::Script).AddArgument($this.Shared)
        $this.Handle = $this.Shell.BeginInvoke()
    }

    [void] Stop() {
        if ($null -ne $this.Shared) { $this.Shared.Stop = $true }
        if ($null -ne $this.Shell) {
            try {
                if (-not $this.Handle.AsyncWaitHandle.WaitOne(1500)) { $this.Shell.Stop() }
            }
            catch { }
            try { $this.Shell.Runspace.Dispose() } catch { }
            try { $this.Shell.Dispose() } catch { }
        }
        $this.Shell = $null
        $this.Handle = $null
    }

    # Events since the last call (oldest first).
    [string[]] Drain() {
        $out = [System.Collections.ArrayList]::new()
        if ($null -eq $this.Shared) { return [string[]]@() }
        $item = $null
        while ($this.Shared.Queue.TryDequeue([ref]$item)) { [void]$out.Add($item) }
        return [string[]]$out.ToArray([string])
    }

    # Runs in the background runspace. Only reads 3CX; never clicks, types or activates it.
    static [scriptblock] $Script = {
        param($shared)

        $pollMs = 300
        $slowMs = 2000

        function Write-WatchLog([string] $line) {
            try {
                $path = $shared.LogPath
                if ([string]::IsNullOrEmpty($path)) { return }
                $info = [IO.FileInfo]::new($path)
                if ($info.Exists -and $info.Length -gt 1000000) { [IO.File]::Copy($path, $path + '.old', $true); [IO.File]::Delete($path) }
                [IO.File]::AppendAllText($path, ([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss') + "  [watcher] $line`r`n"))
            }
            catch { }
        }

        function Get-Id($root, [string] $id) {
            try {
                return $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
                    [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
            }
            catch { return $null }
        }

        function Get-NameOf($root, [string] $id) {
            $el = Get-Id $root $id
            if ($null -eq $el) { return '' }
            try { return ([string]$el.Current.Name).Replace("`t", ' ').Trim() } catch { return '' }
        }

        # 3CX's main window: class WinUIDesktopWin32WindowClass, "3CX" in its title, process 3CXSoftphone.
        function Find-3cx {
            $procs = @([Diagnostics.Process]::GetProcessesByName('3CXSoftphone'))
            if ($procs.Count -eq 0) { return [IntPtr]::Zero }
            $pids = @{}
            foreach ($p in $procs) { $pids[[UInt32]$p.Id] = $p.MainWindowHandle; $p.Dispose() }
            if ($shared.NativeOk) {
                $t = 'CaptionCompanionNative.Win32' -as [type]
                foreach ($h in $t::FindWindows('WinUIDesktopWin32WindowClass', '3CX')) {
                    if ($pids.ContainsKey([UInt32]$t::ProcessOf($h))) { return $h }
                }
                return [IntPtr]::Zero
            }
            foreach ($h in $pids.Values) { if ($h -ne [IntPtr]::Zero) { return $h } }
            return [IntPtr]::Zero
        }

        # A Windows notification from 3CX titled "<name>`n INCOMING CALL - <number>" (how a ring
        # shows while 3CX is on another virtual desktop). Only reads, never clicks.
        function Read-Toast {
            if (-not $shared.NativeOk) { return $null }
            $t = 'CaptionCompanionNative.Win32' -as [type]
            foreach ($h in $t::WindowsOfClass('Windows.UI.Core.CoreWindow')) {
                try {
                    $p = [Diagnostics.Process]::GetProcessById([int]$t::ProcessOf($h))
                    $name = $p.ProcessName
                    $p.Dispose()
                    if ($name -ne 'ShellExperienceHost') { continue }
                    $root = [System.Windows.Automation.AutomationElement]::FromHandle($h)
                    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'Title')
                    foreach ($el in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
                        $title = [string]$el.Current.Name
                        $m = [regex]::Match($title, '(?i)INCOMING CALL\s*-?\s*(.*)')
                        if (-not $m.Success) { continue }
                        $parent = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($el)
                        if ($null -eq $parent -or (Get-NameOf $parent 'SenderName') -ne '3CX') { continue }
                        $caller = [regex]::Replace($title.Substring(0, $m.Index), '\s+', ' ').Trim().Replace("`t", ' ')
                        return @('ringing', $m.Groups[1].Value.Replace("`t", ' ').Trim(), $caller)
                    }
                }
                catch { }
            }
            return $null
        }

        function Read-3cx {
            $hwnd = Find-3cx
            $cloaked = $false
            if ($hwnd -ne [IntPtr]::Zero -and $shared.NativeOk) {
                $t = 'CaptionCompanionNative.Win32' -as [type]
                $cloaked = [bool]$t::IsCloaked($hwnd)
            }
            if ($hwnd -ne [IntPtr]::Zero -and -not $cloaked) {
                $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
                if ($null -ne (Get-Id $root 'AnswerCallButton')) {
                    return @('ringing', (Get-NameOf $root 'FromCallerExtensionText'), (Get-NameOf $root 'FromCallerNameText'))
                }
                if ($null -ne (Get-Id $root 'EndCallButton')) {
                    return @('oncall', '', (Get-NameOf $root 'ContactName'))
                }
            }
            $toast = Read-Toast
            if ($null -ne $toast) { return $toast }
            if ($hwnd -eq [IntPtr]::Zero) { return @('nowindow', '', '') }
            if ($cloaked) { return @('hidden', '', '') }
            return @('idle', '', '')
        }

        Write-WatchLog 'watcher started'
        $last = $null
        $fails = 0
        while (-not $shared.Stop) {
            $wait = $pollMs
            try {
                $s = Read-3cx
                $fails = 0
                $key = $s[0] + "`t" + $s[1] + "`t" + $s[2]
                if ($key -cne $last) {
                    $last = $key
                    if ($shared.LogRaw) { Write-WatchLog ($key.Replace("`t", ' | ')) } else { Write-WatchLog $s[0] }
                    $shared.Queue.Enqueue($key)
                }
            }
            catch {
                $fails++
                if ($fails -eq 1 -or $fails % 100 -eq 0) { Write-WatchLog "read error #${fails}: $($_.Exception.Message)" }
                if ($fails -ge 5) { $wait = $slowMs }          # keep trying, but gently
            }
            $slept = 0
            while ($slept -lt $wait -and -not $shared.Stop) {
                Start-Sleep -Milliseconds 100
                $slept += 100
            }
        }
        Write-WatchLog 'watcher stopped'
    }
}

#endregion
