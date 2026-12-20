#Requires -Version 5.1
<#
.SYNOPSIS
    Data layer: where files live, settings (INI), JSON, the call history and a log.

.DESCRIPTION
    Same files and formats as the AHK app, so a data folder works with both:

        data\call-history.json    { schemaVersion: 1, sessions: [ ... ] }
        data\call-helpers.json    { actions: [ ... ], context: [ ... ] }
        data\live-captions.ini    UTF-16 INI ([Window], [Caller], [Companion] ...)

    Nothing here touches the screen or Windows APIs: testable anywhere PowerShell
    runs (tests\Run-Tests.ps1).

    Data objects are plain case-insensitive ordered dictionaries and ArrayLists (what
    [Json]::Parse returns), so keys this app doesn't know (removedBubbles, chatSpeakers,
    keys a later AHK version adds) are kept as they are when the file is saved again.
#>

#region Time and ids ----------------------------------------------------------

class CcTime {
    # "2026-11-22T14:22:37.386Z" - the format call-history.json uses
    static [string] NowIso() {
        return [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }

    # ISO UTC time -> local time in a .NET format ("MMM d, yyyy h:mm tt"). Unreadable = as given.
    static [string] IsoToLocal([object] $iso, [string] $format) {
        $text = [string]$iso
        $m = [regex]::Match($text, '^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)')
        if (-not $m.Success) { return $text }
        $utc = [DateTime]::new([int]$m.Groups[1].Value, [int]$m.Groups[2].Value, [int]$m.Groups[3].Value,
            [int]$m.Groups[4].Value, [int]$m.Groups[5].Value, [int]$m.Groups[6].Value, [DateTimeKind]::Utc)
        return $utc.ToLocalTime().ToString($format, [Globalization.CultureInfo]::CurrentCulture)
    }

    # True when the ISO time is today on this PC.
    static [bool] IsToday([object] $iso) {
        return ([CcTime]::IsoToLocal($iso, 'yyyy-MM-dd') -eq [DateTime]::Now.ToString('yyyy-MM-dd'))
    }

    static [string] NewId() {
        return [guid]::NewGuid().ToString('N')
    }
}

#endregion

#region Paths ------------------------------------------------------------------

# <root>\CaptionCompanion.ps1, <root>\src\, <root>\data\ (the user's own files, never shipped).
class AppPaths {
    [string] $AppRoot
    [string] $DataDir
    [string] $HistoryPath
    [string] $HelpersPath
    [string] $IniPath
    [string] $LogPath
    [string] $CallerLogPath

    # Files copied (never moved) from an older install's data folder on the first start.
    static [string[]] $ImportNames = @('call-history.json', 'call-helpers.json', 'live-captions.ini')

    AppPaths([string] $root, [string] $dataFolder) {
        $this.AppRoot = $root
        $dir = $dataFolder
        if ([string]::IsNullOrWhiteSpace($dir)) { $dir = Join-Path $root 'data' }
        $this.DataDir       = $dir
        $this.HistoryPath   = Join-Path $dir 'call-history.json'
        $this.HelpersPath   = Join-Path $dir 'call-helpers.json'
        $this.IniPath       = Join-Path $dir 'live-captions.ini'
        $this.LogPath       = Join-Path $dir 'companion.log'
        $this.CallerLogPath = Join-Path $dir 'caller-debug.log'
    }

    [void] EnsureDataDir() {
        [void][IO.Directory]::CreateDirectory($this.DataDir)
    }

    # A brand-new data folder starts with the AHK install's history, helpers and settings
    # (copied, so the AHK app keeps its own). Returns what was copied.
    [string[]] ImportFrom([string] $oldDataDir) {
        $copied = [System.Collections.ArrayList]::new()
        if ([string]::IsNullOrWhiteSpace($oldDataDir) -or -not [IO.Directory]::Exists($oldDataDir)) {
            return [string[]]@()
        }
        if ([IO.Path]::GetFullPath($oldDataDir).TrimEnd('\', '/') -eq [IO.Path]::GetFullPath($this.DataDir).TrimEnd('\', '/')) {
            return [string[]]@()
        }
        foreach ($name in [AppPaths]::ImportNames) {
            $src  = Join-Path $oldDataDir $name
            $dest = Join-Path $this.DataDir $name
            if ([IO.File]::Exists($src) -and -not [IO.File]::Exists($dest)) {
                try {
                    [IO.File]::Copy($src, $dest, $false)
                    [void]$copied.Add($name)
                }
                catch { }
            }
        }
        return [string[]]$copied.ToArray([string])
    }
}

#endregion

#region Log --------------------------------------------------------------------

# One line per event. Never caption, transcript, note or prompt text: only what happened.
class CcLog {
    [string] $Path
    [long]   $MaxBytes = 1000000

