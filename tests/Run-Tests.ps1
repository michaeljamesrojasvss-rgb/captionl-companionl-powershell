#Requires -Version 5.1
<#
.SYNOPSIS
    Tests for the parts of Caption Companion that don't need a screen: transcript,
    JSON, history file safety, INI, helpers/prompts, Salesforce links, caller logic.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1

    Exits 0 when every test passes, 1 otherwise. No Pester needed.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'src\Core.Transcript.ps1')
. (Join-Path $root 'src\Core.Data.ps1')
. (Join-Path $root 'src\Core.Calls.ps1')

$script:passed = 0
$script:failed = [System.Collections.ArrayList]::new()

function Test([string] $name, [scriptblock] $body) {
    try {
        & $body
        $script:passed++
    }
    catch {
        [void]$script:failed.Add("$name`n    $($_.Exception.Message)")
    }
}

function Same($expected, $actual, [string] $what = '') {
    if (-not ([string]$expected -ceq [string]$actual)) {
        throw "$what expected <$expected> but got <$actual>"
    }
}

function True($condition, [string] $what) {
    if (-not $condition) { throw "expected: $what" }
}

function New-TempDir {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('cc-test-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    return $dir
}

$log = [CcLog]::new($null)

#region Transcript ---------------------------------------------------------------

Test 'transcript: growing line stays one bubble' {
    $clock = [ManualClock]::new()
    $t = [TranscriptBuilder]::new($clock, 2000)
    $t.Update([string[]]@('Hello'))
    $clock.Now = 500
    $t.Update([string[]]@('Hello there, how are'))
    $clock.Now = 900
    $t.Update([string[]]@('Hello there, how are you?'))
    Same 1 $t.Bubbles.Count 'bubbles'
    Same 'Hello there, how are you?' $t.BubbleTexts()[0]
}

Test 'transcript: a pause starts a new bubble with only the new words' {
    $clock = [ManualClock]::new()
    $t = [TranscriptBuilder]::new($clock, 2000)
    $t.Update([string[]]@('My account number is'))
    $clock.Now = 5000
    $t.Update([string[]]@('My account number is 12345.'))
    Same 2 $t.Bubbles.Count 'bubbles'
    Same 'My account number is' $t.BubbleTexts()[0]
    Same '12345.' $t.BubbleTexts()[1]
}

Test 'transcript: a rewrite updates the bubble, never adds it again' {
    $clock = [ManualClock]::new()
    $t = [TranscriptBuilder]::new($clock, 2000)
    $t.Update([string[]]@('I live on twenty three main road'))
    $clock.Now = 300
    $t.Update([string[]]@('I live on 23 Main Rd.'))
    Same 1 $t.Bubbles.Count 'bubbles'
    Same 'I live on 23 Main Rd.' $t.BubbleTexts()[0]
    Same 1 $t.TranscriptLines().Count 'lines'
}

Test 'transcript: the window scrolling does not duplicate lines' {
    $clock = [ManualClock]::new()
    $t = [TranscriptBuilder]::new($clock, 2000)
    $t.Update([string[]]@('first line of the call', 'second line of the call'))
    $clock.Now = 200
    $t.Update([string[]]@('second line of the call', 'third line is new here'))
    $lines = $t.TranscriptLines()
    Same 3 $lines.Count 'lines'
    Same 'third line is new here' $lines[2]
}

Test 'transcript: a new session ignores what was already on screen' {
    $clock = [ManualClock]::new()
    $t = [TranscriptBuilder]::new($clock, 2000)
    $t.Update([string[]]@('old call words here'))
    $t.StartNewSession([string[]]@('old call words here'))
    True (-not $t.HasContent()) 'empty after reset'
    $clock.Now = 300
    $t.Update([string[]]@('old call words here and new ones'))
    Same 'and new ones' $t.BubbleTexts()[0]
}

#endregion

#region JSON ---------------------------------------------------------------------

Test 'json: round trip keeps text, nulls, numbers and key order' {
    $text = '{"b":1,"a":"x\"y\\z\né","n":null,"t":true,"l":[1,2.5,"s",[],{}],"big":12345678901}'
    $v = [Json]::Parse($text)
    Same $text ([Json]::Stringify($v))
    True ($v['l'] -is [System.Collections.ArrayList]) 'arrays are ArrayList'
    Same 'x"y\z' ($v['A'].Substring(0, 5)) 'case-insensitive keys'
}

Test 'json: ISO times stay strings' {
    $v = [Json]::Parse('{"t":"2026-11-22T14:22:37.386Z"}')
    True ($v['t'] -is [string]) 'string'
}

Test 'json: damaged text is refused' {
    foreach ($bad in '{"a":1', '{"a":1}}', '{"a" 1}', ("`0" * 20), '{"a":1} x', '') {
        $threw = $false
        try { [void][Json]::Parse($bad) } catch { $threw = $true }
        True $threw "refuses <$bad>"
    }
}

Test 'json: emoji and control characters survive' {
    $s = 'call ' + [char]::ConvertFromUtf32(0x1F4DE) + "`t" + [char]1
    $v = [Json]::Parse([Json]::Stringify(@{ k = $s }))
    Same $s $v['k']
}

#endregion

#region History -----------------------------------------------------------------

Test 'history: a missing file starts empty, a save loads back' {
    $dir = New-TempDir
    $store = [HistoryStore]::new((Join-Path $dir 'call-history.json'), $log)
    $store.Load()
    Same 0 $store.Sessions().Count
    $s = $store.StartSession()
    [void]$s['transcriptLines'].Add('hello')
    $s['endedAtUtc'] = [CcTime]::NowIso()
    $store.Save($false)
    $again = [HistoryStore]::new((Join-Path $dir 'call-history.json'), $log)
    $again.Load()
    Same 1 $again.Sessions().Count
    Same 'hello' $again.Sessions()[0]['transcriptLines'][0]
    True ([IO.File]::Exists((Join-Path $dir 'call-history.good.json'))) 'good copy kept'
}

Test 'history: load drops empty calls, closes unfinished ones, keeps notes-only calls, strips prompt text' {
    $dir = New-TempDir
    $path = Join-Path $dir 'call-history.json'
    $json = '{"schemaVersion":1,"sessions":[' +
        '{"id":"a","startedAtUtc":"2026-01-01T10:00:00.000Z","endedAtUtc":null,"transcriptLines":["x"],"chatBubbles":["x"],"preparedPrompts":[{"helperLabel":"h","prompt":"long text"}],"agentNotes":"","removedBubbles":[{"text":"r"}]},' +
        '{"id":"b","startedAtUtc":"2026-01-01T11:00:00.000Z","endedAtUtc":null,"transcriptLines":[],"chatBubbles":[],"preparedPrompts":[],"agentNotes":""},' +
        '{"id":"c","startedAtUtc":"2026-01-01T12:00:00.000Z","endedAtUtc":"2026-01-01T12:05:00.000Z","transcriptLines":[],"chatBubbles":[],"preparedPrompts":[],"agentNotes":"only notes"}]}'
    [IO.File]::WriteAllText($path, $json)
    $store = [HistoryStore]::new($path, $log)
    $store.Load()
    Same 'a,c' (($store.Sessions() | ForEach-Object { $_['id'] }) -join ',')
    True ($null -ne $store.Sessions()[0]['endedAtUtc']) 'unfinished call closed'
    True (-not $store.Sessions()[0]['preparedPrompts'][0].Contains('prompt')) 'prompt text removed'
    Same 'r' $store.Sessions()[0]['removedBubbles'][0]['text'] 'unknown keys kept'
    True ([IO.File]::Exists((Join-Path $dir 'call-history.with-prompts.json'))) 'copy with prompts kept'
}

Test 'history: a damaged file is set aside and the good copy restored' {
    $dir = New-TempDir
    $path = Join-Path $dir 'call-history.json'
    [IO.File]::WriteAllText((Join-Path $dir 'call-history.good.json'),
        '{"schemaVersion":1,"sessions":[{"id":"g","startedAtUtc":"2026-01-01T10:00:00.000Z","endedAtUtc":"2026-01-01T10:01:00.000Z","transcriptLines":["saved"],"chatBubbles":[],"preparedPrompts":[]}]}')
    [IO.File]::WriteAllBytes($path, [byte[]]::new(500))        # what a power cut can leave
    $store = [HistoryStore]::new($path, $log)
    $store.Load()
    True $store.Available 'still saving'
    Same 'g' $store.Sessions()[0]['id']
    True ($store.Notice -like '*restored from the safety copy call-history.good.json*') 'user is told'
    Same 1 @([IO.Directory]::GetFiles($dir, 'call-history.broken-*.json')).Count 'broken file kept'
}

Test 'history: damaged with no safety copy starts fresh and keeps the broken file' {
    $dir = New-TempDir
    $path = Join-Path $dir 'call-history.json'
    [IO.File]::WriteAllText($path, '{"schemaVersion":1,"sessions":[')
    $store = [HistoryStore]::new($path, $log)
    $store.Load()
    True $store.Available 'available'
    Same 0 $store.Sessions().Count
    Same 1 @([IO.Directory]::GetFiles($dir, 'call-history.broken-*.json')).Count 'broken file kept'
}

Test 'history: fast saves reuse finished calls but always write the live one' {
    $dir = New-TempDir
    $path = Join-Path $dir 'call-history.json'
    $store = [HistoryStore]::new($path, $log)
    $old = $store.StartSession()
    [void]$old['transcriptLines'].Add('old')
    $old['endedAtUtc'] = [CcTime]::NowIso()
    $live = $store.StartSession()
    [void]$live['transcriptLines'].Add('one')
    $store.Save($false, $live)
    [void]$live['transcriptLines'].Add('two')
    $store.Save($true, $live)
    $check = [HistoryStore]::new($path, $log)
    $check.Load()
    Same 'one,two' ($check.Sessions()[1]['transcriptLines'] -join ',')
    $old['agentNotes'] = 'edited'
    $store.Touch($old)
    $store.Save($true, $live)
    $check.Load()
    Same 'edited' $check.Sessions()[0]['agentNotes'] 'touched call written again'
}

Test 'history: the real AHK file format loads and saves unchanged' {
    $sample = '{"schemaVersion":1,"sessions":[{"agentNotes":"","caller":{"detectedAtUtc":"2026-11-22T14:22:38.812Z","name":"Ann Lee","number":"7051","source":"3CX"},"chatBubbles":["Can you hear me?"],"endedAtUtc":"2026-11-22T14:33:38.687Z","id":"efc9","preparedPrompts":[{"createdAtUtc":"2026-11-22T14:23:30.230Z","helperId":"x","helperLabel":"X"}],"startedAtUtc":"2026-11-22T14:22:37.386Z","transcriptLines":["Can you hear me?"]}]}'
    $dir = New-TempDir
    $path = Join-Path $dir 'call-history.json'
    [IO.File]::WriteAllText($path, $sample)
    $store = [HistoryStore]::new($path, $log)
    $store.Load()
    $store.Save($false)
    Same $sample (([IO.File]::ReadAllText($path)) -replace "`n", '')
    Same "Caller number: 7051`nCaller ID name: Ann Lee" ([CallSession]::CallerPromptText($store.Sessions()[0]))
    True ([CallSession]::Details($store.Sessions()[0]) -like '*TRANSCRIPT*Can you hear me?*PREPARED PROMPTS*X*') 'details'
}

Test 'history: a 2 MB history parses in reasonable time' {
    $sb = [Text.StringBuilder]::new('{"schemaVersion":1,"sessions":[')
    for ($i = 0; $i -lt 300; $i++) {
        if ($i) { [void]$sb.Append(',') }
        $lines = (1..30 | ForEach-Object { '"' + ('word ' * 40) + $_ + '"' }) -join ','
        [void]$sb.Append('{"id":"' + $i + '","startedAtUtc":"2026-01-01T10:00:00.000Z","endedAtUtc":"2026-01-01T10:00:00.000Z","transcriptLines":[' + $lines + '],"chatBubbles":[' + $lines + '],"preparedPrompts":[]}')
    }
    [void]$sb.Append(']}')
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $doc = [Json]::Parse($sb.ToString())
    $ms = $watch.ElapsedMilliseconds
    Same 300 $doc['sessions'].Count
    True ($ms -lt 15000) "parse took $ms ms"
    Write-Host ("    (2 MB history: parse {0} ms)" -f $ms)
}

#endregion

#region INI --------------------------------------------------------------------

Test 'ini: reads AHK UTF-16 files, writes back keeping other sections' {
    $dir = New-TempDir
    $path = Join-Path $dir 'live-captions.ini'
    [IO.File]::WriteAllText($path, "[Window]`r`nX=1271`r`nY=0`r`n[QAlert]`r`nPosition=Bottom left`r`n", [Text.Encoding]::Unicode)
    $ini = [IniFile]::new($path)
    Same 1271 $ini.GetInt('window', 'x', 5)
    Same 'Bottom left' $ini.Get('QAlert', 'Position', '')
    True $ini.GetBool('Caller', 'Enabled', $true) 'default'
    $ini.Set('Caller', 'AutoSearch', $true)
    $again = [IniFile]::new($path)
    True $again.GetBool('Caller', 'AutoSearch', $false) 'written'
    Same 'Bottom left' $again.Get('QAlert', 'Position', '') 'kept'
    $bytes = [IO.File]::ReadAllBytes($path)
    True ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) 'UTF-16 BOM'
}

