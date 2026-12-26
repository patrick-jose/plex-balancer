# The daily review: random pool, answers from the page, and the JustWatch import. Offline.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
function Assert-Refused { param([string]$Label, [scriptblock]$Action) $refused = $false; try { [void](& $Action) } catch { $refused = $true }; Assert-True $Label $refused }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('playlist-review-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $tmp)
try {
    $script:Asked = 0; $script:Down = $false
    function Get-PlaylistMetadata {
        param([string]$Path)
        $script:Asked++
        if ($script:Down) { throw 'offline' }
        if ($Path -like 'search/*') { return [pscustomobject]@{ results = @() } }
        $id = [int]([regex]::Match($Path, '^tv/(\d+)').Groups[1].Value)
        return [pscustomobject]@{ id = $id; name = "Show <$id>"; original_name = "Show <$id>"; status = 'Ended'; type = 'Scripted'; first_air_date = '2019-01-01'; last_air_date = '2021-02-02'
            seasons = @([pscustomobject]@{ season_number = 1; air_date = '2019-01-01' }); next_episode_to_air = $null; number_of_episodes = 10; episode_run_time = @(60); original_language = 'en'; overview = 'A </script><b>plot</b>'
            poster_path = '/p.jpg'; external_ids = [pscustomobject]@{ imdb_id = "tt$id" } }
    }
    # The Plex account: ids in Viewed were watched, on this server or elsewhere.
    $script:Viewed = @{}; $script:AccountDown = $false; $script:AccountAsked = 0
    function Invoke-PlaylistPlexAccount {
        param([string]$Path, [string]$Site)
        $script:AccountAsked++
        if ($script:AccountDown) { throw 'The Plex account did not answer.' }
        if ($Site -eq 'metadata') { return [xml]"<MediaContainer><Video guid='plex://x/$(if ($Path -like '*type=1&*') { 'm' } else { 's' })$([regex]::Match($Path, '\d+$').Value)'/></MediaContainer>" }
        $id = $Path.Split('/')[0]; $field = if ($id[0] -eq 'm') { 'viewCount' } else { 'viewedLeafCount' }
        return [xml]"<MediaContainer><UserState $field='$([int][bool]$script:Viewed[$id])'/></MediaContainer>"
    }
    $listPath = Join-Path $tmp 'justwatch.json'; $statePath = Join-Path $tmp 'review.json'; $changesPath = Join-Path $tmp 'page-changes.json'
    $export = Join-Path $tmp 'export.json'
    $save = {
        param([int[]]$Ids, [string]$To)
        $shows = @($Ids | ForEach-Object { [ordered]@{ id = "ts$_"; title = "Show $_"; year = 2019; path = "/br/serie/show-$_"; tmdbId = $(if ($_ -eq 60) { '' } else { "$_" }); imdbId = '' } })
        [IO.File]::WriteAllText($To, (ConvertTo-Json -InputObject ([ordered]@{ app = 'plex-balancer-justwatch'; total = $shows.Count; shows = $shows }) -Depth 5))
    }
    $answer = {
        param([object[]]$Events)
        [IO.File]::WriteAllText($changesPath, (ConvertTo-Json -InputObject ([ordered]@{ app = 'plex-balancer'; changes = @(); shows = @($Events) }) -Depth 5))
    }
    $event = { param($Second, $Id, $Choice, $Next = $false) [ordered]@{ at = '2026-01-01T10:00:{0:00}.000Z' -f $Second; id = $Id; choice = $Choice; next = $Next } }
    $review = { param($Pool = 10, $PerRun = 5, $Library = @()) Get-PlaylistReview -ListPath $listPath -StatePath $statePath -ChangesPath $changesPath -PoolSize $Pool -PerRun $PerRun -Shows $Library }

    Assert-True 'without a JustWatch list there is no review' ($null -eq (& $review))
    & $save (1..60) $listPath
    $script:Down = $true
    $r = & $review
    Assert-True 'without TMDb the review stops asking early and stays empty' ($r.Items.Count -eq 0 -and $r.Failed -eq 3 -and $script:Asked -eq 3 -and $r.Left -eq 60)
    $script:Down = $false
    $r = & $review
    Assert-True 'a run prepares only a few shows' ($r.Items.Count -eq 5 -and $r.Left -eq 60)
    $first = @($r.Items.Id)
    $r = & $review
    Assert-True 'prepared shows stay until answered' ($r.Items.Count -eq 10 -and -not (Compare-Object $first @($r.Items.Id | Select-Object -First 5)))
    $script:Asked = 0
    Assert-True 'a full pool asks TMDb for nothing' ((& $review).Items.Count -eq 10 -and $script:Asked -eq 0)
    $orders = @(1..5 | ForEach-Object { Remove-Item -LiteralPath $statePath; (@((& $review).Items.Id) -join ',') } | Select-Object -Unique)
    Assert-True 'the shows are picked at random' ($orders.Count -gt 1)

    [void](& $review)
    $ids = @((& $review).Items.Id)
    # Show 60 has no TMDb id, so it goes last: the checks below need one for the shows they pick.
    $ids = @($ids | Where-Object { $_ -ne 'ts60' }) + @($ids | Where-Object { $_ -eq 'ts60' })
    & $answer @((& $event 1 $ids[0] 'keep' $true), (& $event 2 $ids[1] 'remove'), (& $event 3 $ids[2] 'later'), (& $event 4 $ids[3] 'keep'), (& $event 5 'ts999' 'remove'), (& $event 6 $ids[4] 'nonsense'))
    $r = & $review 10 0
    Assert-True 'answers from the page are stored' ($r.Kept.Count -eq 2 -and $r.Removed.Count -eq 1 -and $r.Removed[0].Id -eq $ids[1] -and $r.Applied -eq '2026-01-01T10:00:06.000Z')
    Assert-True '"Not sure" leaves the pool but still counts as open' ($r.Left -eq 57 -and $r.Items.Count -eq 6 -and $ids[2] -notin $r.Items.Id)
    Assert-True 'only the shows picked for it join the shows to consider' ($r.Next.Count -eq 1 -and $r.Next[0].TmdbId -eq $ids[0].Substring(2))
    $r = & $review 60 60
    Assert-True 'decided shows never return, "Not sure" only after the rest' ($r.Items.Count -eq 57 -and $r.Items[-1].Id -eq $ids[2] -and -not @($r.Items.Id | Where-Object { $_ -in $ids[0], $ids[1], $ids[3] }).Count)
    Assert-True 'a show TMDb does not know can still be reviewed' (@($r.Items | Where-Object { $_.Id -eq 'ts60' -and $_.Title -eq 'Show 60' }).Count -eq 1 -or 'ts60' -in $ids)
    & $answer @((& $event 2 $ids[1] 'keep'), (& $event 7 $ids[3] 'clear'))
    $r = & $review 60 60
    Assert-True 'an answer is applied once, and undo opens the show again' ($r.Removed.Count -eq 1 -and $r.Kept.Count -eq 1 -and $ids[3] -in $r.Items.Id)
    [IO.File]::WriteAllText($changesPath, '{broken')
    Assert-True 'a damaged answers file loses nothing' ((& $review).Kept.Count -eq 1)

    $r = & $review 60 60 @([pscustomobject]@{ Ids = @('tmdb://' + $ids[3].Substring(2)) })
    Assert-True 'a show already in Plex is marked' (@($r.Items | Where-Object InPlex).Count -eq 1 -and @($r.Items | Where-Object InPlex)[0].Id -eq $ids[3])

    $page = Join-Path $tmp 'page.html'
    Write-PlaylistDownloadList -Path $page -Review $r
    $text = [IO.File]::ReadAllText($page)
    $json = [regex]::Match($text, '(?s)id="review-data">(.*?)</script>').Groups[1].Value | ConvertFrom-Json
    Assert-True 'the page carries the state and the cleanup script' ($json.left -eq 58 -and $json.kept.Count -eq 1 -and $json.removed.Count -eq 1 -and $json.script.Contains('/*REMOVE*/[]'))
    Assert-True 'show texts are escaped in the review' ($text.Contains('A &lt;/script&gt;&lt;b&gt;plot') -and $text.Contains('Show &lt;'))
    Assert-Equal 'all cards start hidden, so the list never shows at once' ([regex]::Matches($text, '<li class="cand" data-review="[^"]+" tabindex="-1" hidden')).Count $r.Items.Count

    Assert-Equal 'the text scrolls apart from the answers, which stay in one place' ([regex]::Matches($text, '<div class="what"><div class="about">(?:(?!</li>)[\s\S])*?</p>\s*</div><div class="acts choose"></div><div class="acts links">')).Count $r.Items.Count
    Assert-True 'the row of links is as tall without any link' ($text.Contains('.review .links { min-height: 48px;'))

    Assert-True 'without the automatic sync the page offers the manual cleanup' ($text -match '</p><p><button type="button" class="drop" id="review-copy"')
    [IO.File]::WriteAllText((Join-Path $tmp 'justwatch-sync.json'), '{"LastSuccess":"2026-01-02T03:04:05","Error":""}')
    Write-PlaylistDownloadList -Path $page -Review (& $review 60 60)
    $synced = [IO.File]::ReadAllText($page)
    Assert-True 'with it, removal needs no more steps' ($synced.Contains('Last synced: 2026-01-02 03:04.') -and $synced -match '<p hidden><button type="button" class="drop" id="review-copy"')
    Write-PlaylistDownloadList -Path $page -Review $r -Shows ([pscustomobject]@{ Items = @(); Owned = @(); Unmatched = @('Some Show') })
    $both = [IO.File]::ReadAllText($page)
    Assert-True 'the review is the first section after the title' ($both.IndexOf('<h1>') -gt 0 -and $both.IndexOf('id="area-review"') -gt $both.IndexOf('<h1>') -and $both.IndexOf('<section id="review"') -lt $both.IndexOf('<section id="shows"'))
    $all = [pscustomobject]@{ Show = 'Late Show'; Season = 1; Episode = 2; AirDate = '2026-01-01' }
    Write-PlaylistDownloadList -Path $page -Review $r -DownloadItems @($all) -Movies ([pscustomobject]@{ Missing = @(); Unreleased = 0 }) -Shows ([pscustomobject]@{ Items = @(); Owned = @(); Unmatched = @('Some Show') })
    $areas = @([regex]::Matches([IO.File]::ReadAllText($page), 'class="area" id="area-(\w+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|'
    Assert-Equal 'the areas follow the order review, movies, shows' $areas 'review|movies|series'
    # Picked shows join the ones from the note, by their exact id.
    $note = Join-Path $tmp 'series.txt'
    $w = Get-PlaylistWantedShows -ListPath $note -StatePath (Join-Path $tmp 'series-tmdb.json') -Picks $r.Next
    Assert-True 'a picked show is considered even without the note' ($w.Items.Count -eq 1 -and $w.Items[0].Id -eq $ids[0].Substring(2) -and $w.Picked)
    Assert-True 'nothing is written to the note' (-not (Test-Path -LiteralPath $note))

    # Movies are reviewed the same way, from their own list and with their own answers.
    function Get-PlaylistMetadata {
        param([string]$Path)
        $id = [int]([regex]::Match($Path, '^movie/(\d+)').Groups[1].Value)
        [pscustomobject]@{ title = "Film <$id>"; original_title = 'Outro'; original_language = 'pt'; release_date = $(if ($id -eq 1) { '2999-01-02' } else { '2011-05-06' }); runtime = 125; genres = @([pscustomobject]@{ name = 'Drama' }); overview = 'Plot'; poster_path = '/m.jpg'; imdb_id = "tt$id"
            credits = [pscustomobject]@{ crew = @([pscustomobject]@{ job = 'Director'; name = 'Ana' }); cast = @([pscustomobject]@{ name = 'Bia' }, [pscustomobject]@{ name = 'Caio' }) } }
    }
    $filmList = Join-Path $tmp 'justwatch-movies.json'; $filmState = Join-Path $tmp 'review-movies.json'; $before = [IO.File]::ReadAllText($statePath)
    [IO.File]::WriteAllText($filmList, (ConvertTo-Json -InputObject ([ordered]@{ app = 'plex-balancer-justwatch'; total = 6; movies = @(1..6 | ForEach-Object { [ordered]@{ id = "tm$_"; title = "Film $_"; year = 2011; path = "/br/filme/f-$_"; tmdbId = "$_"; imdbId = '' } }) }) -Depth 5))
    [IO.File]::WriteAllText($changesPath, (ConvertTo-Json -InputObject ([ordered]@{ app = 'plex-balancer'; changes = @(); shows = @((& $event 50 $ids[3] 'remove')); movies = @((& $event 1 'tm5' 'keep' $true), (& $event 2 'tm6' 'remove')) }) -Depth 5))
    $films = Get-PlaylistReview -Kind movies -ListPath $filmList -StatePath $filmState -ChangesPath $changesPath -Shows @([pscustomobject]@{ Ids = @('tmdb://2') }) -WatchedIds @('tmdb://3')
    Assert-True 'movies have their own list and answers' ($films.Items.Count -eq 3 -and $films.Left -eq 3 -and $films.Kept[0].Id -eq 'tm5' -and $films.Removed[0].Id -eq 'tm6' -and [IO.File]::ReadAllText($statePath) -ceq $before)
    Write-PlaylistDownloadList -Path $page -Review $r -MovieReview $films -Movies ([pscustomobject]@{ Missing = @([pscustomobject]@{ Title = 'Film 4'; Id = 'tmdb://4'; Query = 'Film 4'; Matched = $true; ReleaseDate = '2011-05-06'; Note = 'Film 4' }); Unreleased = 0 })
    $filmText = [IO.File]::ReadAllText($page)
    Assert-True 'both reviews share one area, with tabs' (([regex]::Matches($filmText, 'class="area" id="area-review"')).Count -eq 1 -and $filmText.Contains('id="review-tabs"') -and $filmText.Contains('<section id="review" ') -and $filmText.Contains('<section id="movie-review" '))
    Assert-True 'a movie shows its year, length and people' ($filmText.Contains('2h05') -and $filmText.Contains('Directed by Ana, with Bia, Caio') -and $filmText.Contains('Film &lt;2&gt;') -and $filmText.Contains('Out 2999-01-02'))
    Assert-True 'movies in Plex or already listed say so, a watched one is not shown' ($filmText.Contains('Already in your Plex library') -and -not $filmText.Contains('data-review="tm3"') -and $filmText.Contains('Already in your download list') -and ([regex]::Matches($filmText, ' data-known')).Count -eq 2)
    Assert-True 'the script to paste by hand stays with the shows' (([regex]::Matches($filmText, 'id="(movie-)?review-copy"')).Count -eq 1)
    # A failing sync says so above the card, with the next try, on both tabs.
    Assert-True 'a healthy sync shows no warning' (-not $synced.Contains('class="sync-warning"') -and $synced.Contains('it tries again about 4 hours later'))
    $failing = {
        param($Message)
        $r.Sync = [pscustomobject]@{ Error = $Message; LastAttempt = '2026-01-02T22:09:07' }
        $films.Sync = $r.Sync
        Write-PlaylistDownloadList -Path $page -Review $r -MovieReview $films
        [IO.File]::ReadAllText($page)
    }
    $failed = & $failing 'JustWatch <down>'
    Assert-Equal 'a failing sync warns on both tabs' ([regex]::Matches($failed, 'class="sync-warning"[^>]*>JustWatch sync is failing\. It tries again on the first hourly run after 2026-01-03 02:09\.')).Count 2
    Assert-Equal 'the details give the error and when it happened' ([regex]::Matches($failed, 'failed on 2026-01-02 22:09: JustWatch &lt;down&gt;\. It tries again')).Count 2
    Assert-True 'while it fails the shows keep the manual cleanup' ($failed.Contains('Meanwhile, by hand: Copy the cleanup') -and $failed -match '</p><p><button type="button" class="drop" id="review-copy"')
    $refused = & $failing 'JustWatch no longer accepts the saved sign-in: run justwatch-sync.ps1 -Setup again'
    Assert-True 'a refused sign-in asks for the setup, not for patience' (([regex]::Matches($refused, 'class="sync-warning"[^>]*>JustWatch sync is failing\. Trying again cannot fix this: run justwatch-sync\.ps1 -Setup')).Count -eq 2 -and -not $refused.Contains('It tries again'))
    & $answer @()

    # Popular titles from outside the list are mixed in, and an answered one never returns.
    $hits = Join-Path $tmp 'justwatch-popular-movies.json'; $hitState = Join-Path $tmp 'review-hits.json'
    $popular = {
        param([int[]]$Ids)
        [IO.File]::WriteAllText($hits, (ConvertTo-Json -InputObject ([ordered]@{ movies = @($Ids | ForEach-Object { [ordered]@{ id = "tm$_"; title = "Hit $_"; year = 2020; path = "/br/filme/h-$_"; tmdbId = "$_"; imdbId = '' } }) }) -Depth 5))
    }
    $mixed = { param($Size = 3) Get-PlaylistReview -Kind movies -ListPath $filmList -StatePath $hitState -ChangesPath $changesPath -PopularPath $hits -PopularPool $Size -PopularPerRun $Size -Shows @([pscustomobject]@{ Ids = @('tmdb://101') }) -WatchedIds @('tmdb://102') -SkipIds @('103') }
    & $popular @(6, 101, 102, 103, 104, 105, 106, 107)
    $h = & $mixed
    $extras = @($h.Items | Where-Object Outside)
    Assert-True 'popular titles join the own ones' ($h.Items.Count -eq 9 -and $extras.Count -eq 3 -and $h.Left -eq 9)
    Assert-True 'known, owned, watched and noted titles are not suggested' (-not @($extras | Where-Object { $_.Id -notin 'tm104', 'tm105', 'tm106', 'tm107' }).Count)
    Write-PlaylistDownloadList -Path $page -MovieReview $h
    Assert-Equal 'the page marks popular cards for its script only' ([regex]::Matches([IO.File]::ReadAllText($page), '<li class="cand"[^>]* data-popular')).Count 3
    & $popular @(104..107)
    [IO.File]::WriteAllText($changesPath, (ConvertTo-Json -InputObject ([ordered]@{ movies = @([ordered]@{ at = '2026-01-01T10:00:01.000Z'; id = $extras[0].Id; title = 'Hit'; choice = 'remove'; next = $false }, [ordered]@{ at = '2026-01-01T10:00:02.000Z'; id = $extras[1].Id; title = 'Hit'; choice = 'keep'; next = $false }, [ordered]@{ at = '2026-01-01T10:00:03.000Z'; id = $extras[2].Id; title = 'Hit'; choice = 'later'; next = $false }) }) -Depth 5))
    $h = & $mixed 10
    Assert-True 'an answered popular title is not suggested again' (@($h.Items | Where-Object Outside).Count -eq 2 -and @($h.Items | Where-Object { $_.Id -eq $extras[0].Id -or $_.Id -eq $extras[1].Id }).Count -eq 0)
    Assert-True 'a popular title does not wait to leave JustWatch' ($h.Removed.Count -eq 0 -and $h.Kept.Count -eq 1)
    # justwatch_sync.py has already taken tm50 off the list when its answer is stored.
    & $popular @(50, 104)
    [IO.File]::WriteAllText($changesPath, '{"movies":[{"at":"2026-01-01T10:00:09.000Z","id":"tm50","title":"Film 50","choice":"remove","next":false}]}')
    [void](& $mixed 10); [IO.File]::WriteAllText($changesPath, '{"movies":[]}')
    Assert-True 'a title removed from JustWatch does not return as a popular one' ('tm50' -notin (& $mixed 10).Items.Id)
    [IO.File]::WriteAllText($hits, '{broken')
    Assert-True 'a damaged popular list costs nothing' ((& $mixed 10).Items.Count -ge 6)
    & $answer @()

    # Brazilian titles come from their own list; films made with other countries must be in Portuguese.
    function Get-PlaylistMetadata {
        param([string]$Path)
        $id = [int]([regex]::Match($Path, '^movie/(\d+)').Groups[1].Value)
        [pscustomobject]@{ title = "Film $id"; original_title = "Film $id"; original_language = $(if ($id -eq 203) { 'en' } else { 'pt' }); release_date = '2011-05-06'; runtime = 90; imdb_id = "tt$id" }
    }
    $homeList = Join-Path $tmp 'justwatch-brazil-movies.json'; $homeState = Join-Path $tmp 'review-home.json'
    $film = { param($Id, $Shared = $false) [ordered]@{ id = "tm$Id"; title = "Film $Id"; year = 2011; path = "/br/filme/f-$Id"; tmdbId = "$Id"; imdbId = ''; shared = $Shared } }
    [IO.File]::WriteAllText($homeList, (ConvertTo-Json -InputObject ([ordered]@{ movies = @((& $film 1), (& $film 201), (& $film 202 $true), (& $film 203 $true), (& $film 204), (& $film 205)) }) -Depth 5))
    & $popular @(201, 301, 302)
    $script:Viewed = @{ m204 = $true; m301 = $true; m2 = $true }
    $mix = { Get-PlaylistReview -Kind movies -ListPath $filmList -StatePath $homeState -ChangesPath $changesPath -PopularPath $hits -BrazilPath $homeList -WatchedIds @('tmdb://205') -Shows @([pscustomobject]@{ Ids = @('tmdb://3'); Watched = $true }) }
    $b = & $mix
    Assert-Equal 'Brazilian titles join, without the foreign, watched and listed ones' (@($b.Items | Where-Object Brazil | ForEach-Object Id | Sort-Object) -join ' ') 'tm201 tm202'
    Assert-Equal 'a watched popular title is not shown, and one in both lists counts once' (@($b.Items | Where-Object { $_.Outside -and -not $_.Brazil } | ForEach-Object Id) -join ' ') 'tm302'
    Assert-Equal 'watched titles of the own list are not shown, in the library or elsewhere' (@($b.Items | Where-Object { -not $_.Outside } | ForEach-Object Id | Sort-Object) -join ' ') 'tm1 tm4 tm5 tm6'
    Assert-Equal 'watched titles are not counted as left' $b.Left 7
    $script:AccountAsked = 0
    Assert-True 'watched titles stay away, and the account is asked about each title once a day' ((& $mix).Items.Count -eq 7 -and $script:AccountAsked -eq 0)
    Write-PlaylistDownloadList -Path $page -MovieReview $b
    $homeText = [IO.File]::ReadAllText($page)
    Assert-True 'the page marks Brazilian cards for its script only' (([regex]::Matches($homeText, '<li class="cand"[^>]* data-brazil')).Count -eq 2 -and ([regex]::Matches($homeText, '<li class="cand"[^>]* data-popular')).Count -eq 1)
    # Watched after it was prepared: found by the next daily check, even without the local library.
    $script:Viewed['m302'] = $true
    $aged = [IO.File]::ReadAllText($homeState) | ConvertFrom-Json
    foreach ($entry in $aged.Pool) { $entry.Checked = (Get-Date).AddDays(-2).ToString('o') }
    [IO.File]::WriteAllText($homeState, (ConvertTo-Json -InputObject $aged -Depth 30))
    Assert-True 'a title watched meanwhile leaves the review' ('tm302' -notin (& $mix).Items.Id)
    # JustWatch's own seen mark.
    $marked = [IO.File]::ReadAllText($filmList) | ConvertFrom-Json
    $marked.movies[3] | Add-Member -NotePropertyName seen -NotePropertyValue $true
    [IO.File]::WriteAllText($filmList, (ConvertTo-Json -InputObject $marked -Depth 5))
    Assert-True 'a title marked seen on JustWatch leaves the review' ('tm4' -notin (& $mix).Items.Id)
    Remove-Item -LiteralPath $homeState; $script:AccountDown = $true
    $b = & $mix
    Assert-True 'without the Plex account nothing unchecked is shown' ($b.Items.Count -eq 0 -and $b.SeenFailure -like '*did not answer*')
    $script:AccountDown = $false
    Assert-True 'they appear once it answers' ((& $mix).Items.Count -gt 0)

    $import = Join-Path $script:TestRoot 'justwatch-import.ps1'
    $left = @(1..60 | Where-Object { "ts$_" -ne $ids[1] -and "ts$_" -ne $ids[0] })
    & $save $left $export
    [void](& $import -Path $export -DataDirectory $tmp)
    $r = & $review 60 60
    Assert-True 'a removal is finished once JustWatch no longer lists the show' ($r.Removed.Count -eq 0 -and $r.Total -eq 58)
    Assert-Equal 'a kept show stays kept after it leaves the list' $r.Kept.Count 1
    & $save (1..5) $export
    Assert-Refused 'a list that shrank by more than half is refused' { & $import -Path $export -DataDirectory $tmp }
    & $answer @($r.Items | Select-Object -First 50 | ForEach-Object -Begin { $n = 9 } -Process { $n++; & $event $n $_.Id 'remove' })
    [void](& $review)
    & $save @($r.Items | Select-Object -Skip 50 | ForEach-Object { [int]$_.Id.Substring(2) }) $export
    Assert-True 'shows marked for removal may leave in large numbers' ((& $import -Path $export -DataDirectory $tmp) -match 'JustWatch list saved')
    [IO.File]::WriteAllText($export, '{"app":"other","shows":[]}')
    Assert-Refused 'another file is not accepted' { & $import -Path $export -DataDirectory $tmp }
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
Write-TestResult 'playlist-review'
