# Caption Companion — PowerShell edition

PowerShell + WinForms port of the AutoHotkey "Live Caption Companion" (the old repo). CSR call helper:
Windows Live Captions → chat bubbles, call history, notes, helper prompts, 3CX caller, Salesforce search.
Runs on locked-down work PCs: **Windows PowerShell 5.1**, no admin rights, nothing installed.

Read this file before every change. Update the **Error log** whenever something breaks.

## How work is delivered
- **Always as a patch file** (`git diff --binary`), never a zip. Each patch applies on top of the
  previous one; name them `CaptionCompanion-stepN.patch` / `CaptionCompanion-stepN-fixM.patch`.
- Before sending: apply the whole chain (original → step1 → … → new patch) to a fresh copy and
  check it matches the working copy. Tell the user the apply command:
  `git apply --whitespace=nowarn <file>.patch` (the warnings are only Windows line endings).
- **One feature per step**, testable on its own. The user tests each step before the next one.
- Plan (status in README.md > Steps): 1 launcher + captions · 2 call records, notes, autosave ·
  3 history window + review · 4 helpers · 5 3CX caller + Salesforce · 6 tray + hotkey.
- Start the app with `Start Caption Companion.bat` (never right-click "Run with PowerShell":
  its window closes before an error can be read). Tests: `Run tests.bat`.

## Architecture
Layers; each one only knows the ones below it. Files load in this order (CaptionCompanion.ps1):

| Layer | File | Knows Windows UI? |
|---|---|---|
| Native helpers (optional, Add-Type) | `src\Native.ps1` | Win32 only |
| Transcript model | `src\Core.Transcript.ps1` | no |
| Data: paths, INI, JSON, history, log | `src\Core.Data.ps1` | no |
| Calls: helpers/prompts, Salesforce, caller state | `src\Core.Calls.ps1` | no |
| Sources: Live Captions, 3CX watcher | `src\Sources.ps1` | UI Automation, read-only |
| Windows | `src\Ui.*.ps1` | WinForms |
| App / composition root | `Start-CaptionCompanion` | wires everything |

- **Core files never touch the screen or Windows APIs** → they are tested on any PowerShell
  (`tests\Run-Tests.ps1`). Logic goes in Core; UI files only show things and forward clicks.
- Core returns data/decisions (e.g. `CallerTracker` returns `CallerActions`); the app acts on them.
- 3CX is read in a **background runspace** (`ThreeCxWatcher`), events come back through a queue
  drained by the UI timer. Slow or failing reads must never freeze captions.
- `Native` is optional: if Add-Type is blocked, `[Native]::Ok` is false and features fall back.
  Never write a compiled type name (`[CaptionCompanionNative.Win32]`) in a class: look it up with
  `'Name' -as [type]` so a failed compile can't stop the app from loading.

## Clean code, modularity, extensibility
- One class = one job. Small methods. Names say what a thing is, comments say *why*.
- New feature = new class (and usually a new file) + one line in the composition root; don't
  grow a god object. New file → add it to the load order in `CaptionCompanion.ps1` and README.
- Depend on contracts, not concretes: `CaptionSource`, `Clock` are base classes so tests and
  future sources (another caption app, a recorded file) plug in.
- Settings: one place per feature with its defaults (e.g. `CallerSettings`), stored in
  `data\live-captions.ini` under the same section/key names as the AHK app.
- Data formats stay **compatible with the AHK app** (`call-history.json` schema v1,
  `call-helpers.json`, UTF-16 `live-captions.ini`). Unknown keys are kept, never dropped.
- Every UI entry point (click, timer tick) is wrapped in try/catch: a failing feature shows in the
  status line and the log; captions and the live call keep working.
- Every Core change gets a test in `tests\Run-Tests.ps1`.

