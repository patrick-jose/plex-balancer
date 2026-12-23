# Star Wars in story order, for the page: where the user is, what is next, what is coming.
# Loaded by playlist-lib.ps1. The order is star-wars-order.json; watched titles come from the
# Plex account or from the page's buttons. New titles are found on TMDb and placed by the year
# Wookieepedia's timeline of canon media gives them. No note and no Claude is involved.

function Get-PlaylistStarWarsPlain {
    param([string]$Title)
    return (ConvertTo-PlaylistPlainText $Title) -replace '^star wars ', ''
}

function ConvertFrom-PlaylistCanonTimeline {
    # The films and TV episodes of the wiki table, which is in story order. Negative years are BBY.
    param([string]$Text)
    $Text = [regex]::Replace($Text, '(?s)<ref[^>]*/>|<ref.*?</ref>', '')
    $year = $null
    foreach ($row in @($Text -split '\{\{MediaRow\|' | Select-Object -Skip 1)) {
        $m = [regex]::Match($row, '(?s)^(?<type>F|TV|[A-Z]+)\|(?<head>.*?)\}\}\s*\|\|\s*(?<title>.*?)\s*(?:\|\||\|\s*data-sort-value)(?<rest>.*)$')
        if (-not $m.Success) { continue }
        $head = $m.Groups['head'].Value; $cell = $m.Groups['title'].Value
        $own = [regex]::Match($head, '([\d,]+)\s*(BBY|ABY)')
        $unsure = $cell -match '&dagger;'
        $place = $null
        if ($own.Success) { $place = [int]($own.Groups[1].Value -replace ',', ''); if ($own.Groups[2].Value -eq 'BBY') { $place = -$place }; if (-not $unsure) { $year = $place } }
        # Without a year of its own a title still stands between its neighbors.
        elseif (-not $unsure) { $place = $year }
        if ($m.Groups['type'].Value -notin 'F', 'TV') { continue }
        $name = ($cell -split '\*\s*<small>')[0] -replace '&dagger;', '' -replace "''+", ''
        $link = [regex]::Match($name, '\[\[([^\]|]+)|\{\{[^|}]+\|([^}|]+)')
        if ($link.Success) { $name = $link.Groups[1].Value + $link.Groups[2].Value }
        $date = [regex]::Match($m.Groups['rest'].Value, '\d{4}-\d\d-\d\d')
        [pscustomobject]@{
            Type = $m.Groups['type'].Value; Title = ($name -replace '\s*\((film|episode)\)\s*$', '').Trim(); Year = $place; Date = $date.Value
            When = $(if ($own.Success) { $(if ($head -match 'date=\s*c\.') { 'About ' } elseif ($head -match 'date=\s*After') { 'After ' }) + $own.Groups[1].Value + ' ' + $own.Groups[2].Value } else { '' })
            Unreleased = $head -match 'unpublished=1'
        }
    }
}