#endregion

#region Helpers and prompts -----------------------------------------------------

Test 'helpers: valid ones load, invalid and duplicate ones are skipped' {
    $dir = New-TempDir
    $path = Join-Path $dir 'call-helpers.json'
    [IO.File]::WriteAllText($path, '{"actions":[{"id":"a","label":"A","prompt":"P {{transcript}}"},{"id":"a","label":"dup","prompt":"x"},{"id":"b","label":"","prompt":"x"}],"context":[{"name":"N","description":"D","context":"C"},{"name":"bad"}]}')
    $c = [HelperCatalog]::new()
    $c.Load($path)
    Same 1 $c.Actions.Count 'actions'
    Same 1 $c.Contexts.Count 'contexts'
    True ($c.Info -like '*skipped 3*') $c.Info
    Same "Context: N`nDescription: D`nGuidance:`nC" $c.ContextBlock()
}

Test 'prompt: placeholders are filled' {
    $in = [PromptInputs]::new()
    $in.Transcript = "line 1`r`nline 2"
    $in.CurrentCaption = 'now'
    $in.SelectedText = 'sel'
    $in.CallerText = 'Caller number: 1'
    $in.Notes = 'Acct 42'
    $p = [PromptBuilder]::Build("T:{{transcript}}|C:{{context}}|V:{{verifiedInfo}}|N:{{currentCaption}}|S:{{selectedText}}|K:{{caller}}", 'CTX', $in)
    True ($p.StartsWith("T:line 1`r`nline 2|C:CTX|V:AGENT-VERIFIED")) $p
    True ($p.EndsWith("Acct 42|N:now|S:sel|K:Caller number: 1")) $p
}

