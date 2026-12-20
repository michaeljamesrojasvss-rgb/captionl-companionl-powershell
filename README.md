# Caption Companion — PowerShell edition

Windows Live Captions → chat bubbles for CSR calls, without AutoHotkey.
Runs on Windows PowerShell 5.1 (built into Windows), no admin rights, nothing to install.

## Start it
Double-click **`Start Caption Companion.bat`**. The black console window stays open while the app
runs; if anything goes wrong the error shows there and in `data\startup-error.log`.
(Don't use right-click → "Run with PowerShell": that window closes before you can read an error.)

**Run tests.bat** checks the logic (transcript, history file safety, helpers, Salesforce links, caller)
and that the code only uses what Windows PowerShell 5.1 understands.

Rules, architecture and the log of errors we hit (and how they're prevented): **CLAUDE.md**.

## Your data
`data\` next to the .bat: `call-history.json`, `call-helpers.json`, `live-captions.ini` — same formats
as the AutoHotkey app. On the first start they are *copied* from the AutoHotkey install
(`%LOCALAPPDATA%\CaptionCompanion\data`) if it exists; the AHK app keeps its own files.

## Layout
| File | What |
|---|---|
| `CaptionCompanion.ps1` | launcher: loads .NET, then `src\` in order |
| `src\Core.Transcript.ps1` | caption text helpers + bubbles (no UI) |
| `src\Core.Data.ps1` | paths, INI, JSON, call history (safe saves, recovery), log (no UI) |
| `src\Core.Calls.ps1` | helpers/prompts, Salesforce links, caller state (no UI) |
| `src\Native.ps1` | optional Windows API helpers (hotkey, 3CX on another desktop) |
| `src\Sources.ps1` | Live Captions reader + 3CX watcher (read-only, background) |
| `src\Ui.*.ps1` | windows |
| `tests\Run-Tests.ps1` | tests for the Core files |

Rules carried over from the AHK app: never click or type into 3CX; logs never hold caption,
note or prompt text; the history file is never overwritten when it can't be read.

## Steps
1. **Launcher + captions window** ← this drop
2. Call records: notes, New call / Discard call, autosave to `call-history.json`
3. Call history window + reviewing an old call
4. Helpers (buttons, prompts, copy to clipboard)
5. 3CX caller detection + Salesforce search
6. Tray menu + Ctrl+Shift+Alt+H
