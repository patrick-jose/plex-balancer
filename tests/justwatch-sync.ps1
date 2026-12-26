$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
$python = Join-Path $script:TestRoot 'playlist-data\keep-venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { Write-Host 'Python is not set up (justwatch-sync.ps1 -Setup) - skipping'; exit 3 }
$checks = & $python -B (Join-Path $PSScriptRoot '_justwatch_sync_checks.py') | ConvertFrom-Json
Assert-True 'the JustWatch list is copied without changing it' $checks.copies
Assert-True 'with nothing to remove it asks about once a day' $checks.interval
Assert-True 'popular titles are saved in order, without the known ones' $checks.popular
Assert-True 'Brazilian titles are saved, and those made with other countries marked' $checks.brazil
Assert-True 'titles already seen on JustWatch are marked in both lists' $checks.seen
Assert-True 'without the popular titles the sync still works' $checks.popular_fails
Assert-True 'a preview removes nothing' $checks.preview
Assert-True 'a removal the list does not confirm is an error' $checks.unconfirmed
Assert-True 'after an error it waits before trying again' $checks.backs_off
Assert-True 'the first removal ever is one show only' $checks.first_one
Assert-True 'an answer still waiting on the page counts on the next run' $checks.next_run
Assert-True 'only marked shows are removed, never one answered otherwise since' $checks.only_marked
Assert-True 'a show leaves both the tracking and the watchlist' $checks.both_lists
Assert-True 'a removed show leaves the local list' $checks.confirmed
Assert-True 'it stops at the first show JustWatch does not remove' $checks.stops
Assert-True 'a damaged answers file stops every removal' $checks.damaged
Assert-True 'a list read halfway is refused' $checks.short
Assert-True 'a list that shrank by more than half is refused' $checks.shrunk
Assert-True 'the movie list is read whole, in parts JustWatch allows' $checks.films
Assert-True 'the first movie removal ever is one movie only' $checks.film_first
Assert-True 'only marked movies leave the watchlist' $checks.film_marked
Assert-True 'a refused sign-in says how to fix it' $checks.sign_in
$watch = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'watch.ps1'))
Assert-True 'the watcher syncs JustWatch before the playlist run' ($watch.IndexOf("'justwatch-sync.ps1'") -gt 0 -and $watch.IndexOf("'justwatch-sync.ps1'") -lt $watch.IndexOf("'playlist-manager.ps1'"))
Write-TestResult 'justwatch-sync'