    CcLog([string] $path) {
        $this.Path = $path
    }

    [void] Write([string] $line) {
        if ([string]::IsNullOrEmpty($this.Path)) { return }
        try {
            $info = [IO.FileInfo]::new($this.Path)
            if ($info.Exists -and $info.Length -gt $this.MaxBytes) {
                [IO.File]::Copy($this.Path, $this.Path + '.old', $true)
                [IO.File]::Delete($this.Path)
            }
            $stamp = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
            [IO.File]::AppendAllText($this.Path, "$stamp  $line`r`n", [Text.UTF8Encoding]::new($false))
        }
        catch { }
    }
}

#endregion

#region INI settings -----------------------------------------------------------

# Reads and writes live-captions.ini the way AutoHotkey's IniRead/IniWrite do
# (UTF-16 LE with BOM when it writes; reads any encoding with a BOM, else UTF-8).
# Sections and keys are case-insensitive; other sections and keys are kept.
class IniFile {
    [string] $Path
    hidden [System.Collections.Specialized.OrderedDictionary] $Sections

    IniFile([string] $path) {
        $this.Path = $path
        $this.Reload()
    }

    [void] Reload() {
        $this.Sections = [IniFile]::NewDict()
        if (-not [IO.File]::Exists($this.Path)) { return }
        $text = [IO.File]::ReadAllText($this.Path)        # detects the BOM (the AHK file is UTF-16)
        $current = $null
        foreach ($raw in [regex]::Split($text, '\r\n|\n|\r')) {
            $line = $raw.Trim()
            if ($line -eq '' -or $line.StartsWith(';')) { continue }
            if ($line.StartsWith('[') -and $line.EndsWith(']')) {
                $name = $line.Substring(1, $line.Length - 2).Trim()
                if (-not $this.Sections.Contains($name)) { $this.Sections[$name] = [IniFile]::NewDict() }
                $current = $this.Sections[$name]
                continue
            }
            $eq = $line.IndexOf('=')
            if ($eq -le 0 -or $null -eq $current) { continue }
            $current[$line.Substring(0, $eq).Trim()] = $line.Substring($eq + 1)
        }
    }

    [string] Get([string] $section, [string] $key, [string] $default) {
        if ($this.Sections.Contains($section)) {
            $s = $this.Sections[$section]
            if ($s.Contains($key)) { return [string]$s[$key] }
        }
        return $default
    }

    [int] GetInt([string] $section, [string] $key, [int] $default) {
        $value = 0
        if ([int]::TryParse($this.Get($section, $key, ''), [ref]$value)) { return $value }
        return $default
    }

    [bool] GetBool([string] $section, [string] $key, [bool] $default) {
        $d = '0'
        if ($default) { $d = '1' }
        return ($this.Get($section, $key, $d).Trim() -eq '1')
    }

    [bool] Has([string] $section, [string] $key) {
        return ($this.Sections.Contains($section) -and $this.Sections[$section].Contains($key))
    }

    [void] Set([string] $section, [string] $key, [object] $value) {
        $text = [string]$value
        if ($value -is [bool]) {
            $text = '0'
            if ($value) { $text = '1' }
        }
        if (-not $this.Sections.Contains($section)) { $this.Sections[$section] = [IniFile]::NewDict() }
        if ($this.Sections[$section].Contains($key) -and [string]$this.Sections[$section][$key] -ceq $text) { return }
        $this.Sections[$section][$key] = $text
        $this.Save()
    }

    hidden [void] Save() {
        $sb = [Text.StringBuilder]::new()
        foreach ($name in $this.Sections.Keys) {
            [void]$sb.Append('[').Append($name).Append("]`r`n")
            $s = $this.Sections[$name]
            foreach ($key in $s.Keys) { [void]$sb.Append($key).Append('=').Append($s[$key]).Append("`r`n") }
        }
        try {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($this.Path))
            $tmp = $this.Path + '.tmp'
            [IO.File]::WriteAllText($tmp, $sb.ToString(), [Text.Encoding]::Unicode)
            if ([IO.File]::Exists($this.Path)) { [IO.File]::Replace($tmp, $this.Path, [System.Management.Automation.Language.NullString]::Value) }
            else { [IO.File]::Move($tmp, $this.Path) }
        }
        catch { }
    }

