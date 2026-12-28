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
Assert-True 'without watched episodes there is nothing to do' $checks.watched_none
Assert-True 'a preview marks no episode' $checks.watched_preview
Assert-True 'only unseen episodes of the right show are marked' $checks.watched_marked
Assert-True 'an episode JustWatch does not have is reported' $checks.watched_absent
Assert-True 'without new watched episodes JustWatch is not asked' $checks.watched_quiet
Assert-True 'an episode unmarked by hand is not marked again' $checks.watched_once
Assert-True 'one show in trouble does not hold back the others' $checks.watched_trouble
Assert-True 'an episode JustWatch does not confirm stays open' $checks.watched_unconfirmed
Assert-True 'after the trouble the episode is marked' $checks.watched_retry
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
$file = Join-Path ([IO.Path]::GetTempPath()) ('watched-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $show = [pscustomobject]@{ Key = '5'; Title = 'Show'; Ids = @('plex://show/s', 'tmdb://77') }
    $episode = { param($Id, $Season, $Key) [pscustomobject]@{ Identity = $Id; Type = 'episode'; ShowKey = $Key; Season = $Season; Episode = 2; Title = 'Two' } }
    $read = { [IO.File]::ReadAllText($file) | ConvertFrom-Json | ForEach-Object { $_ } }
    Update-PlaylistWatchedEpisodes -Path $file -Shows @($show) -Watched @((& $episode 'plex://episode/a' 1 '5'), (& $episode 'local://b' 1 '5'), (& $episode 'plex://episode/c' 0 '5'), (& $episode 'plex://episode/d' 1 '6'))
    $saved = @(& $read)
    Assert-True 'watched episodes are saved with the TMDb id of the show' ($saved.Count -eq 1 -and $saved[0].Id -eq 'plex://episode/a' -and $saved[0].ShowTmdb -eq '77')
    Assert-True 'a single watched episode is still saved as a list' ([IO.File]::ReadAllText($file).TrimStart().StartsWith('['))
    Update-PlaylistWatchedEpisodes -Path $file
    Assert-Equal 'a watched episode stays after its show left Plex' @(& $read).Count 1
}
finally { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
$watch = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'watch.ps1'))
Assert-True 'the watcher syncs JustWatch before the playlist run' ($watch.IndexOf("'justwatch-sync.ps1'") -gt 0 -and $watch.IndexOf("'justwatch-sync.ps1'") -lt $watch.IndexOf("'playlist-manager.ps1'"))
Assert-True 'the watcher marks watched episodes after the playlist run' ($watch.IndexOf("@('-Watched')") -gt $watch.IndexOf("'playlist-manager.ps1'"))
Write-TestResult 'justwatch-sync'