Test 'prompt: notes, caller and context are added when the prompt has no place for them' {
    $in = [PromptInputs]::new()
    $in.Transcript = 'hello'
    $in.CallerText = 'Caller number: 1'
    $in.Notes = 'Acct 42'
    $p = [PromptBuilder]::Build("Look:`n{{transcript}}`nend", 'CTX', $in)
    $expected = "Look:`r`nhello`r`n`r`nCALLER (from the phone system's caller ID, not from the captions)`r`nCaller number: 1`r`n`r`n" +
        [PromptBuilder]::NotesIntro + "`r`nAcct 42`r`nend`r`n`r`nREFERENCE CONTEXT`r`nCTX"
    Same $expected $p
}

Test 'prompt: caller goes at the end when there is no transcript placeholder' {
    $in = [PromptInputs]::new()
    $in.CallerText = 'Caller number: 1'
    $p = [PromptBuilder]::Build('Just this', '', $in)
    Same "Just this`r`n`r`nCALLER (from the phone system's caller ID, not from the captions)`r`nCaller number: 1" $p
}

#endregion

#region Salesforce and caller -------------------------------------------------

Test 'salesforce: search link matches the AHK app' {
    # expected value computed independently (Python base64 of the same payload)
    $url = [Salesforce]::SearchUrl('Maria "M" Santos')
    True ($url.StartsWith('https://case-snow.lightning.force.com/one/one.app#eyJjb21wb25lbnREZWYiOiJmb3JjZVNlYXJjaDpzZWFyY2hQYWdlRGVza3RvcCIsImF0dHJpYnV0ZXMiOnsidGVybSI6Ik1hcmlhIFwiTVwiIFNhbnRvcyIs')) $url
    True (-not $url.Contains('=')) 'padding is %3D'
}

