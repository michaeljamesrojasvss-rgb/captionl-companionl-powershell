#Requires -Version 5.1
<#
.SYNOPSIS
    Step 1: the captions window (WinForms) and the loop that feeds it.

.DESCRIPTION
    The view and app classes from the first PowerShell version, unchanged apart from
    where the caption source settings live now (Sources.ps1). Later steps replace this
    file with the full Companion window.
#>

using namespace System.Windows.Forms
using namespace System.Drawing

#region Configuration ---------------------------------------------------------

class CaptionConfig {
    # Source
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
    param(
        [Parameter(Mandatory)] [AppPaths] $Paths
    )

    [Application]::EnableVisualStyles()

    $log        = [CcLog]::new($Paths.LogPath)
    $config     = [CaptionConfig]::new()
    $starter    = [LiveCaptionsStarter]::new($log)
    $monitor    = [CaptionMonitor]::new([LiveCaptionsSource]::new($starter))
    $transcript = [TranscriptBuilder]::new([StopwatchClock]::new(), $config.NewTurnMs)
    $window     = [CaptionWindow]::new($config, [CaptionTheme]::new())

    $log.Write("started (step 1: captions window; native helpers: $([Native]::Ok))")
    [CaptionCompanionApp]::new($config, $monitor, $transcript, $window).Run()
    $log.Write('closed')
}

#endregion
