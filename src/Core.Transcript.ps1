#Requires -Version 5.1
<#
.SYNOPSIS
    Caption text helpers and the transcript model (no UI, no Windows APIs).

.DESCRIPTION
    Ported from the AHK app (ProcessSnapshot + Cap*). Live Captions rewrites lines it
    already showed (punctuation, numbers, "road" -> "Rd.") - only words added at the end
    are new speech; a rewrite updates the bubble in place.

    Testable anywhere PowerShell runs: see tests\Run-Tests.ps1.
#>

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

# A clock that only moves when told to (tests).
class ManualClock : Clock {
    [long] $Now = 0

    [long] NowMs() {
        return $this.Now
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

    # Every transcript line in order (what call-history.json keeps as "transcriptLines").
    [string[]] TranscriptLines() {
        $out = [System.Collections.ArrayList]::new()
        foreach ($bubble in $this.Bubbles) {
            foreach ($line in $bubble.Lines) {
                if ($line.Text.Trim() -ne '') { [void]$out.Add($line.Text) }
            }
        }
        return [string[]]$out.ToArray([string])
    }

    # One entry per non-empty bubble (what call-history.json keeps as "chatBubbles").
    [string[]] BubbleTexts() {
        $out = [System.Collections.ArrayList]::new()
        foreach ($bubble in $this.Bubbles) {
            $text = $bubble.GetText()
            if ($text -ne '') { [void]$out.Add($text) }
        }
        return [string[]]$out.ToArray([string])
    }

    [bool] HasContent() {
        foreach ($bubble in $this.Bubbles) {
            if ($bubble.GetText() -ne '') { return $true }
        }
        return $false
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