Test 'salesforce: phone numbers and names are classified' {
    $r = [Salesforce]::Classify('+1 (789) 234-4567', 'dashed,raw,paren')
    Same 'phone' $r.Kind
    Same '789-234-4567' $r.Display
    Same '789-234-4567|7892344567|(789) 234-4567' ($r.Terms -join '|')
    $r = [Salesforce]::Classify('  Maria   Santos ', 'dashed')
    Same 'text' $r.Kind
    Same 'Maria Santos' ($r.Terms -join '|')
    $r = [Salesforce]::Classify('7051', 'dashed')
    Same 'text' $r.Kind 'short extension is text'
    Same 'Michael Rojas' ([Salesforce]::FlipName('Rojas, Michael'))
}

Test 'caller: ring, repeat, answer, call waiting, end' {
    $tracker = [CallerTracker]::new([CallerSettings]::new())
    $a = $tracker.OnEvent("ringing`t7892344567`tSantos, Maria")
    True ($a.StartNewCall -and $a.SaveCaller -and $a.Focus -and -not $a.Search) 'first ring'
    Same '789-234-4567' $tracker.Info.Number
    $a = $tracker.OnEvent("ringing`t7892344567`tSantos, Maria")
    True (-not $a.Changed) 'same ring again does nothing'
    [void]$tracker.OnEvent("oncall`t`tMaria")
    Same 'on call' $tracker.Phase
    $a = $tracker.OnEvent("ringing`t5550001111`tOther")
    True ($a.Changed -and -not $a.StartNewCall -and $tracker.Info.Waiting) 'second call while talking = waiting, no new record'
    [void]$tracker.OnEvent('idle')
    Same 'ended' $tracker.Phase
    [void]$tracker.OnEvent('hidden')
    Same 'ended' $tracker.Phase 'hidden changes nothing'
}