    hidden static [System.Collections.Specialized.OrderedDictionary] NewDict() {
        return [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
    }
}

#endregion

#region JSON -----------------------------------------------------------------

# A small JSON reader/writer that behaves the same on Windows PowerShell 5.1 and 7:
#   * objects -> case-insensitive ordered dictionaries, arrays -> ArrayList
#   * strings stay strings (ConvertFrom-Json in PowerShell 7 turns ISO times into dates)
#   * no depth limits or single-item-array surprises (ConvertTo-Json)
class Json {
    static [regex] $TokenRegex = [regex]::new(
        '"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null|[{}\[\]:,]',
        [Text.RegularExpressions.RegexOptions]::Compiled)

    static [object] Parse([string] $text) {
        $reader = [JsonReader]::new($text)
        return $reader.ReadDocument()
    }

    static [string] Stringify([object] $value) {
        $sb = [Text.StringBuilder]::new()
        [Json]::WriteValue($sb, $value)
        return $sb.ToString()
    }

    static [System.Collections.Specialized.OrderedDictionary] NewObject() {
        return [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
    }

    static [void] WriteValue([Text.StringBuilder] $sb, [object] $value) {
        if ($null -eq $value) { [void]$sb.Append('null'); return }
        if ($value -is [string]) { [Json]::WriteString($sb, $value); return }
        if ($value -is [bool]) {
            if ($value) { [void]$sb.Append('true') } else { [void]$sb.Append('false') }
            return
        }
        if ($value -is [int] -or $value -is [long] -or $value -is [Int16] -or $value -is [byte] -or
            $value -is [UInt32] -or $value -is [UInt64] -or $value -is [decimal]) {
            [void]$sb.Append(([IFormattable]$value).ToString($null, [Globalization.CultureInfo]::InvariantCulture))
            return
        }
        if ($value -is [double] -or $value -is [single]) {
            [void]$sb.Append(([double]$value).ToString('R', [Globalization.CultureInfo]::InvariantCulture))
            return
        }
        if ($value -is [DateTime]) {
            [Json]::WriteString($sb, ([DateTime]$value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",
                [Globalization.CultureInfo]::InvariantCulture))
            return
        }
        if ($value -is [Collections.IDictionary]) {
            [void]$sb.Append('{')
            $first = $true
            foreach ($key in $value.Keys) {
                if (-not $first) { [void]$sb.Append(',') }
                $first = $false
                [Json]::WriteString($sb, [string]$key)
                [void]$sb.Append(':')
                [Json]::WriteValue($sb, $value[$key])
            }
            [void]$sb.Append('}')
            return
        }
        if ($value -is [Collections.IEnumerable]) {
            [void]$sb.Append('[')
            $first = $true
            foreach ($item in $value) {
                if (-not $first) { [void]$sb.Append(',') }
                $first = $false
                [Json]::WriteValue($sb, $item)
            }
            [void]$sb.Append(']')
            return
        }
        if ($value -is [Management.Automation.PSCustomObject]) {
            $d = [Json]::NewObject()
            foreach ($p in $value.PSObject.Properties) { $d[$p.Name] = $p.Value }
            [Json]::WriteValue($sb, $d)
            return
        }
        [Json]::WriteString($sb, [string]$value)
    }

    static [void] WriteString([Text.StringBuilder] $sb, [string] $s) {
        [void]$sb.Append('"')
        if ($s.IndexOfAny([Json]::EscapeChars) -lt 0 -and -not [Json]::HasControl($s)) {
            [void]$sb.Append($s)
        }
        else {
            foreach ($ch in $s.ToCharArray()) {
                $code = [int]$ch
                switch ($code) {
                    0x22 { [void]$sb.Append('\"'); break }
                    0x5C { [void]$sb.Append('\\'); break }
                    0x0A { [void]$sb.Append('\n'); break }
                    0x0D { [void]$sb.Append('\r'); break }
                    0x09 { [void]$sb.Append('\t'); break }
                    default {
                        if ($code -lt 0x20 -or $code -eq 0x2028 -or $code -eq 0x2029) {
                            [void]$sb.Append('\u').Append($code.ToString('x4'))
                        }
                        else { [void]$sb.Append($ch) }
                    }
                }
            }
        }
        [void]$sb.Append('"')
    }

    static [char[]] $EscapeChars = [char[]]@([char]0x22, [char]0x5C, [char]0x2028, [char]0x2029)

    hidden static [bool] HasControl([string] $s) {
        foreach ($ch in $s.ToCharArray()) {
            if ([int]$ch -lt 0x20) { return $true }
        }
        return $false
    }
}

class JsonReader {
    hidden [string] $Text
    hidden [Text.RegularExpressions.MatchCollection] $Tokens
    hidden [int] $Pos = 0

