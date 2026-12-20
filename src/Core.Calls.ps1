#Requires -Version 5.1
<#
.SYNOPSIS
    Call helpers (prompts), Salesforce search links, and the caller (3CX) state - no UI.

.DESCRIPTION
    Ports of the AHK app's LoadHelperActions/HelperClicked, salesforce.ahk and the
    decision part of caller-companion.ahk. Everything here returns data; the app
    (App.ps1) does the clicking, copying and opening.
#>

#region Helpers (call-helpers.json) ---------------------------------------------

# call-helpers.json:
#   actions: [{ id, label, prompt, tip? }]   context: [{ name, description, context }]
class HelperCatalog {
    [System.Collections.ArrayList] $Actions
    [System.Collections.ArrayList] $Contexts
    [string] $Path
    [string] $Info = ''        # one line for the status bar
    [bool]   $Loaded = $false

    HelperCatalog() {
        $this.Actions  = [System.Collections.ArrayList]::new()
        $this.Contexts = [System.Collections.ArrayList]::new()
    }

    static [bool] HasText([object] $m, [string] $key) {
        return ($m -is [Collections.IDictionary] -and $m.Contains($key) -and $m[$key] -is [string] -and $m[$key].Trim() -ne '')
    }

    [void] Load([string] $path) {
        $this.Actions.Clear()
        $this.Contexts.Clear()
        $this.Path = $path
        $this.Loaded = $false
        if (-not [IO.File]::Exists($path)) {
            $this.Info = "No call helpers loaded: call-helpers.json was not found in $([IO.Path]::GetDirectoryName($path))"
            return
        }
        try {
            $config = [Json]::Parse([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8))
            if ($config -isnot [Collections.IDictionary]) { throw 'The JSON root must be an object.' }
            $skipped = 0
            if ($config.Contains('context') -and $config['context'] -is [Collections.IList]) {
                foreach ($c in $config['context']) {
                    if (-not ([HelperCatalog]::HasText($c, 'name') -and [HelperCatalog]::HasText($c, 'description') -and [HelperCatalog]::HasText($c, 'context'))) {
                        $skipped++
                        continue
                    }
                    [void]$this.Contexts.Add($c)
                }
            }
            $seen = @{}
            if ($config.Contains('actions') -and $config['actions'] -is [Collections.IList]) {
                foreach ($a in $config['actions']) {
                    if (-not ([HelperCatalog]::HasText($a, 'id') -and [HelperCatalog]::HasText($a, 'label') -and [HelperCatalog]::HasText($a, 'prompt')) -or
                        $seen.ContainsKey($a['id'].Trim())) {
                        $skipped++
                        continue
                    }
                    $seen[$a['id'].Trim()] = $true
                    [void]$this.Actions.Add($a)
                }
            }
            $this.Info = "Loaded $($this.Actions.Count) helper(s) and $($this.Contexts.Count) context(s)"
            if ($skipped -gt 0) { $this.Info += "; skipped $skipped invalid or duplicate item(s)" }
            $this.Loaded = $true
        }
        catch {
            $this.Actions.Clear()
            $this.Contexts.Clear()
            $this.Info = "Could not load call-helpers.json: $($_.Exception.Message)"
        }
    }

    [string] ContextBlock() {
        $parts = [System.Collections.ArrayList]::new()
        foreach ($c in $this.Contexts) {
            [void]$parts.Add("Context: $($c['name'])`nDescription: $($c['description'])`nGuidance:`n$($c['context'])")
        }
        return ($parts -join "`n`n")
    }
}

# What a prompt is built from, taken from the screen when a helper is clicked.
class PromptInputs {
    [string] $Transcript = ''        # the call's transcript lines joined with CRLF
    [string] $Notes = ''             # the verified-info box
    [string] $CurrentCaption = ''    # what Live Captions shows now ("" while reviewing an old call)
    [string] $SelectedText = ''      # text highlighted in the chat / transcript
    [string] $CallerText = ''        # CallSession::CallerPromptText
}