Test 'caller: number in the name field, manual entry, flipped names' {
    $settings = [CallerSettings]::new()
    $settings.NameFormats = 'asis,flipped'
    $info = [CallerInfo]::Build('', '(789) 234-4567', '3CX', 'dashed', 'asis')
    Same '789-234-4567' $info.Number
    Same '' $info.Name
    $tracker = [CallerTracker]::new($settings)
    $a = $tracker.SetManual('7892344567 | Rojas, Michael')
    True $a.SaveCaller 'saved'
    Same 'Rojas, Michael|Michael Rojas|789-234-4567' ($tracker.Info.AllTerms() -join '|')
    Same 'manual' $tracker.Phase
    [void]$tracker.SetManual('')
    True ($null -eq $tracker.Info) 'cleared'
}

#endregion

#region Windows PowerShell 5.1 compatibility (see CLAUDE.md > Error log) ---------

# The work PCs run 5.1; tests may run on 7. These catch what 7 accepts and 5.1 doesn't.
$sourceFiles = @(Get-ChildItem -Path (Join-Path $root 'src'), $root -Filter '*.ps1' -File) +
               @(Get-ChildItem -Path (Join-Path $root 'tests') -Filter '*.ps1' -File)

Test 'compat: no PowerShell 7-only type names' {
    $bad = [System.Collections.ArrayList]::new()
    foreach ($f in $sourceFiles) {
        $n = 0
        foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
            $n++
            if ($line -match '\[(short|ushort|uint|ulong|semver|NullString)\]') { [void]$bad.Add("$($f.Name):$n $($Matches[0])") }
        }
    }
    True ($bad.Count -eq 0) ("5.1 has no such type: " + ($bad -join ', '))
}

Test 'compat: no PowerShell 7-only syntax' {
    $bad = [System.Collections.ArrayList]::new()
    foreach ($f in $sourceFiles) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
        foreach ($t in $tokens) {
            $k = [string]$t.Kind
            if ($k -in 'QuestionMark', 'QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr') {
                [void]$bad.Add("$($f.Name):$($t.Extent.StartLineNumber) '$($t.Text)'")
            }
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        # the pattern is split so this file doesn't match itself
        if ($text -match ('-As' + 'Hashtable|ForEach-Object\s+-' + 'Parallel')) { [void]$bad.Add("$($f.Name): $($Matches[0])") }
    }
    True ($bad.Count -eq 0) ("PowerShell 7-only syntax: " + ($bad -join ', '))
}

Test 'compat: files with non-ASCII text have a UTF-8 BOM' {
    $bad = [System.Collections.ArrayList]::new()
    foreach ($f in $sourceFiles) {
        $bytes = [IO.File]::ReadAllBytes($f.FullName)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $nonAscii = $false
        foreach ($b in $bytes) { if ($b -gt 127) { $nonAscii = $true; break } }
        if ($nonAscii -and -not $hasBom) { [void]$bad.Add($f.Name) }
    }
    True ($bad.Count -eq 0) ("5.1 would read these as ANSI: " + ($bad -join ', '))
}

#endregion

Write-Host ''
Write-Host "Passed: $script:passed   Failed: $($script:failed.Count)"
foreach ($f in $script:failed) { Write-Host "FAIL  $f" -ForegroundColor Red }
if ($script:failed.Count -gt 0) { exit 1 }
exit 0
