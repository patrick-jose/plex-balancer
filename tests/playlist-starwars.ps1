# The Star Wars section: order, progress, new titles and marks from the page. Offline.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('playlist-starwars-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $tmp)
try {
    $real = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'star-wars-order.json')) | ConvertFrom-Json
    $years = @($real.titles | ForEach-Object { [int]$_.year })
    Assert-Equal 'the order never goes back in time, so new titles have one place' ($years -join ',') (@($years | Sort-Object) -join ',')
    Assert-Equal 'no title is listed twice' @($real.titles | ForEach-Object { "$($_.type)/$($_.tmdbId)" } | Select-Object -Unique).Count $real.titles.Count
    Assert-True 'every era of the order is known' (-not @($real.titles | Where-Object { $_.era -notin $real.eras.name }).Count)

    $wiki = @"
{{MediaRow|F|film|unpublished=1|date=[[25,000 BBY]]<ref name="x">{{FilmDate|X}} [[1 ABY]]</ref>}}
|| [[Untitled Star Wars film (Someone)|Untitled ''Star Wars'' film (Someone)]]
|data-sort-value=9999 |
{{MediaRow|TV|tv|date=c. [[17 BBY]]<ref name="y" />}}
|| {{MSL|Chapter 1: The Start}} &dagger;
|| 2026-04-06
{{MediaRow|C|comic|date=[[9 ABY]]}}
|| ''[[A Comic]]''
|| 2020-01-01
{{MediaRow|F|film|date=}}
|| ''[[Star Wars: Duo]]'' *<small>Prologue occurs in [[13 BBY]].</small>
|| 2026-05-22
{{MediaRow|F|film|unpublished=1|date=[[40 ABY]]}}
|| ''[[Star Wars: Later <b>]]''
|| 2099-05-28
{{MediaRow|F|film|unpublished=1|date=}}
|| [[Lost (film)|''Lost'']] &dagger;
|data-sort-value=9999 |
"@
    $rows = @(ConvertFrom-PlaylistCanonTimeline $wiki)
    Assert-Equal 'films and episodes are read, comics are not' (@($rows | ForEach-Object { "$($_.Title)=$($_.Year)" }) -join ';') 'Untitled Star Wars film (Someone)=-25000;Chapter 1: The Start=-17;Star Wars: Duo=9;Star Wars: Later <b>=40;Lost='
    Assert-Equal 'a rough date reads as one' $rows[1].When 'About 17 BBY'

    $script:Down = $false; $script:Seen = @{}; $script:NewSeason = $false; $script:Discover = $true
    function Get-PlaylistCanonTimeline { param([string]$CachePath) return [pscustomobject]@{ Rows = $rows; Failure = '' } }
    function Get-PlaylistMetadata {
        param([string]$Path)
        if ($script:Down) { throw 'offline' }
        if ($Path -like 'discover/movie*') { return [pscustomobject]@{ total_pages = 1; results = @(if ($script:Discover) {
            [pscustomobject]@{ id = 900; title = 'Star Wars: Later <b>'; release_date = '2099-05-26'; genre_ids = @(28) }
            [pscustomobject]@{ id = 901; title = 'Duo'; release_date = '2026-05-20'; genre_ids = @(28) }
            [pscustomobject]@{ id = 902; title = 'LEGO Star Wars: Duo'; release_date = '2099-01-01'; genre_ids = @(16) }
            [pscustomobject]@{ id = 903; title = 'Star Wars: The Making'; release_date = '2099-01-01'; genre_ids = @(99) }
            [pscustomobject]@{ id = 904; title = 'Indiana Jones Again'; release_date = '2099-01-01'; genre_ids = @(12) }
            [pscustomobject]@{ id = 905; title = 'Star Wars: Mystery'; release_date = '2099-02-02'; genre_ids = @(12) } }) } }
        if ($Path -like 'discover/tv*') { return [pscustomobject]@{ total_pages = 1; results = @([pscustomobject]@{ id = 800; name = 'Star Wars: Shadow'; first_air_date = '2026-04-06'; genre_ids = @(16) }) } }
        if ($Path -like 'tv/800/season/1') { return [pscustomobject]@{ episodes = @([pscustomobject]@{ name = 'Chapter 1: The Start'; air_date = '2026-04-06' }) } }
        $id = [regex]::Match($Path, '^(?:movie|tv)/(\d+)').Groups[1].Value
        if ($Path -like 'movie/*') { return [pscustomobject]@{ id = $id; release_date = $(if ($id -eq '900') { '2099-05-26' } elseif ($id -eq '905') { '2099-02-02' } else { '2000-01-01' }); runtime = 120; poster_path = '/p.jpg'; overview = "Plot <$id>"; imdb_id = "tt$id" } }
        $last = if ($script:NewSeason -and $id -eq '1') { (Get-Date).ToString('yyyy-MM-dd') } else { '2024-07-01' }
        return [pscustomobject]@{ id = $id; name = "Show $id"; original_name = "Show $id"; status = 'Returning Series'; first_air_date = '2024-06-01'; last_air_date = $last; seasons = @([pscustomobject]@{ season_number = 1; air_date = '2024-06-01' })
            next_episode_to_air = $null; number_of_episodes = 4; episode_run_time = @(30); original_language = 'en'; overview = 'Plot'; poster_path = '/s.jpg'; external_ids = [pscustomobject]@{ imdb_id = "tt$id" } }
    }
    function Invoke-PlaylistPlexAccount { param([string]$Path, [string]$Site) if ($Site -eq 'metadata') { return [xml]"<MediaContainer><Video guid='plex://movie/m$([regex]::Match($Path, '\d+$').Value)'/></MediaContainer>" }; $id = [regex]::Match($Path, 'm(\d+)').Groups[1].Value; return [xml]"<MediaContainer><UserState viewCount='$([int][bool]$script:Seen[$id])'/></MediaContainer>" }
    $script:Views = @{}
    function Add-PlaylistShowProgress { param([object[]]$Items, [string]$CachePath) foreach ($item in $Items) { $item | Add-Member -NotePropertyName Progress -NotePropertyValue $(if ($script:Views[$item.Id]) { Get-PlaylistNextEpisode $script:Views[$item.Id] }) -Force }; return '' }

    $orderPath = Join-Path $tmp 'order.json'; $statePath = Join-Path $tmp 'star-wars.json'; $changesPath = Join-Path $tmp 'page-changes.json'
    $title = { param($Type, $Id, $Name, $Year, $Era) [ordered]@{ type = $Type; tmdbId = "$Id"; title = $Name; label = ''; year = $Year; when = ''; era = $Era } }
    [IO.File]::WriteAllText($orderPath, (ConvertTo-Json -Depth 5 -InputObject ([ordered]@{ newSince = '2026-01-01'; eras = @([ordered]@{ name = 'Old'; from = -500 }, [ordered]@{ name = 'Empire'; from = -19 }, [ordered]@{ name = 'Late'; from = 36 })
        titles = @((& $title 'tv' 1 'First' -132 'Old'), (& $title 'movie' 2 'Second' -32 'Old'), (& $title 'tv' 3 'Third' -22 'Old'), (& $title 'movie' 4 'Fourth' -10 'Empire'), (& $title 'movie' 5 'Fifth' 9 'Empire')) })))
    $mark = { param([object[]]$Events) [IO.File]::WriteAllText($changesPath, (ConvertTo-Json -Depth 5 -InputObject ([ordered]@{ app = 'plex-balancer'; changes = @(); starwars = @($Events) }))) }
    $event = { param($Second, $Id, $Watched) [ordered]@{ at = '2026-12-01T10:00:{0:00}.000Z' -f $Second; id = $Id; watched = $Watched } }
    $run = { param($Library = @(), $Shows = @()) Get-PlaylistStarWars -OrderPath $orderPath -StatePath $statePath -TimelinePath 'x' -ViewsPath 'x' -ChangesPath $changesPath -Library $Library -Shows $Shows }

    $r = & $run
    Assert-Equal 'new titles go where the story puts them' (@($r.Items.Title) -join ',') 'First,Second,Third,Shadow,Fourth,Fifth,Duo,Later <b>'
    Assert-Equal 'each in its era' (@($r.Items | Where-Object { $_.TmdbId -in '800', '901', '900' } | ForEach-Object Era) -join ',') 'Empire,Empire,Late'
    Assert-Equal 'only an unplaced Star Wars title waits apart; LEGO, documentaries and others are left out' (@($r.Loose.Title) -join ',') 'Mystery'
    Assert-Equal 'announced films without a date are named' ($r.Announced -join ',') 'Untitled Star Wars film (Someone),Lost'
    Assert-True 'nothing is watched at first' (-not @($r.Items | Where-Object Done).Count -and -not $r.Warnings.Count)
    $script:Discover = $false
    Assert-Equal 'a title once found stays' @((& $run).Items).Count 8

    & $mark @((& $event 1 'tv/1' $true), (& $event 2 'movie/2' $true), (& $event 3 'movie/4' $true), (& $event 4 'movie/4' $false), (& $event 5 'evil/../9' $true))
    $r = & $run
    Assert-Equal 'marks from the page count, and undo takes one back' (@($r.Items | Where-Object Done | ForEach-Object Title) -join ',') 'First,Second'
    [IO.File]::WriteAllText($changesPath, '{broken')
    Assert-Equal 'a damaged file loses no mark' @((& $run).Items | Where-Object Done).Count 2
    $script:NewSeason = $true
    Assert-True 'a new season opens a finished show again' (-not (& $run).Items[0].Done)
    $script:NewSeason = $false

    $episode = { param($Number, $Seen, $Date = '2024-06-01') [pscustomobject]@{ S = 1; E = $Number; Title = "Part <$Number>"; Date = $Date; Seen = $Seen } }
    $script:Views['3'] = @((& $episode 1 '2026-01-01'), (& $episode 2 ''), (& $episode 3 '2026-01-02'), (& $episode 4 ''))
    $show = [pscustomobject]@{ Ids = @('tmdb://3'); Key = '77' }
    $local = [pscustomobject]@{ Type = 'episode'; Ids = @('tmdb://1'); ShowKey = '77'; Season = 1; Episode = 4; Watched = $false }
    $r = & $run @($local) @($show); $third = $r.Items[2]
    Assert-True 'the next episode follows the furthest watched one, and is ready in Plex' ($third.Progress.Next.E -eq 4 -and $third.InPlex -and -not $third.Done)

    $page = Join-Path $tmp 'page.html'
    Write-PlaylistDownloadList -Path $page -StarWars $r -SearchUrl 'https://example.com/?q={query}'
    $text = [IO.File]::ReadAllText($page)
    Assert-True 'the page says where the user is' ($text -match 'data-saga="tv/3"[^>]*>(?:(?!</li>)[\s\S])*You are here(?:(?!</li>)[\s\S])*Next: S01E04(?:(?!</li>)[\s\S])*Ready in Plex')
    Assert-True 'Star Wars has its own area, linked from the top' ($text.Contains('id="area-starwars" data-area="starwars"') -and $text.Contains('href="#area-starwars"') -and -not $text.Contains('data-area="movies"'))
    Assert-Equal 'every area is closed' ([regex]::Matches($text, '<div\b')).Count ([regex]::Matches($text, '</div>')).Count
    Assert-Equal 'only two cards show' ([regex]::Matches($text, 'data-saga="[^"]+"(?! hidden)')).Count 2
    Assert-Equal 'one row is current' ([regex]::Matches($text, 'aria-current="step"')).Count 1
    Assert-True 'names are escaped' ($text.Contains('Later &lt;b&gt;') -and $text.Contains('Part &lt;4&gt;') -and -not $text.Contains('Later <b>'))
    Assert-True 'coming titles show date and place' ($text -match '26 May 2099' -and $text -match 'After Duo' -and $text -match 'Place in the story not known yet')

    $script:Views['3'] = @((& $episode 1 '2026-01-01'), (& $episode 2 '2026-01-02'), (& $episode 3 '' '2099-01-01'))
    Assert-True 'a show is done when nothing released is left' (& $run).Items[2].Done
    $script:Seen['4'] = $true
    $saved = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
    foreach ($entry in $saved.Entries) { $entry.AskedAt = '' }
    Write-PlaylistJson -Path $statePath -Value $saved
    Assert-True 'a film watched on the account is done' (& $run).Items[4].Done
    $script:Seen.Clear(); $script:Down = $true
    $r = & $run
    Assert-True 'without TMDb the section stays as it was' ($r.Items.Count -eq 8 -and $r.Items[4].Done -and $r.Items[2].Done -and $r.Items[7].Date -eq '2099-05-26' -and $r.Warnings.Count)

    $film = [pscustomobject]@{ release_date = '2027-05-26'; release_dates = [pscustomobject]@{ results = @([pscustomobject]@{ iso_3166_1 = 'US'; release_dates = @([pscustomobject]@{ type = 1; release_date = '2027-05-20T00:00:00.000Z' }, [pscustomobject]@{ type = 3; release_date = '2027-05-28T00:00:00.000Z' }) }, [pscustomobject]@{ iso_3166_1 = 'BR'; release_dates = @([pscustomobject]@{ type = 3; release_date = '2027-05-27T00:00:00.000Z' }) }) } }
    Assert-Equal 'the cinema date is the one of the user country' ((ConvertTo-PlaylistFilmFacts $film 'BR').Date + ' ' + (ConvertTo-PlaylistFilmFacts $film 'JP').Date) '2027-05-27 2027-05-28'
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
Write-TestResult 'playlist-starwars'
