#Requires -Version 5.1
<#
.SYNOPSIS
    Caption Companion (PowerShell edition) - classes and entry function.

.DESCRIPTION
    Finds the Windows Live Captions window, reads its caption text through
    UI Automation, splits the speech into bubbles (a new bubble after a pause
    of NewTurnMs, ported from the original AHK app) and shows it all in a
    window of its own.

    Layering (each layer only knows the one below it):

        CaptionCompanionApp    composition of the pieces below, owns the timer
            |-- CaptionWindow      view: WinForms window, renders what it is given
            |-- TranscriptBuilder  domain: turns caption snapshots into bubbles
            |       |-- CaptionText    pure text helpers (word/line comparison)
            |       |-- Clock          time source (injectable for tests)
            |-- CaptionMonitor     polls a source, detects changed text
                    |-- CaptionSource        contract for "something that yields captions"
                            |-- LiveCaptionsSource   Windows Live Captions via UI Automation

.NOTES
    Not meant to be run directly: dot-source it from CaptionCompanion.ps1,
    which loads the required .NET assemblies first (classes are type-checked
    at parse time, so the assemblies must already be loaded).
    Types are kept in dependency order: a class is defined before it is used.
#>

using namespace System.Windows.Forms
using namespace System.Drawing
using namespace System.Windows.Automation

#region Configuration ---------------------------------------------------------

class CaptionConfig {
    # Source
    [string] $ProcessName      = 'LiveCaptions'
    [string] $CaptionElementId = 'CaptionsTextBlock'
    [int]    $PollIntervalMs   = 200

    # Transcript: silence this long means the next new words start a new bubble
    [int]    $NewTurnMs        = 2000

    # Window
    [string] $WindowTitle      = 'Caption Companion'
    [int]    $WindowWidth      = 520
    [int]    $WindowHeight     = 480
    [bool]   $AlwaysOnTop      = $true
    [string] $FontFamily       = 'Segoe UI'
    [float]  $FontSize         = 12
}

class CaptionTheme {
    [Color] $WindowBack
    [Color] $LiveBack
    [Color] $LiveFore
    [Color] $BubbleBack
    [Color] $BubbleFore
    [Color] $StatusOk
    [Color] $StatusWarn
    [Color] $StatusError

    CaptionTheme() {
        $this.WindowBack  = [Color]::FromArgb(30, 30, 30)
        $this.LiveBack    = [Color]::FromArgb(40, 40, 44)
        $this.LiveFore    = [Color]::FromArgb(160, 160, 165)
        $this.BubbleBack  = [Color]::FromArgb(58, 62, 74)
        $this.BubbleFore  = [Color]::WhiteSmoke
        $this.StatusOk    = [Color]::MediumSeaGreen
        $this.StatusWarn  = [Color]::Goldenrod
        $this.StatusError = [Color]::IndianRed
    }
}

#endregion

#region Caption snapshots and sources -----------------------------------------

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

# Reads the Windows Live Captions window (LiveCaptions.exe) via UI Automation.
class LiveCaptionsSource : CaptionSource {
    hidden [CaptionConfig]     $Config
    hidden [AutomationElement] $CaptionElement

    LiveCaptionsSource([CaptionConfig] $config) {
        $this.Config = $config
    }

    [CaptionSnapshot] Poll() {
        try {
            if ($null -eq $this.CaptionElement -and -not $this.TryConnect()) {
                return [CaptionSnapshot]::new(
                    [ConnectionState]::WaitingForSource, '',
                    'Waiting for Windows Live Captions (Win+Ctrl+L)...')
            }

            $text = [string]$this.CaptionElement.Current.Name
            return [CaptionSnapshot]::new(
                [ConnectionState]::Connected, $text.Trim(),
                'Connected to Windows Live Captions')
        }
        catch {
            # The cached element goes stale when Live Captions is closed or restarted.
            $this.CaptionElement = $null
            return [CaptionSnapshot]::new(
                [ConnectionState]::Reconnecting, '', 'Reconnecting...')
        }
    }