    JsonReader([string] $text) {
        $this.Text   = $text
        $this.Tokens = [Json]::TokenRegex.Matches($text)
    }

    [object] ReadDocument() {
        $this.CheckGaps()
        if ($this.Tokens.Count -eq 0) { throw 'The JSON text is empty.' }
        $value = $this.ReadValue()
        if ($this.Pos -lt $this.Tokens.Count) { throw "Unexpected text after the JSON value at character $($this.Tokens[$this.Pos].Index)." }
        return $value
    }

    # Anything between tokens must be white space, otherwise the file is damaged.
    hidden [void] CheckGaps() {
        $end = 0
        $src = $this.Text
        if ($src.Length -gt 0 -and $src[0] -eq [char]0xFEFF) { $end = 1 }
        foreach ($t in $this.Tokens) {
            if ($t.Index -gt $end -and -not [string]::IsNullOrWhiteSpace($src.Substring($end, $t.Index - $end))) {
                throw "The JSON text is damaged near character $end."
            }
            $end = $t.Index + $t.Length
        }
        if ($end -lt $src.Length -and -not [string]::IsNullOrWhiteSpace($src.Substring($end))) {
            throw "The JSON text is damaged near character $end."
        }
    }

    hidden [string] Next() {
        if ($this.Pos -ge $this.Tokens.Count) { throw 'The JSON text ends too early.' }
        $t = $this.Tokens[$this.Pos].Value
        $this.Pos++
        return $t
    }

    hidden [string] Peek() {
        if ($this.Pos -ge $this.Tokens.Count) { throw 'The JSON text ends too early.' }
        return $this.Tokens[$this.Pos].Value
    }

    hidden [object] ReadValue() {
        $t = $this.Next()
        $c = $t[0]
        if ($c -eq '{') { return $this.ReadObject() }
        if ($c -eq '[') { return $this.ReadArray() }
        if ($c -eq '"') { return [JsonReader]::Unescape($t) }
        if ($t -ceq 'true') { return $true }
        if ($t -ceq 'false') { return $false }
        if ($t -ceq 'null') { return $null }
        if ($c -eq '-' -or [char]::IsDigit($c)) { return [JsonReader]::ToNumber($t) }
        throw "Unexpected '$t' in the JSON text."
    }

    hidden [object] ReadObject() {
        $d = [Json]::NewObject()
        if ($this.Peek() -eq '}') { [void]$this.Next(); return $d }
        while ($true) {
            $k = $this.Next()
            if ($k[0] -ne '"') { throw "Expected a name in the JSON text, found '$k'." }
            if ($this.Next() -ne ':') { throw "Expected ':' in the JSON text." }
            $d[[JsonReader]::Unescape($k)] = $this.ReadValue()
            $sep = $this.Next()
            if ($sep -eq '}') { break }
            if ($sep -ne ',') { throw "Expected ',' or '}' in the JSON text, found '$sep'." }
        }
        return $d
    }

    hidden [object] ReadArray() {
        $list = [System.Collections.ArrayList]::new()
        if ($this.Peek() -eq ']') { [void]$this.Next(); return $list }
        while ($true) {
            [void]$list.Add($this.ReadValue())
            $sep = $this.Next()
            if ($sep -eq ']') { break }
            if ($sep -ne ',') { throw "Expected ',' or ']' in the JSON text, found '$sep'." }
        }
        return $list
    }

    static [object] ToNumber([string] $t) {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        if ($t -notmatch '[.eE]') {
            $l = [long]0
            if ([long]::TryParse($t, [Globalization.NumberStyles]::Integer, $inv, [ref]$l)) {
                if ($l -ge [int]::MinValue -and $l -le [int]::MaxValue) { return [int]$l }
                return $l
            }
        }
        return [double]::Parse($t, $inv)
    }