class PromptBuilder {
    static [string] $NotesIntro = 'AGENT-VERIFIED INFORMATION AND CALL UPDATES (typed by the agent from the company''s systems and the agent''s own actions). ' +
        'Treat this as correct: use these exact names, account names and details instead of anything in the transcript that conflicts, because captions can mishear names. ' +
        'Actions listed here count as confirmed and already done, so do not suggest or draft them again.'

    # Same rules as the AHK app:
    #   {{transcript}} {{context}} {{verifiedInfo}} {{currentCaption}} {{selectedText}} {{caller}}
    #   * notes go after the transcript when the prompt has no {{verifiedInfo}}
    #   * the caller block goes after the transcript (or at the end) when there's no {{caller}}
    #   * the reference contexts go at the end when there's no {{context}}
    static [string] Build([string] $raw, [string] $context, [PromptInputs] $data) {
        $notes = $data.Notes.Trim(" `t`r`n".ToCharArray())
        $notesBlock = ''
        if ($notes -ne '') { $notesBlock = [PromptBuilder]::NotesIntro + "`n" + $notes }

        $transcriptValue = $data.Transcript
        $callerBlock = ''
        if (-not $raw.Contains('{{caller}}') -and $data.CallerText -ne '') {
            $callerBlock = "CALLER (from the phone system's caller ID, not from the captions)`n" + $data.CallerText
        }
        if ($callerBlock -ne '' -and $raw.Contains('{{transcript}}')) {
            $transcriptValue = [PromptBuilder]::Append($transcriptValue, $callerBlock)
            $callerBlock = ''
        }
        if ($notesBlock -ne '' -and -not $raw.Contains('{{verifiedInfo}}')) {
            $transcriptValue = [PromptBuilder]::Append($transcriptValue, $notesBlock)
        }

        $prompt = $raw.Replace('{{context}}', $context)
        $prompt = $prompt.Replace('{{transcript}}', $transcriptValue)
        $prompt = $prompt.Replace('{{verifiedInfo}}', $notesBlock)
        $prompt = $prompt.Replace('{{currentCaption}}', $data.CurrentCaption)
        $prompt = $prompt.Replace('{{selectedText}}', $data.SelectedText)
        $prompt = $prompt.Replace('{{caller}}', $data.CallerText)
        if ($callerBlock -ne '') { $prompt += "`n`n" + $callerBlock }
        if (-not $raw.Contains('{{context}}') -and $context -ne '') { $prompt += "`n`nREFERENCE CONTEXT`n" + $context }
        return [PromptBuilder]::Crlf($prompt)
    }

    hidden static [string] Append([string] $a, [string] $b) {
        if ($a -eq '') { return $b }
        return $a + "`n`n" + $b
    }

    static [string] Crlf([string] $s) {
        return $s.Replace("`r`n", "`n").Replace("`n", "`r`n")
    }

    # The record kept in the call's preparedPrompts (never the prompt text: it repeats the
    # whole transcript and made the history file huge).
    static [System.Collections.Specialized.OrderedDictionary] Record([Collections.IDictionary] $action) {
        $rec = [Json]::NewObject()
        $rec['createdAtUtc'] = [CcTime]::NowIso()
        $rec['helperId']     = [string]$action['id']
        $rec['helperLabel']  = [string]$action['label']
        return $rec
    }
}

#endregion

#region Salesforce ------------------------------------------------------------

# A classified piece of text (caller field, highlighted caption...).
class SfTerms {
    [string]   $Kind = 'text'          # phone | text
    [string]   $Display = ''
    [string]   $Digits = ''
    [System.Collections.ArrayList] $Terms

    SfTerms() {
        $this.Terms = [System.Collections.ArrayList]::new()
    }
}

class Salesforce {
    static [string] $SearchPrefix = 'https://case-snow.lightning.force.com/one/one.app#'