    hidden [bool] TryConnect() {
        $hwnd = $this.FindWindowHandle()
        if ($hwnd -eq [IntPtr]::Zero) { return $false }

        $root      = [AutomationElement]::FromHandle($hwnd)
        $condition = [PropertyCondition]::new(
            [AutomationElement]::AutomationIdProperty, $this.Config.CaptionElementId)

        $this.CaptionElement = $root.FindFirst([TreeScope]::Descendants, $condition)
        return ($null -ne $this.CaptionElement)
    }

    hidden [IntPtr] FindWindowHandle() {
        $found = [IntPtr]::Zero
        foreach ($process in [System.Diagnostics.Process]::GetProcessesByName($this.Config.ProcessName)) {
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
    hidden [string]        $LastText = ''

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

#region Time ------------------------------------------------------------------

class Clock {
    [long] NowMs() {
        throw [System.NotImplementedException]::new('Clock.NowMs must be overridden.')
    }
}

class StopwatchClock : Clock {
    hidden [System.Diagnostics.Stopwatch] $Watch

    StopwatchClock() {
        $this.Watch = [System.Diagnostics.Stopwatch]::StartNew()
    }

    [long] NowMs() {
        return $this.Watch.ElapsedMilliseconds
    }
}

#endregion

#region Caption text helpers (pure functions, ported from the AHK app) ---------

# A real word of a caption line: where it starts (1-based) and its normalized form.
class CaptionWord {
    [int]    $Pos
    [string] $Norm

    CaptionWord([int] $pos, [string] $norm) {
        $this.Pos  = $pos
        $this.Norm = $norm
    }
}

# Where the new words of a line start (1-based, 0 = no new words) and how that was decided:
#   added            words were added at the end
#   corrected        the line was only polished
#   corrected+added  polished and extended
#   unaligned        rewritten too much to line up (a guess)
class NewWords {
    [int]    $At
    [string] $How

    NewWords([int] $at, [string] $how) {
        $this.At  = $at
        $this.How = $how
    }
}

class CaptionText {
    # Non-empty lines of a caption block, trimmed.
    static [string[]] SplitLines([string] $text) {
        $out = [System.Collections.ArrayList]::new()
        foreach ($part in [regex]::Split($text, '\r\n|\n|\r')) {
            $trimmed = $part.Trim(" `t")
            if ($trimmed -ne '') { [void]$out.Add($trimmed) }
        }
        return [string[]]$out.ToArray([string])
    }

    # The real words of a line: start position and lower-case form without punctuation
    # ("Rd." -> "rd"). Punctuation-only bits are left out.
    static [CaptionWord[]] Words([string] $text) {
        $out = [System.Collections.ArrayList]::new()
        foreach ($match in [regex]::Matches($text, '\S+')) {
            $norm = [regex]::Replace($match.Value, '[\p{P}\p{S}]+', '').ToLowerInvariant()
            if ($norm -ne '') { [void]$out.Add([CaptionWord]::new($match.Index + 1, $norm)) }
        }
        return [CaptionWord[]]$out.ToArray([CaptionWord])
    }

    # Where the first real word at or after `start` (1-based) begins; 0 = none left.
    static [int] WordAt([string] $text, [int] $start) {
        if ($start - 1 -gt $text.Length) { return 0 }
        $match = ([regex]'\S+').Match($text, $start - 1)
        while ($match.Success) {
            if ([regex]::Replace($match.Value, '[\p{P}\p{S}]+', '') -ne '') { return $match.Index + 1 }
            $match = $match.NextMatch()
        }
        return 0
    }

    # Same word, allowing Live Captions' polishing:
    # "pass" -> "password", "road" -> "rd", "street" -> "st".
    static [bool] WordSame([string] $a, [string] $b) {
        if ($a -eq '' -or $b -eq '') { return $false }
        if ($a -ceq $b) { return $true }

        $short = $a
        $long  = $b
        if ($a.Length -gt $b.Length) { $short = $b; $long = $a }

        if ($short.Length -ge 3 -and $long.StartsWith($short, [StringComparison]::Ordinal)) {
            return $true
        }
        # an abbreviation: the short word's letters appear in order in the long one
        if ($short.Length -ge 2 -and $long.Length -le 10 -and $short.Substring(0, 1) -ceq $long.Substring(0, 1)) {
            $matched = 0
            foreach ($letter in $long.ToCharArray()) {
                if ($matched -lt $short.Length -and ([string]$letter) -ceq $short.Substring($matched, 1)) {
                    $matched++
                }
            }
            return ($matched -ge $short.Length)
        }
        return $false
    }

    # Same Live Captions line, maybe polished since (used to tell that the window scrolled).
    static [bool] LineSame([string] $a, [string] $b) {
        if ($a -ceq $b) { return $true }

        $wordsA = @([CaptionText]::Words($a))
        $wordsB = @([CaptionText]::Words($b))
        if ($wordsA.Count -lt 3 -or $wordsB.Count -lt 3) { return $false }   # short lines must match exactly

        if ($b.StartsWith($a, [StringComparison]::Ordinal) -or
            $a.StartsWith($b, [StringComparison]::Ordinal)) { return $true } # it only grew

        $hits = 0
        $used = @{}
        foreach ($x in $wordsA) {
            for ($j = 0; $j -lt $wordsB.Count; $j++) {
                if (-not $used.ContainsKey($j) -and [CaptionText]::WordSame($x.Norm, $wordsB[$j].Norm)) {
                    $used[$j] = $true
                    $hits++
                    break
                }
            }
        }
        return ((2.0 * $hits / ($wordsA.Count + $wordsB.Count)) -ge 0.6)
    }

    # How many lines at the end of `previous` are the same lines at the start of `current`
    # (the Live Captions window scrolled by the rest).
    static [int] SuffixPrefixOverlap([string[]] $previous, [string[]] $current) {
        $count = [Math]::Min($previous.Count, $current.Count)
        while ($count -gt 0) {
            $allSame = $true
            for ($i = 0; $i -lt $count; $i++) {
                if (-not [CaptionText]::LineSame($previous[$previous.Count - $count + $i], $current[$i])) {
                    $allSame = $false
                    break
                }
            }
            if ($allSame) { return $count }
            $count--
        }
        return 0
    }

    # Where the new words in `cur` start, compared with what the line was (`prev`).
    static [NewWords] FindNewWords([string] $prev, [string] $cur) {
        if ($prev -eq '') {
            return [NewWords]::new([CaptionText]::WordAt($cur, 1), 'added')
        }
        if ($cur.StartsWith($prev, [StringComparison]::Ordinal)) {          # the usual case: it only grew
            return [NewWords]::new([CaptionText]::WordAt($cur, $prev.Length + 1), 'added')
        }

        $prevWords = @([CaptionText]::Words($prev))
        $curWords  = @([CaptionText]::Words($cur))
        $np        = $prevWords.Count
        if ($np -eq 0) {
            $first = 0
            if ($curWords.Count -gt 0) { $first = $curWords[0].Pos }
            return [NewWords]::new($first, 'added')
        }

        # Find where the line used to end: its last word (with the word before it) in the new
        # line, nearest to where it was. Its last 1-2 words may have been corrected too.
        for ($corrected = 0; $corrected -lt [Math]::Min(3, $np); $corrected++) {
            $e    = $np - $corrected                     # 1-based index of the word we look for
            $best = 0
            for ($j = 1; $j -le $curWords.Count; $j++) {
                if (-not [CaptionText]::WordSame($prevWords[$e - 1].Norm, $curWords[$j - 1].Norm)) { continue }
                if ($e -gt 1 -and -not ($j -gt 1 -and
                        [CaptionText]::WordSame($prevWords[$e - 2].Norm, $curWords[$j - 2].Norm))) { continue }
                if ($best -eq 0 -or [Math]::Abs($j - $e) -lt [Math]::Abs($best - $e)) { $best = $j }
            }
            if ($best -gt 0) {
                $n = $best + 1 + $corrected              # skip the words that replaced the corrected ones
                if ($n -le $curWords.Count) {
                    return [NewWords]::new($curWords[$n - 1].Pos, 'corrected+added')
                }
                return [NewWords]::new(0, 'corrected')
            }
        }

        $extra = $curWords.Count - $np                   # clearly longer: the extra words at the end are new
        if ($extra -ge 2) {
            return [NewWords]::new($curWords[$np].Pos, 'unaligned')
        }
        return [NewWords]::new(0, 'unaligned')
    }
}

#endregion

#region Transcript model ------------------------------------------------------

class CaptionLine {
    [string] $Text
    [bool]   $IsBaseline = $false     # text that was already on screen before the session began

    CaptionLine([string] $text) {
        $this.Text = $text
    }
}

# One speech turn: the lines spoken before a pause.
class Bubble {
    [System.Collections.ArrayList] $Lines

    Bubble() {
        $this.Lines = [System.Collections.ArrayList]::new()
    }

    [string] GetText() {
        $parts = [System.Collections.ArrayList]::new()
        foreach ($line in $this.Lines) {
            if ($line.Text -ne '') { [void]$parts.Add($line.Text) }
        }
        return ($parts -join ' ')
    }
}

# Remembers, for one Live Captions line of the last snapshot, which transcript line it
# belongs to and which leading part of it (Owner) belongs to an earlier transcript line.
class SnapshotEntry {
    [CaptionLine] $Entry
    [string]      $Owner

    SnapshotEntry([CaptionLine] $entry, [string] $owner) {
        $this.Entry = $entry
        $this.Owner = $owner
    }
}

# Turns successive snapshots of the Live Captions window into bubbles.
#
# Live Captions shows a window of lines that scrolls up as people talk, and it rewrites
# lines it already showed (punctuation, capitals, "twenty three" -> "23") even seconds
# later. Only words added at the end are new speech; a rewrite just updates the words we
# already have. After NewTurnMs without any change, the next new words start a new bubble.
class TranscriptBuilder {
    [System.Collections.ArrayList] $Bubbles
    hidden [Clock]                 $Clock
    hidden [int]                   $NewTurnMs
    hidden [string[]]              $SnapshotLines
    hidden [System.Collections.ArrayList] $SnapshotMap
    hidden [Bubble]                $ActiveBubble
    hidden [long]                  $LastChangeMs

    TranscriptBuilder([Clock] $clock, [int] $newTurnMs) {
        $this.Clock     = $clock
        $this.NewTurnMs = $newTurnMs
        $this.ResetState()
    }

    # Forget the transcript and treat the lines now on screen as already-seen history, so a
    # new call never picks up the previous call's visible text.
    [void] StartNewSession([string[]] $visibleLines) {
        $this.ResetState()
        $map = [System.Collections.ArrayList]::new()
        foreach ($text in $visibleLines) {
            $placeholder = [CaptionLine]::new('')
            $placeholder.IsBaseline = $true
            [void]$map.Add([SnapshotEntry]::new($placeholder, $text))
        }
        $this.SnapshotMap   = $map
        $this.SnapshotLines = [string[]]$visibleLines.Clone()
        if ($visibleLines.Count -gt 0) { $this.LastChangeMs = $this.Clock.NowMs() }
    }

    # Feed the lines of the latest changed snapshot.
    [void] Update([string[]] $lines) {
        if ($lines.Count -eq 0) { return }
        $now = $this.Clock.NowMs()

        if ($this.SnapshotLines.Count -eq 0) {
            $this.AddFirstBubble($lines, $now)
            return
        }

        $isNewTurn = ($now - $this.LastChangeMs) -ge $this.NewTurnMs
        $prevLines = $this.SnapshotLines
        $prevMap   = $this.SnapshotMap

        # Did the window scroll? The top lines now are the bottom lines before.
        $overlap = [CaptionText]::SuffixPrefixOverlap($prevLines, $lines)
        $hasRollingWindow = ($overlap -gt 0) -and
            ($overlap -lt [Math]::Min($prevLines.Count, $lines.Count)) -and
            (($lines.Count -le $prevLines.Count) -or -not [CaptionText]::LineSame($prevLines[0], $lines[0]))

        $curMap      = [System.Collections.ArrayList]::new()
        $sharedCount = [Math]::Min($lines.Count, $prevLines.Count)
        $oldStart    = 0
        if ($hasRollingWindow) {
            $sharedCount = $overlap
            $oldStart    = $prevLines.Count - $overlap
        }

        for ($index = 0; $index -lt $sharedCount; $index++) {
            $oldIndex     = $oldStart + $index
            $previousLine = $prevLines[$oldIndex]
            $entry        = $prevMap[$oldIndex].Entry
            $owner        = $prevMap[$oldIndex].Owner
            $cur          = $lines[$index]
            [void]$curMap.Add([SnapshotEntry]::new($entry, $owner))

            if ($cur -ceq $previousLine) { continue }

            $found = [CaptionText]::FindNewWords($previousLine, $cur)
            $at    = $found.At

            if ($entry.IsBaseline) {                 # a line from before the session
                if ($at -gt 0) {
                    if ($null -eq $this.ActiveBubble -or $isNewTurn) { [void]$this.OpenBubble() }
                    $tail = [CaptionLine]::new($cur.Substring($at - 1).Trim())
                    [void]$this.ActiveBubble.Lines.Add($tail)
                    $entry.IsBaseline = $false
                    $curMap[$index]   = [SnapshotEntry]::new($tail, $cur.Substring(0, $at - 1))
                }
                continue                             # otherwise: only rewritten, ignored
            }

            $lastSharedLine = ($index -eq $sharedCount - 1)
            if ($at -gt 0 -and $found.How -ne 'unaligned' -and
                $lines.Count -le $prevLines.Count -and $lastSharedLine -and $isNewTurn) {
                # After a pause the same line went on: a new bubble with only the new words.
                [void]$this.SetOwned($entry, $owner, $cur.Substring(0, $at - 1))   # its earlier words may have been polished
                $bubble = $this.OpenBubble()
                $tail   = [CaptionLine]::new($cur.Substring($at - 1).Trim())
                [void]$bubble.Lines.Add($tail)
                $curMap[$index] = [SnapshotEntry]::new($tail, $cur.Substring(0, $at - 1))
            }
            else {
                $curMap[$index] = [SnapshotEntry]::new($entry, $this.SetOwned($entry, $owner, $cur))
            }
        }

        # Lines beyond the shared ones are brand new.
        for ($index = $sharedCount; $index -lt $lines.Count; $index++) {
            if ($null -eq $this.ActiveBubble -or ($index -eq $sharedCount -and $isNewTurn)) {
                [void]$this.OpenBubble()
            }
            $entry = [CaptionLine]::new($lines[$index])
            [void]$this.ActiveBubble.Lines.Add($entry)
            [void]$curMap.Add([SnapshotEntry]::new($entry, ''))
        }

        $this.SnapshotLines = [string[]]$lines.Clone()
        $this.SnapshotMap   = $curMap
        $this.LastChangeMs  = $now
    }

    hidden [void] ResetState() {
        $this.Bubbles       = [System.Collections.ArrayList]::new()
        $this.SnapshotLines = [string[]]@()
        $this.SnapshotMap   = [System.Collections.ArrayList]::new()
        $this.ActiveBubble  = $null
        $this.LastChangeMs  = 0
    }

    hidden [void] AddFirstBubble([string[]] $lines, [long] $now) {
        $bubble = $this.OpenBubble()
        $map    = [System.Collections.ArrayList]::new()
        foreach ($text in $lines) {
            $line = [CaptionLine]::new($text)
            [void]$bubble.Lines.Add($line)
            [void]$map.Add([SnapshotEntry]::new($line, ''))
        }
        $this.SnapshotMap   = $map
        $this.SnapshotLines = [string[]]$lines.Clone()
        $this.LastChangeMs  = $now
    }

    hidden [Bubble] OpenBubble() {
        $bubble = [Bubble]::new()
        [void]$this.Bubbles.Add($bubble)
        $this.ActiveBubble = $bubble
        return $bubble
    }

    # Updates a transcript line from the Live Captions line it came from. `owner` is the
    # leading part of that line that belongs to an earlier line. Returns the (re-found) owner.
    hidden [string] SetOwned([CaptionLine] $entry, [string] $owner, [string] $line) {
        if ($owner -eq '') {
            $entry.Text = $line.Trim()
            return ''
        }
        $found = [CaptionText]::FindNewWords($owner, $line)
        if ($found.At -gt 0) {
            $entry.Text = $line.Substring($found.At - 1).Trim()
            return $line.Substring(0, $found.At - 1)
        }
        return $owner                                # can't tell its own words apart: keep them
    }
}

#endregion

#region View ------------------------------------------------------------------

# Where one bubble's text sits inside the transcript box, and what it currently says.
class BubbleSpan {
    [int]    $Start
    [string] $Text

    BubbleSpan([int] $start, [string] $text) {
        $this.Start = $start
        $this.Text  = $text
    }
}

class CaptionWindow {
    hidden [CaptionConfig] $Config
    hidden [CaptionTheme]  $Theme
    hidden [Form]          $Form
    hidden [TextBox]       $LiveBox
    hidden [RichTextBox]   $TranscriptBox
    hidden [Label]         $StatusLabel
    hidden [Font]          $BubbleFont
    hidden [Font]          $SpacerFont
    hidden [System.Collections.ArrayList] $Spans

    CaptionWindow([CaptionConfig] $config, [CaptionTheme] $theme) {
        $this.Config = $config
        $this.Theme  = $theme
        $this.Spans  = [System.Collections.ArrayList]::new()
        $this.Build()
    }

    [void] Render([CaptionSnapshot] $snapshot, [System.Collections.ArrayList] $bubbles) {
        $this.SetStatus($snapshot.StatusMessage, $this.ColorFor($snapshot.State))
        if ($snapshot.Changed) {
            $this.SetLiveText($snapshot.Text)
            $this.SyncBubbles($bubbles)
        }
    }

    [void] ShowError([string] $message) {
        $this.SetStatus("Error: $message", $this.Theme.StatusError)
    }

    # Blocks until the window is closed.
    [void] Run() {
        [Application]::Run($this.Form)
    }

    # --- construction ---

    hidden [void] Build() {
        $window = [Form]::new()
        $window.Text          = $this.Config.WindowTitle
        $window.ClientSize    = [Size]::new($this.Config.WindowWidth, $this.Config.WindowHeight)
        $window.StartPosition = [FormStartPosition]::CenterScreen
        $window.TopMost       = $this.Config.AlwaysOnTop
        $window.BackColor     = $this.Theme.WindowBack
        $window.MinimumSize   = [Size]::new(320, 240)

        $family           = $this.Config.FontFamily
        $this.BubbleFont  = [Font]::new($family, [float]$this.Config.FontSize)
        $this.SpacerFont  = [Font]::new($family, [float]4)

        # The raw text Live Captions shows right now
        $live = [TextBox]::new()
        $live.Multiline   = $true
        $live.ReadOnly    = $true
        $live.ScrollBars  = [ScrollBars]::Vertical
        $live.BorderStyle = [BorderStyle]::None
        $live.BackColor   = $this.Theme.LiveBack
        $live.ForeColor   = $this.Theme.LiveFore
        $live.Font        = [Font]::new($family, [float]($this.Config.FontSize - 2))
        $live.Dock        = [DockStyle]::Top
        $live.Height      = 76

        # The bubbles: one read-only rich text box, so text can be selected and copied
        # across bubbles.
        $transcript = [RichTextBox]::new()
        $transcript.ReadOnly      = $true
        $transcript.BorderStyle   = [BorderStyle]::None
        $transcript.BackColor     = $this.Theme.WindowBack
        $transcript.ForeColor     = $this.Theme.BubbleFore
        $transcript.Font          = $this.BubbleFont
        $transcript.ScrollBars    = [RichTextBoxScrollBars]::Vertical
        $transcript.DetectUrls    = $false
        $transcript.HideSelection = $false       # keep the highlight visible when the window loses focus
        $transcript.Dock          = [DockStyle]::Fill

        $status = [Label]::new()
        $status.Dock      = [DockStyle]::Bottom
        $status.Height    = 24
        $status.TextAlign = [ContentAlignment]::MiddleLeft
        $status.Font      = [Font]::new($family, 9)
        $status.Padding   = [Padding]::new(6, 0, 0, 0)

        # Fill control first, then the edge-docked ones, so docking lays out correctly.
        $window.Controls.Add($transcript)
        $window.Controls.Add($live)
        $window.Controls.Add($status)

        $this.Form          = $window
        $this.LiveBox       = $live
        $this.TranscriptBox = $transcript
        $this.StatusLabel   = $status
    }

    # --- rendering ---

    hidden [void] SetLiveText([string] $text) {
        $this.LiveBox.Text           = ($text -replace "`r?`n", "`r`n")
        $this.LiveBox.SelectionStart = $this.LiveBox.TextLength
        $this.LiveBox.ScrollToCaret()
    }

    # Makes the transcript box match the bubbles, touching only what changed. While the
    # user has text selected (to copy it), the selection stays put and the view does not
    # jump to the newest bubble.
    hidden [void] SyncBubbles([System.Collections.ArrayList] $bubbles) {
        $box      = $this.TranscriptBox
        $selStart = $box.SelectionStart
        $selLen   = $box.SelectionLength

        if ($bubbles.Count -lt $this.Spans.Count) {        # the transcript was reset
            $box.Clear()
            $this.Spans.Clear()
            $selLen = 0
        }

        $touched = $false
        for ($i = 0; $i -lt $bubbles.Count; $i++) {
            $text = $bubbles[$i].GetText()
            if ($i -ge $this.Spans.Count) {
                $this.AppendBubble($text)
                $touched = $true
            }
            elseif ($this.Spans[$i].Text -cne $text) {
                $this.ReplaceBubble($i, $text)
                $touched = $true
            }
        }
        if (-not $touched) { return }

        if ($selLen -gt 0) {
            $box.Select($selStart, $selLen)
        }
        else {
            $box.Select($box.TextLength, 0)
            $box.ScrollToCaret()
        }
    }

    # Layout per bubble: [text] newline, then a tiny spacer line (RichTextBox has no
    # paragraph spacing).
    hidden [void] AppendBubble([string] $text) {
        $box   = $this.TranscriptBox
        $start = $box.TextLength
        $box.Select($start, 0)
        $box.SelectedText = $text + "`n`n"
        $this.FormatBubble($start, $text.Length)
        $this.FormatSpacer($start + $text.Length + 1)
        [void]$this.Spans.Add([BubbleSpan]::new($start, $text))
    }

    hidden [void] ReplaceBubble([int] $index, [string] $text) {
        $box   = $this.TranscriptBox
        $span  = $this.Spans[$index]
        $delta = $text.Length - $span.Text.Length

        $box.Select($span.Start, $span.Text.Length)
        $box.SelectedText = $text
        $span.Text = $text

        for ($j = $index + 1; $j -lt $this.Spans.Count; $j++) {
            $this.Spans[$j].Start += $delta
        }
        $this.FormatBubble($span.Start, $text.Length)
    }

    hidden [void] FormatBubble([int] $start, [int] $length) {
        $box = $this.TranscriptBox
        $box.Select($start, $length)
        $box.SelectionFont        = $this.BubbleFont
        $box.SelectionColor       = $this.Theme.BubbleFore
        $box.SelectionBackColor   = $this.Theme.BubbleBack
        $box.SelectionIndent      = 8
        $box.SelectionRightIndent = 40
    }

    hidden [void] FormatSpacer([int] $position) {
        $box = $this.TranscriptBox
        $box.Select($position, 1)
        $box.SelectionFont        = $this.SpacerFont
        $box.SelectionBackColor   = $this.Theme.WindowBack
        $box.SelectionIndent      = 0
        $box.SelectionRightIndent = 0
    }

    hidden [void] SetStatus([string] $message, [Color] $color) {
        if ($this.StatusLabel.Text -ne $message) { $this.StatusLabel.Text = $message }
        if ($this.StatusLabel.ForeColor -ne $color) { $this.StatusLabel.ForeColor = $color }
    }

    hidden [Color] ColorFor([ConnectionState] $state) {
        switch ($state) {
            ([ConnectionState]::Connected) { return $this.Theme.StatusOk }
            ([ConnectionState]::Error)     { return $this.Theme.StatusError }
            default                        { return $this.Theme.StatusWarn }
        }
        return $this.Theme.StatusWarn   # unreachable; satisfies the "all paths return" rule
    }
}

#endregion

#region Application ------------------------------------------------------------

class CaptionCompanionApp {
    hidden [CaptionConfig]      $Config
    hidden [CaptionMonitor]     $Monitor
    hidden [TranscriptBuilder]  $Transcript
    hidden [CaptionWindow]      $Window
    hidden [Timer]              $Timer

    CaptionCompanionApp(
        [CaptionConfig] $config,
        [CaptionMonitor] $monitor,
        [TranscriptBuilder] $transcript,
        [CaptionWindow] $window
    ) {
        $this.Config     = $config
        $this.Monitor    = $monitor
        $this.Transcript = $transcript
        $this.Window     = $window
        $this.Timer      = [Timer]::new()
    }

    [void] Run() {
        $self = $this   # closures can't see $this reliably inside event handlers
        $this.Timer.Interval = $this.Config.PollIntervalMs
        $this.Timer.Add_Tick({ $self.OnTick() }.GetNewClosure())

        try {
            $this.Timer.Start()
            $this.Window.Run()
        }
        finally {
            $this.Timer.Stop()
            $this.Timer.Dispose()
        }
    }

    [void] OnTick() {
        try {
            $snapshot = $this.Monitor.Poll()
            if ($snapshot.Changed) {
                $this.Transcript.Update([CaptionText]::SplitLines($snapshot.Text))
            }
            $this.Window.Render($snapshot, $this.Transcript.Bubbles)
        }
        catch {
            $this.Window.ShowError($_.Exception.Message)
        }
    }
}

#endregion

#region Entry point (composition root) ----------------------------------------

function Start-CaptionCompanion {
    [CmdletBinding()]
    param()

    [Application]::EnableVisualStyles()

    $config     = [CaptionConfig]::new()
    $monitor    = [CaptionMonitor]::new([LiveCaptionsSource]::new($config))
    $transcript = [TranscriptBuilder]::new([StopwatchClock]::new(), $config.NewTurnMs)
    $window     = [CaptionWindow]::new($config, [CaptionTheme]::new())

    [CaptionCompanionApp]::new($config, $monitor, $transcript, $window).Run()
}

#endregion