    static [string] Unescape([string] $token) {
        $inner = $token.Substring(1, $token.Length - 2)
        if ($inner.IndexOf([char]0x5C) -lt 0) { return $inner }
        $sb = [Text.StringBuilder]::new($inner.Length)
        $i = 0
        $n = $inner.Length
        while ($i -lt $n) {
            $ch = $inner[$i]
            if ($ch -ne [char]0x5C -or $i + 1 -ge $n) { [void]$sb.Append($ch); $i++; continue }
            $e = $inner[$i + 1]
            switch -CaseSensitive ([string]$e) {
                'n' { [void]$sb.Append([char]10); break }
                'r' { [void]$sb.Append([char]13); break }
                't' { [void]$sb.Append([char]9); break }
                'b' { [void]$sb.Append([char]8); break }
                'f' { [void]$sb.Append([char]12); break }
                'u' {
                    if ($i + 6 -le $n) {
                        [void]$sb.Append([char][Convert]::ToInt32($inner.Substring($i + 2, 4), 16))
                        $i += 4
                    }
                    break
                }
                default { [void]$sb.Append($e) }
            }
            $i += 2
        }
        return $sb.ToString()
    }
}

#endregion

#region Call history ------------------------------------------------------------

# One call in call-history.json, as the AHK app writes it:
#   id, startedAtUtc, endedAtUtc (null while live), transcriptLines[], chatBubbles[],
#   preparedPrompts[{createdAtUtc, helperId, helperLabel}], agentNotes, caller{number,
#   name, source, detectedAtUtc}, and maybe removedBubbles[] / chatSpeakers[] (kept as is).
class CallSession {
    static [System.Collections.Specialized.OrderedDictionary] Create() {
        $s = [Json]::NewObject()
        $s['id']              = [CcTime]::NewId()
        $s['startedAtUtc']    = [CcTime]::NowIso()
        $s['endedAtUtc']      = $null
        $s['transcriptLines'] = [System.Collections.ArrayList]::new()
        $s['chatBubbles']     = [System.Collections.ArrayList]::new()
        $s['preparedPrompts'] = [System.Collections.ArrayList]::new()
        $s['agentNotes']      = ''
        return $s
    }

    static [string] Get([Collections.IDictionary] $s, [string] $key) {
        if ($null -ne $s -and $s.Contains($key) -and $null -ne $s[$key]) { return [string]$s[$key] }
        return ''
    }

    static [int] CountOf([Collections.IDictionary] $s, [string] $key) {
        if ($null -ne $s -and $s.Contains($key) -and $s[$key] -is [Collections.IList]) { return $s[$key].Count }
        return 0
    }

    static [bool] IsLive([Collections.IDictionary] $s) {
        return ($null -eq $s['endedAtUtc'])
    }

    static [bool] IsEmpty([Collections.IDictionary] $s) {
        return ([CallSession]::CountOf($s, 'transcriptLines') -eq 0 -and
                [CallSession]::CountOf($s, 'preparedPrompts') -eq 0 -and
                [CallSession]::CountOf($s, 'removedBubbles') -eq 0 -and
                [CallSession]::Get($s, 'agentNotes').Trim() -eq '')
    }

    # "Caller number: ...`nCaller ID name: ..." for {{caller}}, "" when no caller is known.
    static [string] CallerPromptText([Collections.IDictionary] $s) {
        if ($null -eq $s -or -not $s.Contains('caller') -or $s['caller'] -isnot [Collections.IDictionary]) { return '' }
        $c = $s['caller']
        $parts = [System.Collections.ArrayList]::new()
        if ([CallSession]::Get($c, 'number') -ne '') { [void]$parts.Add('Caller number: ' + $c['number']) }
        if ([CallSession]::Get($c, 'name') -ne '')   { [void]$parts.Add('Caller ID name: ' + $c['name']) }
        return ($parts -join "`n")
    }

    static [string] CallerLabel([Collections.IDictionary] $s) {
        if ($null -eq $s -or -not $s.Contains('caller') -or $s['caller'] -isnot [Collections.IDictionary]) { return '' }
        $c = $s['caller']
        $t = ([CallSession]::Get($c, 'number') + '  ' + [CallSession]::Get($c, 'name')).Trim()
        if ($t -eq '') { return '' }
        return "  $([char]0x00B7)  " + [char]::ConvertFromUtf32(0x1F4DE) + " $t"
    }

    static [string] Title([Collections.IDictionary] $s) {
        if ([CallSession]::IsLive($s)) { return 'Current call' + [CallSession]::CallerLabel($s) }
        return [CcTime]::IsoToLocal($s['startedAtUtc'], 'MMM d, yyyy h:mm tt') + [CallSession]::CallerLabel($s)
    }