function Invoke-PlaylistCanonTimeline {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $r = Invoke-WebRequest -Uri 'https://starwars.fandom.com/api.php?action=parse&page=Timeline_of_canon_media&prop=wikitext&format=json&formatversion=2' -UserAgent 'media-list-script/1.0' -UseBasicParsing -TimeoutSec 40 -ErrorAction Stop
    return [string]([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json).parse.wikitext
}

function Get-PlaylistCanonTimeline {
    # Asked for every three days. An unreadable answer keeps the saved copy.
    param([string]$CachePath)
    $saved = $null
    if (Test-Path -LiteralPath $CachePath) { $saved = [IO.File]::ReadAllText($CachePath) | ConvertFrom-Json }
    $rows = @(if ($saved) { $saved.Rows })
    if ($saved -and [datetime]$saved.At -gt (Get-Date).AddDays(-3)) { return [pscustomobject]@{ Rows = $rows; Failure = '' } }
    try {
        $new = @(ConvertFrom-PlaylistCanonTimeline (Invoke-PlaylistCanonTimeline))
        if (@($new | Where-Object Type -eq 'F').Count -lt 10 -or @($new | Where-Object Type -eq 'TV').Count -lt 100) { throw 'the table changed shape' }
        Write-PlaylistJson -Path $CachePath -Value ([ordered]@{ At = (Get-Date).ToString('o'); Rows = $new })
        return [pscustomobject]@{ Rows = $new; Failure = '' }
    }
    catch { return [pscustomobject]@{ Rows = $rows; Failure = "The canon timeline was not read, so new Star Wars titles keep their last known place: $($_.Exception.Message)" } }
}

function Find-PlaylistCanonPlace {
    # A film is matched by title. TV rows are single episodes, so a show is matched by its first one.
    param([string]$Type, [string]$TmdbId, [string]$Title, [object[]]$Rows = @())
    if ($Type -eq 'movie') {
        $plain = Get-PlaylistStarWarsPlain $Title
        return @($Rows | Where-Object { $_.Type -eq 'F' -and (Get-PlaylistStarWarsPlain $_.Title) -eq $plain } | Select-Object -First 1)
    }
    $first = @((Get-PlaylistMetadata "tv/$TmdbId/season/1").episodes | Where-Object { $_ -and $_.name -and $_.air_date } | Select-Object -First 1)
    if (-not $first.Count) { return @() }
    $plain = ConvertTo-PlaylistPlainText $first[0].name; $aired = [datetime]$first[0].air_date
    return @($Rows | Where-Object { $_.Type -eq 'TV' -and $_.Date -and (ConvertTo-PlaylistPlainText $_.Title) -eq $plain -and [math]::Abs(([datetime]$_.Date - $aired).TotalDays) -le 10 } | Select-Object -First 1)
}

function Find-PlaylistStarWarsTitles {
    # Lucasfilm's new titles on TMDb, without documentaries, talk shows and the LEGO and Visions stories, which are not canon.
    param([string]$Since, [string[]]$KnownKeys = @())
    $seen = @{}
    foreach ($path in "discover/movie?with_companies=1&primary_release_date.gte=$Since&sort_by=primary_release_date.asc", "discover/tv?with_companies=1&first_air_date.gte=$Since&sort_by=first_air_date.asc", "discover/tv?with_companies=108270&first_air_date.gte=$Since&sort_by=first_air_date.asc") {
        $type = if ($path -like 'discover/movie*') { 'movie' } else { 'tv' }
        for ($page = 1; $page -le 5; $page++) {
            $answer = Get-PlaylistMetadata "$path&page=$page"
            foreach ($r in @($answer.results | Where-Object { $_ })) {
                $key = "$type/$($r.id)"
                $title = [string]$(if ($type -eq 'movie') { $r.title } else { $r.name })
                if ($seen[$key] -or $key -in $KnownKeys -or $title -match '(?i)\blego\b|visions' -or @($r.genre_ids | Where-Object { $_ -in 99, 10763, 10764, 10767 }).Count) { continue }
                $seen[$key] = $true
                [pscustomobject]@{ Type = $type; TmdbId = [string]$r.id; Title = $title; Date = [string]$(if ($type -eq 'movie') { $r.release_date } else { $r.first_air_date }) }
            }
            if ($page -ge [int](Get-PlaylistProp $answer 'total_pages' 1)) { break }
        }
    }
}

function ConvertTo-PlaylistFilmFacts {
    # Premieres differ by country: the cinema date of the user's own country, else the US one.
    param($Detail, [string]$Region = [Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName)
    $date = [string](Get-PlaylistProp $Detail 'release_date' '')
    foreach ($country in $Region, 'US') {
        $dates = @(Get-PlaylistProp (Get-PlaylistProp $Detail 'release_dates') 'results' @() | Where-Object { $_.iso_3166_1 -eq $country } | ForEach-Object release_dates | Where-Object { $_.type -in 2, 3 } | ForEach-Object { ([string]$_.release_date).Substring(0, 10) } | Sort-Object)
        if ($dates.Count) { $date = $dates[0]; break }
    }
    return [pscustomobject]@{ Date = $date; Minutes = [int](Get-PlaylistProp $Detail 'runtime' 0); Poster = [string](Get-PlaylistProp $Detail 'poster_path' ''); Overview = [string](Get-PlaylistProp $Detail 'overview' ''); ImdbId = [string](Get-PlaylistProp $Detail 'imdb_id' '') }
}

function Update-PlaylistFilmViews {
    # The Plex account remembers films that are no longer on the server. A film once seen stays seen.
    param([object[]]$Items = @())
    $now = Get-Date
    foreach ($item in $Items) {
        $entry = $item.Entry
        if ($entry.Type -ne 'movie' -or $entry.Seen -or -not $item.Released -or ($entry.AskedAt -and [datetime]$entry.AskedAt -gt $now.AddHours(-6))) { continue }
        try {
            if (-not $entry.PlexId) {
                $match = (Invoke-PlaylistPlexAccount -Site 'metadata' -Path "matches?type=1&guid=tmdb%3A%2F%2F$($entry.TmdbId)").SelectSingleNode('/MediaContainer/*[@guid]')
                if ($match) { $entry.PlexId = $match.GetAttribute('guid') -replace '^.*/', '' }
            }
            if ($entry.PlexId) {
                $state = (Invoke-PlaylistPlexAccount "$($entry.PlexId)/userState").SelectSingleNode('/MediaContainer/UserState')
                if ($state -and [int]('0' + $state.GetAttribute('viewCount'))) { $entry.Seen = $true }
            }
            $entry.AskedAt = $now.ToString('o')
        }
        catch { return $_.Exception.Message }
    }
    return ''
}

function Get-PlaylistStarWars {
    # StatePath keeps the marks made on the page, the titles found later and the last known facts,
    # so nothing is lost while a site is down.
    param([string]$OrderPath, [string]$StatePath, [string]$TimelinePath, [string]$ViewsPath, [string]$ChangesPath, [object[]]$Library = @(), [object[]]$Shows = @(), [string[]]$WatchedIds = @())
    if (-not (Test-Path -LiteralPath $OrderPath)) { return $null }
    $order = [IO.File]::ReadAllText($OrderPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $today = (Get-Date).ToString('yyyy-MM-dd', $invariant)
    $warnings = @(); $applied = ''; $before = ''; $known = @{}; $marks = @{}; $found = @()
    if (Test-Path -LiteralPath $StatePath) {
        $before = [IO.File]::ReadAllText($StatePath); $saved = $before | ConvertFrom-Json
        $applied = [string]$saved.Applied
        foreach ($mark in @($saved.Marks | Where-Object { $_ })) { $marks[[string]$mark.Key] = $mark }
        $found = @($saved.Found | Where-Object { $_ })
        foreach ($entry in @($saved.Entries | Where-Object { $_ })) { $known["$($entry.Type)/$($entry.TmdbId)"] = $entry }
    }

    # The page sends watched true or false; a damaged file must not lose what is saved.
    $events = @()
    if (Test-Path -LiteralPath $ChangesPath) {
        try { $events = @(Get-PlaylistProp ([IO.File]::ReadAllText($ChangesPath, [Text.Encoding]::UTF8) | ConvertFrom-Json) 'starwars' @() | Where-Object { $_ }) } catch { }
    }
    foreach ($event in @($events | Where-Object { [string]$_.at -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$' -and [string]::CompareOrdinal([string]$_.at, $applied) -gt 0 } | Sort-Object { [string]$_.at })) {
        $applied = [string]$event.at
        if ([string]$event.id -notmatch '^(movie|tv)/\d+$') { continue }
        if ($event.watched -eq $true) { $marks[[string]$event.id] = [pscustomobject]@{ Key = [string]$event.id; At = $applied } } else { $marks.Remove([string]$event.id) }
    }

    # New titles, and the place of those not placed yet.
    $timeline = Get-PlaylistCanonTimeline $TimelinePath
    if ($timeline.Failure) { $warnings += $timeline.Failure }
    $baseKeys = @($order.titles | ForEach-Object { "$($_.type)/$($_.tmdbId)" })
    $found = @($found | Where-Object { "$($_.Type)/$($_.TmdbId)" -notin $baseKeys })
    try {
        foreach ($new in @(Find-PlaylistStarWarsTitles -Since $order.newSince -KnownKeys ($baseKeys + @($found | ForEach-Object { "$($_.Type)/$($_.TmdbId)" })))) {
            $found += [pscustomobject]@{ Type = $new.Type; TmdbId = $new.TmdbId; Title = $new.Title -replace '^Star Wars:\s*', ''; FullTitle = $new.Title; Date = $new.Date; Year = $null; When = ''; Placed = $false; FoundAt = $today }
        }
        foreach ($entry in $found) {
            $place = @(Find-PlaylistCanonPlace -Type $entry.Type -TmdbId $entry.TmdbId -Title $entry.FullTitle -Rows $timeline.Rows)
            if ($place.Count -and $null -ne $place[0].Year) { $entry.Year = [int]$place[0].Year; $entry.When = $place[0].When; $entry.Placed = $true }
        }
    }
    catch { $warnings += "New Star Wars titles were not looked for: $($_.Exception.Message)" }

    $list = [Collections.Generic.List[object]]::new()
    foreach ($title in $order.titles) {
        $list.Add([pscustomobject]@{ Key = "$($title.type)/$($title.tmdbId)"; Type = [string]$title.type; TmdbId = [string]$title.tmdbId; Title = [string]$title.title; Label = [string]$title.label; Year = [int]$title.year; When = [string]$title.when; Era = [string]$title.era; New = $false })
    }
    $loose = @()
    foreach ($entry in @($found | Sort-Object @{ Expression = { [string]$_.Date } })) {
        $new = [bool]($entry.FoundAt -and [datetime]$entry.FoundAt -gt (Get-Date).AddDays(-45))
        $item = [pscustomobject]@{ Key = "$($entry.Type)/$($entry.TmdbId)"; Type = [string]$entry.Type; TmdbId = [string]$entry.TmdbId; Title = [string]$entry.Title; Label = ''; Year = $entry.Year; When = [string]$entry.When; Era = ''; New = $new }
        if (-not $entry.Placed) {
            # Lucasfilm makes other things too, and old titles missing from the timeline are not canon.
            if ($entry.FullTitle -match '^Star Wars' -and ($entry.Date -gt (Get-Date).AddDays(-180).ToString('yyyy-MM-dd', $invariant))) { $loose += $item }
            continue
        }
        $item.Era = [string]@($order.eras | Where-Object { [int]$_.from -le $item.Year } | Select-Object -Last 1)[0].name
        $at = 0
        for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].Year -le $item.Year) { $at = $i + 1 } }
        $list.Insert($at, $item)
    }

    $items = @($list) + $loose
    $failed = 0
    foreach ($item in $items) {
        $entry = $known[$item.Key]
        if (-not $entry) { $entry = [pscustomobject]@{ Type = $item.Type; TmdbId = $item.TmdbId; Facts = $null; Seen = $false; PlexId = ''; AskedAt = '' } }
        # Without TMDb there is no point in asking for every title.
        if ($failed -lt 3) {
            try {
                $entry.Facts = if ($item.Type -eq 'movie') { ConvertTo-PlaylistFilmFacts (Get-PlaylistMetadata "movie/$($item.TmdbId)?append_to_response=release_dates") }
                    else { ConvertTo-PlaylistShowFacts (Get-PlaylistMetadata "tv/$($item.TmdbId)?append_to_response=external_ids,videos") }
            }
            catch { $failed++ }
        }
        $facts = $entry.Facts
        $date = if (-not $facts) { '' } elseif ($item.Type -eq 'movie') { $facts.Date } elseif ($facts.Phase -eq 'soon') { $facts.Date } else { $facts.FirstYear }
        $released = [bool]($facts -and $(if ($item.Type -eq 'movie') { $date -and $date -le $today } else { $facts.Phase -ne 'soon' }))
        $extra = @{ Id = $item.TmdbId; Entry = $entry; Facts = $facts; Date = $date; Released = $released; ImdbId = [string](Get-PlaylistProp $facts 'ImdbId' ''); ReleaseDate = $date; InPlex = $false; Done = $false; Marked = $marks.ContainsKey($item.Key); Placed = $item -notin $loose; Progress = $null }
        foreach ($name in $extra.Keys) { $item | Add-Member -NotePropertyName $name -NotePropertyValue $extra[$name] -Force }
    }
    if ($failed) { $warnings += 'TMDb could not be reached for every Star Wars title; retrying next run.' }

    # Views: this server first, then the account.
    foreach ($item in @($items | Where-Object Type -eq 'movie')) {
        $id = "tmdb://$($item.TmdbId)"
        $local = @($Library | Where-Object { $_.Type -eq 'movie' -and $id -in $_.Ids })
        $item.InPlex = [bool]$local.Count
        if ($id -in $WatchedIds -or @($local | Where-Object Watched).Count) { $item.Entry.Seen = $true }
    }
    $failure = Update-PlaylistFilmViews -Items $items
    if ($failure) { $warnings += $failure }
    $series = @($items | Where-Object { $_.Type -eq 'tv' -and $_.Released })
    if ($series.Count) { $failure = Add-PlaylistShowProgress -Items $series -CachePath $ViewsPath; if ($failure) { $warnings += $failure } }

    foreach ($item in $items) {
        if ($item.Type -eq 'movie') { $item.Done = [bool]($item.Entry.Seen -or $item.Marked); continue }
        $progress = $item.Progress
        if ($progress) { $item.Done = -not $progress.Out }
        # Marking a show covers what was out that day: a later season opens it again.
        if (-not $item.Done -and $item.Marked -and $item.Facts) { $item.Done = [string]$item.Facts.LastAir -le ([string]$marks[$item.Key].At).Substring(0, 10) }
        if ($progress -and $progress.Next) {
            $local = @($Shows | Where-Object { "tmdb://$($item.TmdbId)" -in $_.Ids } | ForEach-Object Key)
            $item.InPlex = [bool]@($Library | Where-Object { $_.Type -eq 'episode' -and $_.ShowKey -in $local -and $_.Season -eq [int]$progress.Next.S -and $_.Episode -eq [int]$progress.Next.E }).Count
        }
        else { $item.InPlex = [bool]@($Shows | Where-Object { "tmdb://$($item.TmdbId)" -in $_.Ids }).Count }
    }

    $state = [ordered]@{ Applied = $applied; Marks = @($marks.Values | Sort-Object Key); Found = $found; Entries = @($items | ForEach-Object Entry) }
    if ((ConvertTo-Json -InputObject $state -Depth 30).Trim() -cne $before.Trim()) { Write-PlaylistJson -Path $StatePath -Value $state }
    $titles = @($items | ForEach-Object { Get-PlaylistStarWarsPlain $_.Title })
    $announced = @($timeline.Rows | Where-Object { $_.Type -eq 'F' -and $_.Unreleased -and -not $_.Date -and (Get-PlaylistStarWarsPlain $_.Title) -notin $titles } | ForEach-Object Title)
    return [pscustomobject]@{ Applied = $applied; Items = @($list); Loose = $loose; Announced = $announced; Warnings = $warnings }
}

function Get-PlaylistStarWarsSection {
    # The helpers are the page's own script blocks. playlist-starwars.js keeps the cards right after a click.
    param($Saga, [string]$SearchUrl, [scriptblock]$Encode, [scriptblock]$Poster, [scriptblock]$Scores)
    $dot = ' ' + [char]0xB7 + ' '
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $nice = { param($Date) $day = [datetime]::MinValue; if ([datetime]::TryParseExact([string]$Date, 'yyyy-MM-dd', $invariant, [Globalization.DateTimeStyles]::None, [ref]$day)) { $day.ToString('d MMM yyyy', $invariant) } else { [string]$Date } }
    $hoursText = { param($Minutes) if ($Minutes -lt 60) { "$Minutes min" } else { "$([math]::Round($Minutes / 60)) h" } }
    $items = @($Saga.Items)
    $kind = { param($Item) if ($Item.Label) { $Item.Label } elseif ($Item.Type -eq 'movie') { 'Movie' } else { 'Series' } }
    $minutesLeft = {
        param($Item)
        if ($Item.Done -or -not $Item.Released -or -not $Item.Facts) { return 0 }
        if ($Item.Type -eq 'movie') { return [int]$Item.Facts.Minutes }
        return [int]$Item.Facts.Minutes * $(if ($Item.Progress) { [int]$Item.Progress.Left } else { [int]$Item.Facts.Episodes })
    }
    $out = @($items | Where-Object Released); $done = @($out | Where-Object Done)
    $open = @($out | Where-Object { -not $_.Done })
    $total = 0; foreach ($item in $open) { $total += & $minutesLeft $item }
    $html = @("<section id=`"starwars`" data-applied=`"$(& $Encode $Saga.Applied)`"><div class=`"head`"><h2>In story order</h2><p id=`"saga-count`" role=`"status`">$($done.Count) of $($out.Count) watched$(if ($total) { ", about $(& $hoursText $total) to go" })</p><progress max=`"$($out.Count)`" value=`"$($done.Count)`" aria-label=`"Star Wars titles watched`"></progress></div>")

    # A card for every title still to watch; only the first two show.
    $html += '<ul class="saga-cards">'
    for ($i = 0; $i -lt $open.Count; $i++) {
        $item = $open[$i]; $facts = $item.Facts; $progress = $item.Progress; $next = if ($progress) { $progress.Next }
        $glow = if ($facts.Poster -match '^/[\w.-]+$') { " style=`"--poster:url('https://image.tmdb.org/t/p/w92$($facts.Poster)')`"" } else { '' }
        $length = if ($item.Type -eq 'movie') { if ($facts.Minutes) { '{0}h{1:00}' -f [math]::Floor($facts.Minutes / 60), ($facts.Minutes % 60) } } elseif ($facts.Episodes) { "$($facts.Episodes) episodes" }
        $year = if ($item.Date) { $item.Date.Substring(0, 4) }
        $html += "<li class=`"cand`" data-saga=`"$($item.Key)`"$(if ($i -gt 1) { ' hidden' })$glow><div class=`"thumb`">$(& $Poster $facts.Poster $item.Title 'w342')</div><div class=`"what`"><p class=`"saga-step`">$(if ($i) { 'Up next' } else { 'You are here' })</p><h3 class=`"title`">$(& $Encode $item.Title)</h3>"
        $html += "<p class=`"facts`">$(& $Encode (@(@((& $kind $item), $item.When, $year, $length) | Where-Object { $_ }) -join $dot))</p><div class=`"line`">$(& $Scores (Get-PlaylistProp $item 'Rating') $item.Title)</div>"
        $name = "star wars $($item.Title -replace '\s*\(movie\)$', '')"; $url = ''; $say = 'Search'
        if ($item.Title -in 'Andor', 'Ahsoka', 'The Mandalorian', 'Obi-Wan Kenobi', 'The Book of Boba Fett', 'The Acolyte') { $name = $item.Title }
        if ($next) {
            $code = 'S{0:00}E{1:00}' -f [int]$next.S, [int]$next.E
            $watched = $progress.Watched + $progress.Holes; $share = [int][math]::Round(100 * $watched / [math]::Max(1, $watched + $progress.Left))
            $left = "$($progress.Left) episode$(if ($progress.Left -ne 1) { 's' }) left$(if ($facts.Minutes) { ", about $(& $hoursText ($facts.Minutes * $progress.Left))" })"
            $html += "<div class=`"next`"><p><strong>Next: $code</strong><span>$(& $Encode $next.Title)</span></p><i><u style=`"width:$share%`"></u></i><p class=`"facts`">$left</p></div>"
            $url = Get-PlaylistSearchUrl -Template $SearchUrl -Show $name -Season $next.S -Episode $next.E; $say = "Search $code"
        }
        elseif ($item.Type -eq 'tv') { $url = Get-PlaylistSearchUrl -Template $SearchUrl -Show $name -Season 1; $say = 'Search S01' }
        else { $url = Get-PlaylistSearchUrl -Template $SearchUrl -Show "$name $year" }
        if ($facts.Overview) { $html += "<p class=`"plot`" title=`"$(& $Encode $facts.Overview)`">$(& $Encode $facts.Overview)</p>" }
        $action = if ($item.InPlex) { "<span class=`"ready`">Ready in Plex</span>" } elseif ($url -match '^https?://') { "<a href=`"$(& $Encode $url)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"go main`" aria-label=`"$say for $(& $Encode $item.Title)`">$say</a>" }
        $html += "<div class=`"acts`">$action</div></div></li>"
    }
    $html += "</ul><p id=`"saga-done`" class=`"empty`"$(if ($open.Count) { ' hidden' })>You are up to date with everything released.</p>"

    # Everything with a date ahead, then what has none.
    $coming = @(foreach ($item in $items + @($Saga.Loose)) {
        if (-not $item.Facts) { continue }
        $at = [array]::IndexOf($items, $item)
        $spot = if (-not $item.Placed) { 'Place in the story not known yet' } elseif ($at -gt 0) { "After $($items[$at - 1].Title)" } else { 'Before everything else' }
        if ($item.Type -eq 'movie') { if (-not $item.Released) { [pscustomobject]@{ Date = $item.Date; Title = $item.Title; Text = 'Movie'; Spot = $spot; Facts = $item.Facts } } }
        elseif ($item.Facts.Phase -in 'coming', 'airing', 'soon') {
            $text = if ($item.Facts.Phase -eq 'airing') { "Season $($item.Facts.Season), next episode" } elseif ($item.Facts.Phase -eq 'soon') { 'New series' } else { "Season $($item.Facts.Season)" }
            [pscustomobject]@{ Date = $item.Facts.Date; Title = $item.Title; Text = $text; Spot = $spot; Facts = $item.Facts }
        }
        elseif (-not $item.Placed) { [pscustomobject]@{ Date = $item.Date; Title = $item.Title; Text = 'Just out'; Spot = $spot; Facts = $item.Facts } }
    })
    $coming = @($coming | Sort-Object @{ Expression = { if ($_.Date) { $_.Date } else { '9999' } } }, Title)
    if ($coming.Count -or $Saga.Announced.Count) {
        $html += '<div class="changes" id="saga-coming"><h3>Coming to the saga</h3><ul class="rows">'
        foreach ($entry in $coming) {
            $html += "<li><div class=`"thumb`">$(& $Poster $entry.Facts.Poster $entry.Title 'w92')</div><div class=`"what`"><span class=`"title`">$(& $Encode $entry.Title)</span><span class=`"facts`">$(& $Encode ($entry.Text + $dot + $entry.Spot))</span></div><strong>$(if ($entry.Date) { & $nice $entry.Date } else { 'No date yet' })</strong></li>"
        }
        $html += '</ul>'
        if ($Saga.Announced.Count) { $html += "<details><summary>$($Saga.Announced.Count) announced without a date, and some may never be made</summary><p class=`"facts`">$(& $Encode ($Saga.Announced -join ', '))</p></details>" }
        $html += '</div>'
    }

    $html += '<div class="eras-box"><div class="eras">'; $era = $null; $here = if ($open.Count) { $open[0].Key }
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items[$i]
        if ($item.Era -cne $era) { if ($null -ne $era) { $html += '</ol></section>' }; $era = $item.Era; $html += "<section><h3>$(& $Encode $era)</h3><ol class=`"rows`">" }
        $year = if ($item.Date) { $item.Date.Substring(0, 4) }
        $about = (@(@((& $kind $item), $item.When, $year) | Where-Object { $_ }) -join $dot)
        $state = if ($item.Done) { 'Watched' } elseif (-not $item.Released) { if ($item.Date.Length -eq 10) { "Out $(& $nice $item.Date)" } else { 'Not out yet' } }
            elseif ($item.Progress) { "$($item.Progress.Left) left" } elseif ($item.InPlex) { 'In Plex' } else { '' }
        # What Plex itself knows cannot be undone here.
        $button = if (-not $item.Released) { '' } elseif ($item.Done) { if ($item.Marked -and -not $item.Entry.Seen -and -not ($item.Progress -and -not $item.Progress.Out)) { 'undo' } } else { 'mark' }
        $html += "<li data-title=`"$($item.Key)`" data-state=`"$(if ($item.Done) { 'done' } elseif ($item.Released) { 'open' } else { 'future' })`" data-button=`"$button`" data-say=`"$(& $Encode $state)`" data-minutes=`"$(& $minutesLeft $item)`"$(if ($item.Key -eq $here) { ' aria-current="step"' })><b class=`"saga-number`">$($i + 1)</b><div class=`"thumb`">$(& $Poster (Get-PlaylistProp $item.Facts 'Poster' '') $item.Title 'w92')</div><div class=`"what`"><span class=`"title`">$(& $Encode $item.Title)$(if ($item.New) { ' <em>New</em>' })</span><span class=`"facts`">$(& $Encode $about)</span></div><span class=`"saga-state`">$(& $Encode $state)</span></li>"
    }
    if ($null -ne $era) { $html += '</ol></section>' }
    $html += '</div></div><p class="facts more">BBY and ABY are years before and after the Battle of Yavin, in A New Hope. Watched titles come from Plex; mark here what you saw elsewhere. New titles come from <a href="https://www.themoviedb.org/">TMDb</a>, their place from <a href="https://starwars.fandom.com/wiki/Timeline_of_canon_media">Wookieepedia</a>.</p></section>'
    return $html -join "`n"
}

$script:PlaylistStarWarsStyle = @'

#starwars { scroll-margin-top: 16px; }
#starwars > .head progress { width: 200px; height: 12px; margin-left: auto; accent-color: var(--fill); }
.saga-cards { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 520px), 1fr)); gap: 24px; margin-bottom: 24px; }
.saga-step { color: var(--accent); font-weight: 600; }
.ready { padding: 6px 18px; border-radius: 20px; background: rgb(77 178 136 / .3); font-weight: 600; }
#saga-coming .rows li { grid-template-columns: 40px minmax(0, 1fr) auto; }
#saga-coming summary { display: list-item; color: var(--muted); font-size: 14px; }
.eras { columns: 2 460px; column-gap: 32px; }
.eras section { padding-bottom: 12px; }
.eras h3 { margin: 0; padding: 8px 4px; border-bottom: 1px solid var(--line); break-after: avoid; font: 600 19px/1.3 Bahnschrift, "Segoe UI", system-ui, sans-serif; }
.eras .rows li { grid-template-columns: 24px 40px minmax(0, 1fr) auto auto; break-inside: avoid; border-radius: 8px; }
.eras .rows li > .drop { grid-column: 5; }
.eras li[aria-current] { background: var(--card); outline: 2px solid var(--fill); }
.eras li[data-state=done] .thumb, .eras li[data-state=done] .what { opacity: .55; }
.eras em { padding: 1px 6px; border-radius: 4px; background: var(--fill); color: var(--on); font-size: 12px; font-style: normal; }
.saga-number { color: var(--muted); font-size: 14px; text-align: right; font-variant-numeric: tabular-nums; }
.saga-state { font-size: 14px; }
li[data-state=done] .saga-state::before { content: "\2713\a0"; color: var(--good); font-weight: 700; }
#starwars .more a { color: var(--accent); }
@media (min-width: 1700px) { .eras { columns: 3 520px; } }
@media (max-width: 620px) { .saga-cards .cand { grid-template-columns: 96px minmax(0, 1fr); gap: 16px; padding: 16px; } .eras .rows li { gap: 8px; } .eras .rows .drop { padding: 6px 8px; } }
'@