    static [string] SearchUrl([string] $term) {
        $t = [Salesforce]::JsonEscape($term)
        $payload = '{"componentDef":"forceSearch:searchPageDesktop","attributes":{"term":"' + $t +
            '","scopeMap":{"type":"TOP_RESULTS","namespace":"","label":"Top Results","labelPlural":"Top Results","resultsCmp":"forceSearch:predictedResults"},' +
            '"context":{"FILTERS":{},"searchSource":"ASSISTANT_DIALOG","disableIntentQuery":false,"disableSpellCorrection":false,' +
            '"debugInfo":{"appName":"National_Operations","appType":"Standard","appNamespace":"c","location":"force:relatedListDesktop","sobjectType":"Work_Orders__r"}},' +
            '"groupId":"DEFAULT"},"state":{}}'
        return [Salesforce]::SearchPrefix + [Salesforce]::Base64($payload)
    }

    static [string] JsonEscape([string] $s) {
        $s = $s.Replace('\', '\\').Replace('"', '\"')
        return [regex]::Replace($s, '[\r\n\t]', ' ')
    }

    # UTF-8 base64, no line breaks. Padding is KEPT and URL-encoded as %3D - stripping it is
    # what made some searches show "page not found".
    static [string] Base64([string] $s) {
        return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)).Replace('=', '%3D')
    }

    # phoneFormats: comma list of dashed, raw, paren.
    static [SfTerms] Classify([string] $text, [string] $phoneFormats) {
        $r = [SfTerms]::new()
        $text = [regex]::Replace($text, '\s+', ' ').Trim()
        $r.Display = $text
        if ($text -eq '') { return $r }

        if ($text -match '^[\d\s+\-().]+$') {
            $digits = [regex]::Replace($text, '\D', '')
            if ($digits.Length -eq 11 -and $digits.StartsWith('1')) { $digits = $digits.Substring(1) }
            if ($digits.Length -ge 7) {
                $r.Kind = 'phone'
                $r.Digits = $digits
                if ($digits.Length -eq 10) {
                    $dashed = $digits.Substring(0, 3) + '-' + $digits.Substring(3, 3) + '-' + $digits.Substring(6)
                    $paren  = '(' + $digits.Substring(0, 3) + ') ' + $digits.Substring(3, 3) + '-' + $digits.Substring(6)
                    $r.Display = $dashed
                    foreach ($f in $phoneFormats.Split(',')) {
                        $t = $null
                        switch ($f.Trim()) {
                            'dashed' { $t = $dashed }
                            'raw'    { $t = $digits }
                            'paren'  { $t = $paren }
                        }
                        if ($null -ne $t -and -not $r.Terms.Contains($t)) { [void]$r.Terms.Add($t) }
                    }
                }
                if ($r.Terms.Count -eq 0) { [void]$r.Terms.Add($digits) }   # not a 10-digit US number
                return $r
            }
        }
        [void]$r.Terms.Add($text)
        return $r
    }

    # "Rojas, Michael" -> "Michael Rojas" (unchanged when there is no comma)
    static [string] FlipName([string] $name) {
        $m = [regex]::Match($name, '^\s*([^,]+?)\s*,\s*(.+?)\s*$')
        if ($m.Success) { return $m.Groups[2].Value + ' ' + $m.Groups[1].Value }
        return $name
    }

    # Text highlighted in the chat, cleaned for a search: "" = nothing usable.
    static [string] CleanSelection([string] $text) {
        return [regex]::Replace([regex]::Replace($text, '[▌▐░]', ' '), '\s+', ' ').Trim()
    }
}

#endregion

#region Caller (3CX) -------------------------------------------------------------

class CallerInfo {
    [string] $Number = ''
    [System.Collections.ArrayList] $NumberTerms
    [string] $Name = ''
    [System.Collections.ArrayList] $NameTerms
    [string] $Source = ''            # 3CX | manual | simulated
    [string] $Key = ''               # what 3CX showed, to tell the same ring reported again
    [bool]   $Waiting = $false       # a second call while talking

    CallerInfo() {
        $this.NumberTerms = [System.Collections.ArrayList]::new()
        $this.NameTerms   = [System.Collections.ArrayList]::new()
    }