    static [string] Summary([Collections.IDictionary] $s) {
        $dot = " $([char]0x00B7) "
        $end = 'In progress'
        if (-not [CallSession]::IsLive($s)) { $end = 'Ended ' + [CcTime]::IsoToLocal($s['endedAtUtc'], 'h:mm tt') }
        $text = $end + $dot + [CallSession]::CountOf($s, 'transcriptLines') + ' transcript line(s)' +
                $dot + [CallSession]::CountOf($s, 'preparedPrompts') + ' prompt(s)'
        $removed = [CallSession]::CountOf($s, 'removedBubbles')
        if ($removed -gt 0) { $text += $dot + $removed + ' deleted bubble(s)' }
        return $text
    }

    # What the Call history window shows (and "Copy details" copies).
    static [string] Details([Collections.IDictionary] $s) {
        $sections = [System.Collections.ArrayList]::new()
        [void]$sections.Add('TRANSCRIPT')
        $lines = @($s['transcriptLines'])
        if ($lines.Count -eq 0) { [void]$sections.Add('No caption text was captured.') }
        else { [void]$sections.Add(($lines -join "`r`n")) }

        $notes = [CallSession]::Get($s, 'agentNotes')
        if ($notes.Trim() -ne '') {
            [void]$sections.Add('VERIFIED INFO / CALL UPDATES')
            [void]$sections.Add($notes)
        }

        $callerText = [CallSession]::CallerPromptText($s)
        if ($callerText -ne '') {
            [void]$sections.Add('CALLER')
            [void]$sections.Add(($callerText -replace "`n", "`r`n"))
        }

        $bubbles = @($s['chatBubbles'])
        if ($bubbles.Count -gt 0) {
            [void]$sections.Add('CHAT GROUPS')
            [void]$sections.Add(($bubbles -join "`r`n`r`n"))
        }

        $prompts = @($s['preparedPrompts'])
        if ($prompts.Count -gt 0) {
            [void]$sections.Add('PREPARED PROMPTS')
            foreach ($p in $prompts) {
                if ($p -isnot [Collections.IDictionary]) { continue }
                [void]$sections.Add('[' + [CcTime]::IsoToLocal($p['createdAtUtc'], 'h:mm:ss tt') + '] ' + [CallSession]::Get($p, 'helperLabel'))
                if ([CallSession]::Get($p, 'prompt').Trim() -ne '') { [void]$sections.Add($p['prompt']) }   # old calls only
            }
        }
        return ($sections -join "`r`n`r`n")
    }
}

# Loads, checks, repairs and saves call-history.json. Same safety rules as the AHK app:
#   * a file that can't be read is never overwritten: it is renamed to
#     call-history.broken-<time>.json and the newest safety copy that reads is restored
#   * call-history.good.json / good-prev.json are kept after every good load and finished call
#   * every save goes to a temp file, is forced to disk, then swapped in
#   * when a broken file can't even be set aside, nothing is saved (Available = $false)
class HistoryStore {
    [string] $Path
    [string] $Dir
    [System.Collections.Specialized.OrderedDictionary] $Doc
    [bool]   $Available = $true
    [string] $LoadError = ''
    [string] $Notice = ''          # something the user should be told after loading (a restore)
    [long]   $MaxBytes = 50MB
    hidden [hashtable] $Cache      # session id -> its JSON (finished calls; for fast saves)
    hidden [DateTime]  $CacheSince
    hidden [CcLog]     $Log

    HistoryStore([string] $path, [CcLog] $log) {
        $this.Path = $path
        $this.Dir  = [IO.Path]::GetDirectoryName($path)
        $this.Log  = $log
        $this.Doc  = [HistoryStore]::NewDoc()
        $this.Cache = @{}
        $this.CacheSince = [DateTime]::UtcNow
    }

    static [System.Collections.Specialized.OrderedDictionary] NewDoc() {
        $d = [Json]::NewObject()
        $d['schemaVersion'] = 1
        $d['sessions'] = [System.Collections.ArrayList]::new()
        return $d
    }

    [System.Collections.ArrayList] Sessions() {
        return $this.Doc['sessions']
    }

    static [void] Validate([object] $doc) {
        if ($doc -isnot [Collections.IDictionary]) { throw 'The history root must be an object.' }
        if (-not $doc.Contains('schemaVersion') -or [string]$doc['schemaVersion'] -ne '1') { throw 'Call history schema version is not supported.' }
        if (-not $doc.Contains('sessions') -or $doc['sessions'] -isnot [Collections.IList]) { throw 'Call history is missing its sessions list.' }
        $ids = @{}
        foreach ($s in $doc['sessions']) {
            if ($s -isnot [Collections.IDictionary] -or -not $s.Contains('id') -or ([string]$s['id']).Trim() -eq '' -or $ids.ContainsKey([string]$s['id'])) {
                throw 'Call history contains an empty or duplicate session ID.'
            }
            $ids[[string]$s['id']] = $true
            foreach ($key in 'transcriptLines', 'chatBubbles', 'preparedPrompts') {
                if (-not $s.Contains($key) -or $s[$key] -isnot [Collections.IList]) { throw "Session '$($s['id'])' is missing its $key list." }
            }
            if (-not $s.Contains('startedAtUtc')) { throw "Session '$($s['id'])' has no start time." }
        }
    }