## Data security and safety
- Call data is customer data. It stays in `data\` on this PC. Nothing is uploaded anywhere.
- **Logs never contain caption, transcript, note, prompt or caller text** — only what happened,
  counts and times. (Exception: `caller-debug.log` raw 3CX fields, setting `[Caller] LogRaw`, as
  in the AHK app.)
- The history file is **never overwritten when it can't be read**: it is set aside as
  `call-history.broken-<time>.json` and a safety copy (`good`, `good-prev`, `backup`) restored.
  Saves go temp file → flush to disk → size check → swap.
- Prepared prompts are recorded without their text (it repeats the whole transcript).
- Destructive actions (discard, delete) ask first and keep `call-history.backup.json`.
- Never click, type into or activate 3CX: only read it.
- Import from the AHK install **copies**, never moves.
- Don't ship `data\`; don't commit real call data to the repo or patches.

## PowerShell 5.1 rules (each one cost us an error — see Error log)
- Only type names that exist in 5.1. Not `[short] [ushort] [uint] [ulong]` (PS 7 only): use
  `[Int16] [UInt16] [UInt32] [UInt64]`. Use full names for anything unusual
  (`[System.Management.Automation.Language.NullString]`).
- No PS 7 syntax: `? :` ternary, `??`, `?.`, `&&`/`||` between commands, `ForEach-Object -Parallel`,
  `ConvertFrom-Json -AsHashtable`. (`tests\Run-Tests.ps1` checks the source for these.)
- Don't use ConvertFrom-Json/ConvertTo-Json for app data: use `[Json]` (same result on 5.1 and 7,
  ISO times stay strings, no depth limits).
- In a class, a **local variable may not share a name with a property** of that class
  (case-insensitive), e.g. `$doc` in a class with `$Doc`: "Cannot assign property".
- A static method may not be called `New` (clashes with `::new()` constructors).
- Passing `$null` to a .NET `string` parameter gives `""`: use `[System.Management.Automation.Language.NullString]::Value`.
- In class methods, `return $list` returns it as is; `return , $list` wraps it in an array.
- Files with any non-ASCII character must be **UTF-8 with BOM** (5.1 reads BOM-less files as ANSI).
  All `.ps1` files are saved with a BOM and CRLF; `.bat` files with CRLF.
- Must run `-STA` (WinForms, clipboard): the launcher checks and says so.

## Error log
Newest first. For each: what happened, cause, fix, how we prevent it now.

### 2026-12-15 — "Unable to find type [short]" at startup (step 1)
- **Cause:** `[short]` is a type accelerator added in PowerShell 7; the work PC runs 5.1.
  Tests here ran on PowerShell 7 only, so it wasn't caught.
- **Fix:** `step1-fix1`: `[Int16]`; also `[uint32]`/`[uint64]` → `[UInt32]`/`[UInt64]`, `[NullString]` → full name.
- **Prevention:** 5.1 rules above; a compatibility test in `tests\Run-Tests.ps1` scans `src\` for
  PS 7-only type names and syntax; prefer full .NET type names.

### 2026-12-15 — Right-click "Run with PowerShell" did nothing (before step 1)
- **Cause:** the console closes on the first error, so the error was never seen.
- **Fix:** `Start Caption Companion.bat` (keeps the console open, `-STA -ExecutionPolicy Bypass`),
  launcher writes `data\startup-error.log` and shows a message box.
- **Prevention:** always start through the .bat; every start failure goes to the log.

### 2026-12-15 — Caught while building (never reached the user)
- "Cannot assign property, use '$this.X'": locals named like properties (`$dataDir`, `$doc`, `$text`). Renamed.
- `[CallSession]::New()` resolved to the constructor → renamed `Create()`.
- `File.Replace(tmp, path, $null)` failed ("empty path"): `$null` became `""` → `NullString`.
- Unknown keys / dates: ConvertFrom-Json in PS 7 turns ISO strings into dates → own `[Json]` reader.
- An edit turned README.md's CRLF into LF, so the patch rewrote the whole file → before sending, read
  `git diff --stat`: a one-line change must show as one line. Run the tests after every edit, then patch.