    # nameFormats: comma list of asis, flipped ("Rojas, Michael" -> "Michael Rojas").
    static [CallerInfo] Build([string] $numberField, [string] $nameField, [string] $source, [string] $phoneFormats, [string] $nameFormats) {
        $num = [Salesforce]::Classify($numberField, $phoneFormats)
        $nm  = [Salesforce]::Classify($nameField, $phoneFormats)
        if ($num.Display -eq '' -and $nm.Kind -eq 'phone') {          # 3CX may show the number in the name field
            $num = $nm
            $nm = [Salesforce]::Classify('', $phoneFormats)
        }
        if ($nm.Kind -eq 'phone' -and $nm.Digits -eq $num.Digits) {   # the same number shown twice
            $nm = [Salesforce]::Classify('', $phoneFormats)
        }
        $info = [CallerInfo]::new()
        $info.Number = $num.Display
        foreach ($t in $num.Terms) { [void]$info.NumberTerms.Add($t) }
        $info.Name = $nm.Display
        if ($nm.Display -ne '') {
            foreach ($f in $nameFormats.Split(',')) {
                $t = $nm.Display
                if ($f.Trim() -eq 'flipped') { $t = [Salesforce]::FlipName($nm.Display) }
                if ($t -ne '' -and -not $info.NameTerms.Contains($t)) { [void]$info.NameTerms.Add($t) }
            }
        }
        $info.Source = $source
        $info.Key = $numberField.Trim() + '|' + $nameField.Trim()
        return $info
    }

    # "7892344567 | Maria Santos", "Maria Santos", "7892344567" -> number field, name field
    static [string[]] SplitManual([string] $text) {
        $text = $text.Trim()
        if ($text.Contains('|')) {
            $i = $text.IndexOf('|')
            return [string[]]@($text.Substring(0, $i).Trim(), $text.Substring($i + 1).Trim())
        }
        if ($text -match '^[\d\s+\-().]+$') { return [string[]]@($text, '') }
        return [string[]]@('', $text)
    }

    [string] Label() {
        $parts = [System.Collections.ArrayList]::new()
        if ($this.Number -ne '') { [void]$parts.Add([char]::ConvertFromUtf32(0x1F4DE) + ' ' + $this.Number) }
        if ($this.Name -ne '')   { [void]$parts.Add([char]::ConvertFromUtf32(0x1F464) + ' ' + $this.Name) }
        if ($parts.Count -eq 0)  { [void]$parts.Add([char]::ConvertFromUtf32(0x1F4DE) + ' unknown caller') }
        return ($parts -join '   ')
    }

    # The caller as saved in the call record ("caller" in call-history.json).
    [System.Collections.Specialized.OrderedDictionary] ToRecord() {
        $c = [Json]::NewObject()
        $c['number'] = $this.Number
        $c['name'] = $this.Name
        $c['source'] = $this.Source
        $c['detectedAtUtc'] = [CcTime]::NowIso()
        return $c
    }

    # The search terms to open for this caller: name first, then number (the number tab ends
    # up last and active).
    [string[]] AllTerms() {
        $terms = [System.Collections.ArrayList]::new()
        foreach ($t in $this.NameTerms) { [void]$terms.Add($t) }
        foreach ($t in $this.NumberTerms) { if (-not $terms.Contains($t)) { [void]$terms.Add($t) } }
        return [string[]]$terms.ToArray([string])
    }
}

# The [Caller] settings, with the AHK app's defaults.
class CallerSettings {
    [bool]   $Enabled = $true             # watch 3CX
    [bool]   $AutoNewCall = $true         # a ring starts a new call record (the last one is saved)
    [bool]   $FocusOnRing = $true         # bring the Companion forward when a call rings
    [bool]   $AutoSearch = $false         # open the Salesforce searches when a call rings
    [string] $PhoneFormats = 'dashed'
    [string] $NameFormats = 'asis'
}