    [System.Collections.Specialized.OrderedDictionary] ReadFile([string] $path) {
        if ([IO.FileInfo]::new($path).Length -gt $this.MaxBytes) { throw 'Call history file exceeds the 50 MB safety limit.' }
        $parsed = [Json]::Parse([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8))
        [HistoryStore]::Validate($parsed)
        return $parsed
    }

    [void] Load() {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $this.Notice = ''
        if (-not [IO.File]::Exists($this.Path)) {
            $this.Doc = [HistoryStore]::NewDoc()
            return
        }
        try {
            $this.Doc = $this.ReadFile($this.Path)
        }
        catch {
            $this.Doc = $this.RestoreBroken($_.Exception.Message)
            if (-not $this.Available) { return }
        }

        $repaired = $false
        # Older history kept the full text of every prepared prompt (most of the file).
        if ($this.StripPrompts() -gt 0) {
            try { [IO.File]::Copy($this.Path, (Join-Path $this.Dir 'call-history.with-prompts.json'), $false) } catch { }
            $repaired = $true
        }
        $sessions = $this.Sessions()
        for ($i = $sessions.Count - 1; $i -ge 0; $i--) {
            $s = $sessions[$i]
            if ([CallSession]::IsEmpty($s)) {
                $sessions.RemoveAt($i)                 # an empty call is never kept
                $repaired = $true
            }
            elseif (-not $s.Contains('endedAtUtc') -or $null -eq $s['endedAtUtc']) {
                $s['endedAtUtc'] = [CcTime]::NowIso()  # the app closed during that call
                $repaired = $true
            }
        }
        if ($repaired) { $this.Save($false) }
        $this.KeepGoodCopy()
        $this.Log.Write("history: $($sessions.Count) calls loaded in $($watch.ElapsedMilliseconds) ms")
    }

    hidden [int] StripPrompts() {
        $n = 0
        foreach ($s in $this.Sessions()) {
            foreach ($p in $s['preparedPrompts']) {
                if ($p -is [Collections.IDictionary] -and $p.Contains('prompt')) {
                    $p.Remove('prompt')
                    $n++
                }
            }
        }
        return $n
    }

