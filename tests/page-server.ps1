# The download page on the home network: what the server gives out, and several devices changing it.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
$python = Join-Path $script:TestRoot 'playlist-data\keep-venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { Write-Host 'playwright is not installed (keep-sync.ps1 -Setup) - skipping'; exit 3 }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('page-server-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory (Join-Path $tmp 'playlist-data\icons'))
try {
    $shows = @(1..4 | ForEach-Object { [ordered]@{ id = "ts$_"; title = "Show $_"; year = 2019; path = "/br/serie/show-$_"; tmdbId = "$_"; imdbId = '' } })
    $listPath = Join-Path $tmp 'justwatch.json'
    [IO.File]::WriteAllText($listPath, (ConvertTo-Json -InputObject ([ordered]@{ app = 'plex-balancer-justwatch'; total = 4; shows = $shows }) -Depth 5))
    function Get-PlaylistMetadata {
        param([string]$Path)
        $id = [int]([regex]::Match($Path, '^tv/(\d+)').Groups[1].Value)
        return [pscustomobject]@{ id = $id; name = "Show $id"; original_name = "Show $id"; status = 'Ended'; type = 'Scripted'; first_air_date = '2019-01-01'; last_air_date = '2021-02-02'
            seasons = @([pscustomobject]@{ season_number = 1; air_date = '2019-01-01' }); next_episode_to_air = $null; number_of_episodes = 10; episode_run_time = @(60); original_language = 'en'; overview = 'Plot'
            poster_path = ''; external_ids = [pscustomobject]@{ imdb_id = "tt$id" } }
    }
    $review = Get-PlaylistReview -ListPath $listPath -StatePath (Join-Path $tmp 'review.json') -ChangesPath (Join-Path $tmp 'none.json')
    $movies = [pscustomobject]@{ Unreleased = 0; Missing = @('Alpha', 'Bravo', 'Charlie', 'Delta' | ForEach-Object { [pscustomobject]@{ Title = $_; ReleaseDate = '2001-01-01'; Query = $_; Matched = $true; Id = "tmdb://$_"; Poster = ''; Note = $_ } }) }
    Write-PlaylistDownloadList -Path (Join-Path $tmp 'LIBRARY-MISSING.html') -Movies $movies -Review $review -SyncedChange '2026-01-01T10:00:00.000Z'
    $checks = & $python -B (Join-Path $PSScriptRoot '_page_server_checks.py') $tmp | ConvertFrom-Json
    Assert-True 'the page and its icons are served' $checks.served
    Assert-True 'no other file can be reached' $checks.private
    Assert-True 'another website cannot read or write through this address' $checks.foreign
    Assert-True 'damaged, oversized and future changes are refused' $checks.refused
    Assert-True 'an outdated save is refused, not written over newer changes' $checks.outdated
    Assert-True 'changes from two devices are both kept' $checks.both
    Assert-True 'undo on one device leaves the changes of the other' $checks.undo
    Assert-True 'a device sees what the others changed' $checks.seen
    Assert-True 'review answers from two devices are both kept' $checks.review
    Assert-True 'answers the page does not show are kept' $checks.untouched
    Assert-True 'a wrong clock on a device does not lose or block answers' $checks.clock
    Assert-True 'without the PC a change waits, and is saved later' $checks.offline
    Assert-True 'a change applied by the hourly sync does not come back' $checks.applied
    Assert-True 'the page has no script errors' $checks.errors
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
Write-TestResult 'page-server'