# What the app should do after a 3CX event (CallerTracker.OnEvent).
class CallerActions {
    [bool] $Changed = $false              # caller strip needs a refresh
    [bool] $StartNewCall = $false         # save the current call and start a new record (if it has anything)
    [bool] $SaveCaller = $false           # write the caller into the current call record
    [bool] $Focus = $false
    [bool] $Search = $false
    [string] $Status = ''
}

# The caller state machine: "" -> ringing -> on call -> ended (or manual).
# Events from the 3CX watcher: ringing <TAB> number <TAB> name | oncall <TAB> <TAB> contact | idle
# "nowindow" and "hidden" (3CX on another desktop) change nothing.
class CallerTracker {
    [CallerInfo] $Info
    [string]     $Phase = ''
    [CallerSettings] $Settings

    CallerTracker([CallerSettings] $settings) {
        $this.Settings = $settings
    }

    [CallerActions] OnEvent([string] $line) {
        $p = $line.Split("`t")
        $kind = $p[0]
        $a = ''
        $b = ''
        if ($p.Count -gt 1) { $a = $p[1] }
        if ($p.Count -gt 2) { $b = $p[2] }
        switch ($kind) {
            'ringing' { return $this.OnRing($a, $b, '3CX') }
            'oncall'  { return $this.OnAnswered() }
            'idle'    { return $this.OnIdle() }
        }
        return [CallerActions]::new()
    }

    [CallerActions] OnRing([string] $numberField, [string] $nameField, [string] $source) {
        $act = [CallerActions]::new()
        $s = $this.Settings
        $next = [CallerInfo]::Build($numberField, $nameField, $source, $s.PhoneFormats, $s.NameFormats)
        if ($this.Phase -eq 'ringing' -and $null -ne $this.Info -and $this.Info.Key -ceq $next.Key) {
            return $act                                   # the same ring reported again
        }
        $waiting = ($this.Phase -eq 'on call')
        $next.Waiting = $waiting
        $this.Info = $next
        $this.Phase = 'ringing'
        $act.Changed = $true
        if (-not $waiting) {
            $act.StartNewCall = $s.AutoNewCall
            $act.SaveCaller = $true
            $act.Focus = $s.FocusOnRing
            $act.Search = $s.AutoSearch -and ($next.NameTerms.Count -gt 0 -or $next.NumberTerms.Count -gt 0)
        }
        $act.Status = 'incoming call  ' + $this.Label()
        return $act
    }

    [CallerActions] OnAnswered() {
        $act = [CallerActions]::new()
        $this.Phase = 'on call'
        if ($null -ne $this.Info) {
            $this.Info.Waiting = $false
            $act.Changed = $true
        }
        return $act
    }

    [CallerActions] OnIdle() {
        $act = [CallerActions]::new()
        if (-not ($this.Phase -eq 'ringing' -or $this.Phase -eq 'on call')) { return $act }
        $this.Phase = 'ended'
        $act.Changed = ($null -ne $this.Info)
        return $act
    }

    [CallerActions] SetManual([string] $text) {
        $act = [CallerActions]::new()
        $f = [CallerInfo]::SplitManual($text)
        if ($f[0] -eq '' -and $f[1] -eq '') {
            $this.Info = $null
            $this.Phase = ''
        }
        else {
            $this.Info = [CallerInfo]::Build($f[0], $f[1], 'manual', $this.Settings.PhoneFormats, $this.Settings.NameFormats)
            $this.Phase = 'manual'
            $act.SaveCaller = $true
        }
        $act.Changed = $true
        return $act
    }

    [void] Clear() {
        $this.Info = $null
        $this.Phase = ''
    }

    [bool] InCall() {
        return ($this.Phase -eq 'ringing' -or $this.Phase -eq 'on call')
    }

    [string] Label() {
        if ($null -eq $this.Info) { return '' }
        $state = $this.Info.Source
        if ($this.Phase -eq 'ringing' -or $this.Phase -eq 'on call' -or $this.Phase -eq 'ended') { $state = $this.Phase }
        if ($this.Info.Waiting) { $state = 'call waiting' }
        return $this.Info.Label() + "   $([char]0x00B7)  " + $state
    }
}

#endregion