    hidden [System.Collections.Specialized.OrderedDictionary] RestoreBroken([string] $reason) {
        $broken = Join-Path $this.Dir ('call-history.broken-' + [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '.json')
        try {
            [IO.File]::Move($this.Path, $broken)
        }
        catch {
            # Can't set it aside: leave it exactly as it is and never save over it.
            $this.Available = $false
            $this.LoadError = $reason
            $this.Notice = "Call history could not be loaded, so new calls will NOT be saved:`n$reason"
            $this.Log.Write("history: unreadable and could not be set aside: $reason")
            return [HistoryStore]::NewDoc()
        }
        foreach ($name in 'call-history.good.json', 'call-history.good-prev.json', 'call-history.backup.json') {
            $src = Join-Path $this.Dir $name
            if (-not [IO.File]::Exists($src)) { continue }
            try {
                $restored = $this.ReadFile($src)
                [IO.File]::Copy($src, $this.Path, $true)
                $this.Notice = "Your call history file was damaged and couldn't be read:`n$reason`n`n" +
                    "It was restored from the safety copy $name (calls made after that copy may be missing).`n`n" +
                    "The damaged file was kept as:`n$broken"
                $this.Log.Write("history: damaged, restored from $name")
                return $restored
            }
            catch { }
        }
        $this.Notice = "Your call history file was damaged and couldn't be read:`n$reason`n`n" +
            "No safety copy was found, so a new empty history was started and new calls are saved again.`n`n" +
            "The damaged file was kept as:`n$broken"
        $this.Log.Write('history: damaged, no safety copy - started a new history')
        return [HistoryStore]::NewDoc()
    }

    # After a good load or a finished call: keep a copy, and the copy before that one.
    [void] KeepGoodCopy() {
        if (-not $this.Available) { return }
        try {
            $info = [IO.FileInfo]::new($this.Path)
            if (-not $info.Exists -or $info.Length -lt 10) { return }
            $good = Join-Path $this.Dir 'call-history.good.json'
            $goodInfo = [IO.FileInfo]::new($good)
            if ($goodInfo.Exists -and $goodInfo.Length -eq $info.Length -and $goodInfo.LastWriteTimeUtc -eq $info.LastWriteTimeUtc) { return }
            if ($goodInfo.Exists) { [IO.File]::Copy($good, (Join-Path $this.Dir 'call-history.good-prev.json'), $true) }
            [IO.File]::Copy($this.Path, $good, $true)
        }
        catch { }
    }

    # A copy from just before a destructive change (discard, delete), to undo a mistake by hand.
    [void] Backup() {
        if (-not $this.Available -or -not [IO.File]::Exists($this.Path)) { return }
        try { [IO.File]::Copy($this.Path, (Join-Path $this.Dir 'call-history.backup.json'), $true) } catch { }
    }

    [System.Collections.Specialized.OrderedDictionary] StartSession() {
        $s = [CallSession]::Create()
        [void]$this.Sessions().Add($s)
        return $s
    }

    [void] Remove([Collections.IDictionary] $session) {
        $sessions = $this.Sessions()
        for ($i = 0; $i -lt $sessions.Count; $i++) {
            if ([object]::ReferenceEquals($sessions[$i], $session)) {
                $sessions.RemoveAt($i)
                break
            }
        }
        $this.Cache.Remove([string]$session['id'])
    }

    # Forget the cached JSON of a call that was changed (its notes, a prompt while reviewing).
    [void] Touch([Collections.IDictionary] $session) {
        if ($null -ne $session) { $this.Cache.Remove([string]$session['id']) }
    }

    # fast = only the live call changed (every caption change): finished calls are written from
    # their cached JSON. A full save (or 2 minutes) empties the cache, so an edit can't be missed.
    [void] Save([bool] $fast) {
        $this.Save($fast, $null)
    }

    [void] Save([bool] $fast, [Collections.IDictionary] $live) {
        if (-not $this.Available) { return }
        if (-not $fast -or ([DateTime]::UtcNow - $this.CacheSince).TotalSeconds -gt 120) {
            $this.Cache = @{}
            $this.CacheSince = [DateTime]::UtcNow
        }
        $sb = [Text.StringBuilder]::new()
        [void]$sb.Append('{')
        $first = $true
        foreach ($key in $this.Doc.Keys) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [Json]::WriteString($sb, [string]$key)
            [void]$sb.Append(':')
            if ($key -ne 'sessions') { [Json]::WriteValue($sb, $this.Doc[$key]); continue }
            [void]$sb.Append("[`n")
            $firstSession = $true
            foreach ($s in $this.Doc['sessions']) {
                if (-not $firstSession) { [void]$sb.Append(",`n") }
                $firstSession = $false
                $id = [string]$s['id']
                $text = $null
                $cacheable = -not [object]::ReferenceEquals($s, $live) -and -not [CallSession]::IsLive($s)
                if ($fast -and $cacheable -and $this.Cache.ContainsKey($id)) { $text = $this.Cache[$id] }
                if ($null -eq $text) {
                    $text = [Json]::Stringify($s)
                    if ($cacheable) { $this.Cache[$id] = $text }
                }
                [void]$sb.Append($text)
            }
            [void]$sb.Append("`n]")
        }
        [void]$sb.Append("}`n")
        [void][IO.Directory]::CreateDirectory($this.Dir)
        [HistoryStore]::WriteDurably((Join-Path $this.Dir ('.call-history.' + [Environment]::TickCount + '.tmp')), $this.Path, $sb.ToString())
    }

    # Temp file, forced onto the disk, size checked, then swapped over the real file. Without
    # the flush a crash or power cut can leave a file of the right size full of empty bytes.
    static [void] WriteDurably([string] $tmp, [string] $path, [string] $text) {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
        try {
            $fs = [IO.FileStream]::new($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, 65536, [IO.FileOptions]::WriteThrough)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush($true)
            }
            finally { $fs.Dispose() }
            if ([IO.FileInfo]::new($tmp).Length -ne $bytes.Length) { throw 'The new copy came out the wrong size, so it was not used.' }
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [System.Management.Automation.Language.NullString]::Value) }
            else { [IO.File]::Move($tmp, $path) }
        }
        catch {
            try { [IO.File]::Delete($tmp) } catch { }
            throw
        }
    }
}

#endregion
