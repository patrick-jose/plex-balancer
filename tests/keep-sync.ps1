$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
$python = Join-Path $script:TestRoot 'playlist-data\keep-venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { Write-Host 'gkeepapi is not installed (keep-sync.ps1 -Setup) - skipping'; exit 3 }
$checks = & $python (Join-Path $PSScriptRoot '_keep_sync_checks.py') | ConvertFrom-Json
Assert-True 'preview reports ticks but changes nothing' $checks.preview
Assert-True 'the list keeps the order of the note, highest copy first' $checks.order
Assert-True 'only films in Plex, watched films and repeats are ticked' $checks.ticks
Assert-True 'no entry is added to or deleted from the note' $checks.nothing_else
Assert-True 'a second run inside the interval does nothing' $checks.interval
Assert-True 'a new entry in the note reaches the list' $checks.added
Assert-True 'a preview shows the page changes and keeps their file' $checks.page
Assert-True 'Remove and Add on the page change the note, first or last' $checks.page_applied
Assert-True 'clearing them keeps the answers of the daily review' $checks.review_kept
Assert-True 'a show removed on the page leaves the note, every line of it' $checks.show_removed
Assert-True 'a show in Plex leaves the note, but a guessed match stays' $checks.show_owned
Assert-True 'a preview only reports the shows in Plex' $checks.show_owned_preview
Assert-True 'a show in Plex also leaves a plain text note' $checks.show_owned_text
Assert-True 'it waits while the shows note cannot be read' $checks.show_waits
Assert-True 'applied page changes are cleared and leave no history' $checks.page_no_history
Assert-True 'a damaged changes file is reported, not ignored' $checks.page_damaged
Assert-True 'a page change is never applied twice' $checks.page_once
Assert-True 'a half-read note is refused before any tick' $checks.short
Assert-True 'the shows note is copied without repeats, unchanged when nothing is in Plex' $checks.shows
Assert-True 'the day each show was added to the note is kept' $checks.shows_dated
Assert-True 'a missing shows note is reported and keeps the old list' $checks.shows_missing
Assert-True 'the shows note may also be plain text' $checks.shows_text
Assert-True 'a refused sign-in says how to fix it' $checks.sign_in
Assert-True 'a failed connection keeps the list and records the error' $checks.failure
$watch = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'watch.ps1'))
Assert-True 'the watcher syncs Keep before the playlist run' ($watch.IndexOf("'keep-sync.ps1'") -gt 0 -and $watch.IndexOf("'keep-sync.ps1'") -lt $watch.IndexOf("'playlist-manager.ps1'"))
Write-TestResult 'keep-sync'
