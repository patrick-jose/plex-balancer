# Shows the user is only considering (the Keep note "Series", with an accent), for the page.
# Loaded by playlist-lib.ps1. Nothing here changes the note, the playlist or the library.

function Find-PlaylistWantedShow {
    # An exact name first; "Name - Other name" and "Name (note)" try each part. When several
    # shows share it the best known one is used. Failing that, the best known show whose name
    # starts with those words ("Abbott"). The page says when it is such a guess (Shared).
    param([string]$Text)
    $wanted = ConvertFrom-PlaylistWantedLine $Text
    $names = @(foreach ($name in $wanted.Names) { $name; $short = ($name -replace '\s*\([^)]*\)', '').Trim(); $short; $short -split '\s+-\s+' }) | Where-Object { $_ } | Select-Object -Unique
    $close = @{}
    foreach ($language in 'en-US', 'pt-BR') {
        $hits = @{}
        foreach ($name in $names) {
            $plain = ConvertTo-PlaylistPlainText $name
            $path = "search/tv?language=$language&query=" + [uri]::EscapeDataString($name)
            if ($wanted.Year) { $path += '&first_air_date_year=' + $wanted.Year }
            foreach ($r in @((Get-PlaylistMetadata $path).results | Where-Object { $_ })) {
                if ($plain -in @((ConvertTo-PlaylistPlainText $r.name), (ConvertTo-PlaylistPlainText $r.original_name))) { $hits[[string]$r.id] = $r }
                elseif ((ConvertTo-PlaylistPlainText $r.name).StartsWith("$plain ")) { $close[[string]$r.id] = $r }
            }
        }
        if ($hits.Count) {
            $best = @($hits.Values | Sort-Object { [int]$_.vote_count } -Descending)
            # An obscure namesake is not worth a warning.
            return [pscustomobject]@{ Id = [string]$best[0].id; Shared = ($best.Count -gt 1 -and [int]$best[1].vote_count * 10 -ge [int]$best[0].vote_count) }
        }
    }
    $best = @($close.Values | Sort-Object { [int]$_.vote_count } -Descending | Select-Object -First 1)
    return [pscustomobject]@{ Id = [string]($best | ForEach-Object id); Shared = [bool]$best.Count }
}

function Get-PlaylistShowKind {
    # One type per show. TMDb lists genres in no useful order, so the most telling one wins:
    # an animated action show is an animation, and Drama only counts when nothing else does.
    param([string[]]$Genres = @())
    foreach ($kind in 'Animation', 'Documentary', 'Reality', 'Talk', 'News', 'Kids', 'Comedy', 'Sci-Fi & Fantasy', 'Action & Adventure', 'Crime', 'Mystery', 'War & Politics', 'Western', 'Soap', 'Drama') {
        if ($kind -in $Genres) { return $kind }
    }
    return [string]($Genres | Select-Object -First 1)
}

function ConvertTo-PlaylistShowFacts {
    param($Detail)
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $seasons = @(Get-PlaylistProp $Detail 'seasons' @() | Where-Object { $_ -and [int]$_.season_number -gt 0 })
    $aired = @($seasons | Where-Object { $_.air_date -and $_.air_date -le $today } | ForEach-Object { [int]$_.season_number } | Sort-Object | Select-Object -Last 1)
    $aired = if ($aired.Count) { $aired[0] } else { 0 }
    $announced = @($seasons | Where-Object { [int]$_.season_number -gt $aired } | Sort-Object { [int]$_.season_number } | Select-Object -First 1)
    $next = Get-PlaylistProp $Detail 'next_episode_to_air'
    $first = [string](Get-PlaylistProp $Detail 'first_air_date' '')
    $last = [string](Get-PlaylistProp $Detail 'last_air_date' '')
    $status = [string](Get-PlaylistProp $Detail 'status' '')
    $date = ''; $season = $aired
    if ($status -eq 'Canceled') { $phase = 'canceled'; $say = 'Canceled' }
    elseif ($status -eq 'Ended') { $phase = 'finished'; $say = if ((Get-PlaylistProp $Detail 'type' '') -eq 'Miniseries') { 'Complete miniseries' } else { 'Finished' } }
    elseif (-not $first -or $first -gt $today) {
        $phase = 'soon'; $date = $first; $season = 1
        $say = if ($first) { "Premieres $first" } else { 'Not out yet, no date' }
    }
    elseif ($next -and $next.air_date -and [int]$next.season_number -gt 0) {
        $phase = 'coming'; $date = [string]$next.air_date; $season = [int]$next.season_number
        if ([int]$next.episode_number -eq 1) { $say = "Season $season starts $date" } else { $phase = 'airing'; $say = "Season $season is airing, next episode $date" }
    }
    elseif ($announced.Count) {
        $phase = 'coming'; $season = [int]$announced[0].season_number; $date = [string]$announced[0].air_date
        $say = if ($date) { "Season $season starts $date" } else { "Season $season announced, no date" }
    }
    # TMDb calls every show that has not ended "returning", so this is no promise.
    else { $phase = 'open'; $say = 'Not ended, but no new season announced' }

    $minutes = @(@(Get-PlaylistProp $Detail 'episode_run_time' @()) + @(Get-PlaylistProp (Get-PlaylistProp $Detail 'last_episode_to_air') 'runtime' 0) | Where-Object { $_ })
    $video = @(Get-PlaylistProp (Get-PlaylistProp $Detail 'videos') 'results' @() | Where-Object { $_.site -eq 'YouTube' -and $_.type -eq 'Trailer' -and $_.key -match '^[\w-]+$' } | Sort-Object { [string]$_.published_at } | Select-Object -Last 1)
    $original = if ((Get-PlaylistProp $Detail 'original_language' 'en') -ne 'en' -and $Detail.original_name -cne $Detail.name) { [string]$Detail.original_name } else { '' }
    return [pscustomobject]@{
        Title = [string]$Detail.name; Original = $original; Phase = $phase; Say = $say; Date = $date; Season = $season
        FirstYear = $(if ($first) { $first.Substring(0, 4) } else { '' }); LastAir = $last
        Seasons = $aired; Episodes = [int](Get-PlaylistProp $Detail 'number_of_episodes' 0); Minutes = $(if ($minutes.Count) { [int]$minutes[0] } else { 0 })
        Genres = (@(Get-PlaylistProp $Detail 'genres' @() | Select-Object -First 2 | ForEach-Object name) -join ', ')
        Kind = Get-PlaylistShowKind @(Get-PlaylistProp $Detail 'genres' @() | ForEach-Object name)
        Network = [string](@(Get-PlaylistProp $Detail 'networks' @() | Select-Object -First 1 | ForEach-Object name) -join '')
        Overview = [string](Get-PlaylistProp $Detail 'overview' ''); Poster = [string](Get-PlaylistProp $Detail 'poster_path' '')
        ImdbId = [string](Get-PlaylistProp (Get-PlaylistProp $Detail 'external_ids') 'imdb_id' ''); Trailer = $(if ($video.Count) { [string]$video[0].key } else { '' })
    }
}

function Get-PlaylistShowChange {
    # What is new since the last look, in a few words; empty when nothing the user would care about.
    param($Old, $New)
    if (-not $Old -or $Old.Say -ceq $New.Say) { return '' }
    if ($New.Phase -eq 'airing' -and $Old.Phase -eq 'airing' -and $Old.Season -eq $New.Season) { return '' }
    if ($New.Phase -eq 'airing') { return "Season $($New.Season) started" }
    if ($New.Phase -eq 'open' -and $Old.Phase -eq 'airing') { return "Season $($Old.Season) is complete" }
    return $New.Say
}

function Get-PlaylistWantedShows {
    # StatePath keeps the last known facts of each show, so changes can be noticed and an
    # unreachable TMDb leaves the page as it was. Entries that left the note are dropped.
    # Picks are shows picked in the daily review (Text and TmdbId); the note itself comes first.
    # AddedPath, written by keep_sync.py, tells when each show was written in the note.
    param([string]$ListPath, [string]$StatePath, [object[]]$Shows = @(), [object[]]$Picks = @(), [string]$AddedPath = '')
    $result = [pscustomobject]@{ Items = @(); Owned = @(); Unmatched = @(); Failed = 0; Picked = [bool]$Picks.Count }
    $lines = @(if (Test-Path -LiteralPath $ListPath) { [IO.File]::ReadAllLines($ListPath, [Text.Encoding]::UTF8) })
    $noted = @($lines | ForEach-Object { $_.Trim() })
    $picked = @{}; foreach ($show in $Picks) { $picked[[string]$show.Text] = [string]$show.TmdbId }
    if (-not $lines.Count -and -not $Picks.Count) { return $result }
    $added = @{}; foreach ($show in $Picks) { $added[[string]$show.Text] = [string](Get-PlaylistProp $show 'Added' '') }
    if ($AddedPath -and (Test-Path -LiteralPath $AddedPath)) {
        # Only used to rank, so a damaged file must not cost the whole section.
        try { foreach ($entry in @([IO.File]::ReadAllText($AddedPath, [Text.Encoding]::UTF8) | ConvertFrom-Json | ForEach-Object { $_ })) { $added[[string]$entry.Text] = [string]$entry.Added } } catch { }
    }
    $known = @{}; $before = ''
    if (Test-Path -LiteralPath $StatePath) {
        $before = [IO.File]::ReadAllText($StatePath)
        foreach ($entry in @($before | ConvertFrom-Json | ForEach-Object { $_ })) { $known[[string]$entry.Text] = $entry }
    }
    $ownedIds = @($Shows | ForEach-Object Ids)
    $keep = @(); $seen = @{}
    foreach ($line in $lines + @($Picks | ForEach-Object Text)) {
        $text = $line.Trim()
        if (-not $text -or $seen.ContainsKey("text:$text")) { continue }
        $seen["text:$text"] = $true
        $entry = $known[$text]
        if (-not $entry) { $entry = [pscustomobject]@{ Text = $text; TmdbId = ''; Shared = $false; Facts = $null; Change = ''; ChangedAt = '' } }
        try {
            if (-not $entry.TmdbId -and $picked[$text]) { $entry.TmdbId = $picked[$text] }
            if (-not $entry.TmdbId) { $found = Find-PlaylistWantedShow $text; $entry.TmdbId = $found.Id; $entry.Shared = $found.Shared }
            if ($entry.TmdbId) {
                $facts = ConvertTo-PlaylistShowFacts (Get-PlaylistMetadata "tv/$($entry.TmdbId)?append_to_response=external_ids,videos")
                $change = Get-PlaylistShowChange $entry.Facts $facts
                if ($change) { $entry.Change = $change; $entry.ChangedAt = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
                $entry.Facts = $facts
            }
        }
        catch { $result.Failed++ }
        # keep_sync.py deletes these from the note, except a guessed match (Shared).
        $inPlex = [bool]($entry.TmdbId -and "tmdb://$($entry.TmdbId)" -in $ownedIds)
        $entry | Add-Member -NotePropertyName InPlex -NotePropertyValue $inPlex -Force
        $keep += $entry
        if (-not $entry.TmdbId -or -not $entry.Facts) { $result.Unmatched += $text; continue }
        if ($seen.ContainsKey($entry.TmdbId)) { continue }
        $seen[$entry.TmdbId] = $true
        if ($inPlex) { $result.Owned += $entry.Facts.Title; continue }
        $item = $entry.Facts.PSObject.Copy()
        $fresh = $entry.ChangedAt -and [datetime]$entry.ChangedAt -gt (Get-Date).AddDays(-45)
        $extra = @{ Id = $entry.TmdbId; Note = $text; Listed = $text -in $noted; Shared = [bool]$entry.Shared; Change = $(if ($fresh) { $entry.Change } else { '' }); ChangedAt = $entry.ChangedAt; ReleaseDate = $entry.Facts.LastAir; Added = [string]$added[$text]; News = @() }
        foreach ($name in $extra.Keys) { $item | Add-Member -NotePropertyName $name -NotePropertyValue $extra[$name] -Force }
        $result.Items += $item
    }
    if ((ConvertTo-Json -InputObject $keep -Depth 5).Trim() -cne $before.Trim()) { Write-PlaylistJson -Path $StatePath -Value $keep }
    return $result
}

function Invoke-PlaylistNewsSearch {
    param([string]$Query)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $r = Invoke-WebRequest -Uri ('https://news.google.com/rss/search?hl=en-US&gl=US&ceid=US:en&q=' + [uri]::EscapeDataString($Query)) -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
    return [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
}

function Select-PlaylistShowNews {
    # Headlines about this very show. A one-word name ("Dark") is also an everyday word, so
    # it counts only in quotes or right before "Season 2", and not inside "After Dark Season 1".
    # For a finished show only real developments count, not reviews and cast lists.
    param([string]$Xml, [string]$Title, [int]$Max = 3, [switch]$Finished)
    $news = [xml]$Xml
    $name = [regex]::Escape(($Title -replace '\u2019', "'"))
    $quote = "['`"\u2018\u201c\u201d]"
    $about = if ($Title -match '\s') { "(?i)(?<!\w)$name(?!\w)" } else { "$quote$name('s)?[,:]?$quote|(?<!\w)(?<![A-Z]\w*\s)$name(:|,)?\s+[Ss]eason\s+\d" }
    $found = @(); $told = @{}
    foreach ($item in @($news.SelectNodes('/rss/channel/item'))) {
        $source = [string]$item.SelectSingleNode('source').InnerText
        $head = [string]$item.SelectSingleNode('title').InnerText
        if ($source -and $head.EndsWith(" - $source")) { $head = $head.Substring(0, $head.Length - $source.Length - 3) }
        $url = [string]$item.SelectSingleNode('link').InnerText
        $when = [datetime]::MinValue
        if (-not [datetime]::TryParse($item.SelectSingleNode('pubDate').InnerText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$when)) { continue }
        if ($url -notmatch '^https://news\.google\.com/' -or ($head -replace '\u2019', "'") -notmatch $about) { continue }
        if ($head -match '(?i)^\d+ |shows (like|to watch)|\b(quiz|recap|ending explained|meets|fans of|similar to|replaces|gone wrong)\b') { continue }
        # The same story is often carried by several sites.
        $plain = ConvertTo-PlaylistPlainText $head
        if ($told[$plain]) { continue }
        $told[$plain] = $true
        $weight = if ($head -match '(?i)renew|cancel|release date|premiere date|trailer|teaser|filming|production|final season|spin-?off|reboot|revival|returns?\b') { 2 }
            elseif ($head -match '(?i)season|premiere|finale|review|cast|showrunner|prequel|sequel') { 1 } else { 0 }
        if ($weight -gt [int][bool]$Finished) { $found += [pscustomobject]@{ Title = $head; Source = $source; Url = $url; Date = $when.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); Weight = $weight } }
    }
    return @($found | Sort-Object @{ Expression = 'Weight'; Descending = $true }, @{ Expression = 'Date'; Descending = $true }, Title | Select-Object -First $Max Title, Source, Url, Date)
}

function Add-PlaylistShowNews {
    # Google News turns away quick repeated requests, so each run asks for a few shows only,
    # the longest unasked first, about once a day per show. It stops at the first refusal.
    param([object[]]$Items = @(), [string]$CachePath, [int]$PerRun = 10, [double]$PauseSeconds = 3)
    $cache = @{}
    if (Test-Path -LiteralPath $CachePath) {
        foreach ($p in ([IO.File]::ReadAllText($CachePath) | ConvertFrom-Json).PSObject.Properties) { $cache[$p.Name] = $p.Value }
    }
    $limit = (Get-Date).AddHours(-22)
    $due = @($Items | Where-Object { -not $cache[$_.Id] -or [datetime]$cache[$_.Id].At -lt $limit } | Sort-Object { if ($cache[$_.Id]) { [datetime]$cache[$_.Id].At } else { [datetime]::MinValue } }, Title | Select-Object -First $PerRun)
    $failure = ''; $asked = 0
    foreach ($item in $due) {
        if ($asked) { Start-Sleep -Milliseconds ([int]($PauseSeconds * 1000)) }
        $asked++
        try {
            $xml = Invoke-PlaylistNewsSearch ("`"$($item.Title)`" (series OR season OR show) (renewed OR canceled OR cancelled OR premiere OR trailer OR filming OR review) when:60d")
            $cache[$item.Id] = [pscustomobject]@{ At = (Get-Date).ToString('o'); Items = @(Select-PlaylistShowNews -Xml $xml -Title $item.Title -Finished:($item.Phase -eq 'finished')) }
        }
        catch { $failure = 'Google News did not answer; the remaining shows are asked on the next run.'; break }
    }
    $listed = @($Items | ForEach-Object Id); $save = [ordered]@{}
    foreach ($id in @($cache.Keys | Sort-Object)) { if ($id -in $listed) { $save[$id] = $cache[$id] } }
    if ($asked) { Write-PlaylistJson -Path $CachePath -Value $save }
    foreach ($item in $Items) { if ($cache[$item.Id]) { $item.News = @($cache[$item.Id].Items | Where-Object { $_ }) } }
    return $failure
}

function Invoke-PlaylistPlexAccount {
    # The user's Plex account remembers watched episodes, also of shows no longer on this server.
    param([string]$Path, [string]$Site = 'discover')
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        $r = Invoke-WebRequest -Uri "https://$Site.provider.plex.tv/library/metadata/$Path" -Headers $script:PlaylistHeaders -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        return [xml][Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    }
    catch { throw 'The Plex account did not answer; watched episodes were not updated.' }
}

function Get-PlaylistNextEpisode {
    # The account's record has holes, so the next episode is the one after the furthest
    # watched, never the first unmarked one. Empty when nothing was watched.
    param([object[]]$Episodes = @())
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $all = @($Episodes | Where-Object { $_ -and [int]$_.S -gt 0 } | Sort-Object { [int]$_.S }, { [int]$_.E })
    $last = -1
    for ($i = 0; $i -lt $all.Count; $i++) { if ($all[$i].Seen) { $last = $i } }
    if ($last -lt 0) { return $null }
    $rest = @($all | Select-Object -Skip ($last + 1))
    $watched = @($all | Where-Object Seen)
    return [pscustomobject]@{
        Last = $all[$last]; Watched = $watched.Count; Holes = $last + 1 - $watched.Count
        LastDate = [string]@($watched | ForEach-Object Seen | Sort-Object | Select-Object -Last 1)[0]
        Next = $(if ($rest.Count) { $rest[0] }); Out = [bool]($rest.Count -and $rest[0].Date -and $rest[0].Date -le $today)
        Left = @($rest | Where-Object { $_.Date -and $_.Date -le $today }).Count
        # The next episode opens a season that is completely out: look for the whole season.
        WholeSeason = [bool]($rest.Count -and $rest[0].S -ne $all[$last].S -and -not @($rest | Where-Object { $_.S -eq $rest[0].S -and (-not $_.Date -or $_.Date -gt $today) }).Count)
    }
}

function Add-PlaylistShowProgress {
    # Puts Progress on the shows the user has started. Counts are asked for every six hours;
    # the episodes only when the count changed, or every three days for new ones.
    param([object[]]$Items = @(), [string]$CachePath)
    $cache = @{}
    if (Test-Path -LiteralPath $CachePath) {
        foreach ($p in ([IO.File]::ReadAllText($CachePath) | ConvertFrom-Json).PSObject.Properties) { $cache[$p.Name] = $p.Value }
    }
    $failure = ''; $now = Get-Date; $changed = $false
    foreach ($item in $Items) {
        $entry = $cache[$item.Id]
        if (-not $failure -and (-not $entry -or [datetime]$entry.At -lt $now.AddHours(-6))) {
            try {
                if (-not $entry) { $entry = [pscustomobject]@{ PlexId = ''; Count = 0; At = ''; ListedAt = ''; Episodes = @() } }
                if (-not $entry.PlexId) {
                    $match = (Invoke-PlaylistPlexAccount -Site 'metadata' -Path "matches?type=2&guid=tmdb%3A%2F%2F$($item.Id)").SelectSingleNode('/MediaContainer/*[@guid]')
                    if ($match) { $entry.PlexId = $match.GetAttribute('guid') -replace '^.*/', '' }
                }
                if ($entry.PlexId) {
                    $state = (Invoke-PlaylistPlexAccount "$($entry.PlexId)/userState").SelectSingleNode('/MediaContainer/UserState')
                    $count = if ($state) { [int]('0' + $state.GetAttribute('viewedLeafCount')) } else { 0 }
                    if (-not $count) { $entry.Episodes = @() }
                    elseif ($count -ne $entry.Count -or [datetime]$entry.ListedAt -lt $now.AddDays(-3)) {
                        $list = @()
                        foreach ($season in @((Invoke-PlaylistPlexAccount "$($entry.PlexId)/children").SelectNodes('/MediaContainer/*[@index]'))) {
                            if ([int]$season.GetAttribute('index') -lt 1) { continue }
                            $path = $season.GetAttribute('ratingKey') + '/children?includeUserState=1&X-Plex-Container-Start=0&X-Plex-Container-Size=200'
                            foreach ($node in @((Invoke-PlaylistPlexAccount $path).SelectNodes('/MediaContainer/*[@index]'))) {
                                $seen = ''
                                if ([int]('0' + $node.GetAttribute('viewCount'))) {
                                    $seen = [DateTimeOffset]::FromUnixTimeSeconds([long]('0' + $node.GetAttribute('lastViewedAt'))).LocalDateTime.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                                }
                                $list += [pscustomobject]@{ S = [int]$season.GetAttribute('index'); E = [int]$node.GetAttribute('index'); Title = $node.GetAttribute('title'); Date = $node.GetAttribute('originallyAvailableAt'); Seen = $seen }
                            }
                        }
                        $entry.Episodes = $list; $entry.ListedAt = $now.ToString('o')
                    }
                    $entry.Count = $count
                }
                $entry.At = $now.ToString('o'); $cache[$item.Id] = $entry; $changed = $true
            }
            catch { $failure = $_.Exception.Message }
        }
        $progress = if ($cache[$item.Id]) { Get-PlaylistNextEpisode @($cache[$item.Id].Episodes) }
        $item | Add-Member -NotePropertyName Progress -NotePropertyValue $progress -Force
    }
    if ($changed) {
        $listed = @($Items | ForEach-Object Id); $save = [ordered]@{}
        foreach ($id in @($cache.Keys | Sort-Object)) { if ($id -in $listed) { $save[$id] = $cache[$id] } }
        Write-PlaylistJson -Path $CachePath -Value $save
    }
    return $failure
}

function Get-PlaylistShowScore {
    # The average of the scores there are, out of 100; -1 without any. Used only to sort.
    param($Rating)
    $all = @()
    if (Get-PlaylistProp $Rating 'Imdb' '') { $all += 10 * [double]::Parse($Rating.Imdb, [Globalization.CultureInfo]::InvariantCulture) }
    foreach ($kind in 'Rotten', 'Audience') { $value = [string](Get-PlaylistProp $Rating $kind ''); if ($value -match '^\d+%$') { $all += [double]$value.TrimEnd('%') } }
    if (-not $all.Count) { return -1 }
    return [int][math]::Round(($all | Measure-Object -Average).Average)
}

function Select-PlaylistCycleShows {
    # As many shows as the cycle lacks, best first. Scores decide; the newest entry of the list
    # gets 10 points more, the oldest none, the others in between. Shows without any score come
    # last. No type repeats while another type is left. Only a show with an episode out that the user has not watched can fill a slot.
    param([object[]]$Items = @(), [int]$Needed)
    if ($Needed -lt 1) { return }
    $ready = @($Items | Where-Object {
        $progress = Get-PlaylistProp $_ 'Progress'
        $_.Phase -ne 'soon' -and $_.Seasons -gt 0 -and (-not $progress -or ($progress.Next -and $progress.Out))
    })
    $days = @($ready | ForEach-Object { [string](Get-PlaylistProp $_ 'Added' '') } | Where-Object { $_ } | Sort-Object -Unique)
    $ranked = @($ready | ForEach-Object {
        $score = Get-PlaylistShowScore (Get-PlaylistProp $_ 'Rating')
        $day = [string](Get-PlaylistProp $_ 'Added' '')
        $recent = if ($day -and $days.Count -gt 1) { 10 * [array]::IndexOf($days, $day) / ($days.Count - 1) } else { 0 }
        [pscustomobject]@{ Item = $_; Score = $score; Added = $day; Rank = $score + $recent; Kind = [string](Get-PlaylistProp $_ 'Kind' '') }
    } | Sort-Object @{ Expression = { $_.Score -ge 0 }; Descending = $true }, @{ Expression = 'Rank'; Descending = $true }, @{ Expression = 'Added'; Descending = $true }, @{ Expression = { $_.Item.Title } })
    $used = @{}
    while ($Needed-- -gt 0 -and $ranked.Count) {
        # The best show of the least used type.
        $fewest = ($ranked | ForEach-Object { [int]$used[$_.Kind] } | Measure-Object -Minimum).Minimum
        $pick = @($ranked | Where-Object { [int]$used[$_.Kind] -eq $fewest })[0]
        $used[$pick.Kind] = 1 + [int]$used[$pick.Kind]
        $ranked = @($ranked | Where-Object { $_ -ne $pick })
        $pick
    }
}

function Get-PlaylistCycleSection {
    # Cycle holds Number, Filled, Size and Needed. Each pick links to its full card below.
    param($Cycle, [object[]]$Items = @(), [scriptblock]$Encode, [scriptblock]$Poster, [scriptblock]$Scores)
    $dot = ' ' + [char]0xB7 + ' '
    $needed = [int]$Cycle.Needed
    $picks = @(Select-PlaylistCycleShows -Items $Items -Needed $needed)
    $word = if ($needed -eq 1) { 'show' } else { 'shows' }
    $html = "<section id=`"cycle`"><div class=`"head`"><h2>Add $needed $word to continue cycle $($Cycle.Number)</h2><p>$($Cycle.Filled) of $($Cycle.Size) shows are in it</p></div>"
    if ($picks.Count) { $html += '<ul class="shows">' }
    foreach ($pick in $picks) {
        $item = $pick.Item; $progress = Get-PlaylistProp $item 'Progress'
        $count = if ($progress) { [int]$progress.Left } else { [int]$item.Episodes }
        $facts = @(@($item.FirstYear, $item.Genres, "$count episode$(if ($count -ne 1) { 's' })$(if ($progress) { ' left' })") | Where-Object { $_ }) -join $dot
        $day = [datetime]::MinValue
        $since = if ([datetime]::TryParseExact($pick.Added, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$day)) { "<p class=`"facts`">On your list since $($day.ToString('d MMM yyyy', [Globalization.CultureInfo]::InvariantCulture))</p>" } else { '' }
        $html += "<li class=`"show`"><div class=`"thumb`">$(& $Poster $item.Poster $item.Title 'w185')</div><div><h2>$(& $Encode $item.Title)</h2>$(& $Scores (Get-PlaylistProp $item 'Rating') $item.Title)<p class=`"facts`">$(& $Encode $facts)</p>$since<a class=`"to-show`" href=`"#show-$($item.Id)`">Details and search</a></div></li>"
    }
    if ($picks.Count) { $html += '</ul>' }
    if ($picks.Count -lt $needed) {
        $left = $needed - $picks.Count
        $html += "<p class=`"facts more`">Your list has no $(if ($picks.Count) { 'other ' })show ready to watch for $left of these places. Add more to your S&eacute;ries note.</p>"
    }
    return $html + '</section>'
}

function Get-PlaylistShowsSection {
    # The helpers are the page's own script blocks, so everything looks and links alike.
    param($Wanted, [string]$SearchUrl, [scriptblock]$Encode, [scriptblock]$Poster, [scriptblock]$Scores)
    $dot = ' ' + [char]0xB7 + ' '
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $items = @($Wanted.Items | Sort-Object @{ Expression = { Get-PlaylistShowScore (Get-PlaylistProp $_ 'Rating') }; Descending = $true }, Title)
    $link = { param($Url, $Class, $Text) "<a href=`"$(& $Encode $Url)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"$Class`">$Text</a>" }
    # 2026-12-29 reads as 29 Dec 2026.
    $nice = { param($Text) [regex]::Replace([string]$Text, '\b\d{4}-\d\d-\d\d\b', { param($m) $day = [datetime]::MinValue; if ([datetime]::TryParse($m.Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$day)) { $day.ToString('d MMM yyyy', [Globalization.CultureInfo]::InvariantCulture) } else { $m.Value } }) }
    $html = @('<section id="shows"><div class="head"><h2>Shows to consider</h2><p>From your S&eacute;ries note' + $(if (Get-PlaylistProp $Wanted 'Picked' $false) { ' and the daily review' }) + '</p></div>')

    $news = @($items | Where-Object Change | ForEach-Object { [pscustomobject]@{ Date = $_.ChangedAt; Title = $_.Title; Text = $_.Change; Id = $_.Id } } | Sort-Object Date -Descending)
    if ($news.Count) {
        $html += '<div class="changes"><h3>What changed lately</h3><ul>' + (-join @($news | Select-Object -First 8 | ForEach-Object { "<li><a href=`"#show-$($_.Id)`">$(& $Encode $_.Title)</a> $(& $Encode (& $nice $_.Text))<span class=`"date`">$(& $nice $_.Date)</span></li>" })) + '</ul></div>'
    }
    if ($items.Count) {
        $groups = [ordered]@{ all = 'All'; started = 'Already started'; finished = 'Finished'; more = 'More coming'; canceled = 'Canceled'; open = 'No new season yet' }
        $group = { param($Phase) if ($Phase -in 'coming', 'airing', 'soon') { 'more' } else { $Phase } }
        $html += '<div class="tools"><div role="group" aria-label="Filter shows">' + (-join @($groups.Keys | ForEach-Object {
            $key = $_; $count = @($items | Where-Object { $key -eq 'all' -or ($key -eq 'started' -and (Get-PlaylistProp $_ 'Progress')) -or (& $group $_.Phase) -eq $key }).Count
            if ($count) { "<button type=`"button`" class=`"drop`" data-show=`"$key`" aria-pressed=`"$(if ($key -eq 'all') { 'true' } else { 'false' })`">$($groups[$key]) $count</button>" }
        })) + '</div><label>Sort by <select id="order"><option value="score">Best scores</option><option value="hours">Shortest to watch</option><option value="news">Latest news</option><option value="name">Name</option></select></label></div>'
        $html += '<ul id="shows-pending" class="rows"></ul><ul class="cands">'
        foreach ($item in $items) {
            $hours = if ($item.Minutes -and $item.Episodes) { [math]::Max(1, [math]::Round($item.Minutes * $item.Episodes / 60)) } else { 0 }
            $progress = Get-PlaylistProp $item 'Progress'
            # Once started, "shortest to watch" counts only what is left.
            $left = if ($progress) { [math]::Round($item.Minutes * $progress.Left / 60, 1) } else { $hours }
            $years = $item.FirstYear
            if ($item.Phase -in 'finished', 'canceled' -and $item.LastAir -and $item.LastAir.Substring(0, 4) -ne $years) { $years += [char]0x2013 + $item.LastAir.Substring(0, 4) }
            $facts = @(@($years, $item.Genres, $item.Network) | Where-Object { $_ }) -join $dot
            $length = @($(if ($item.Seasons) { "$($item.Seasons) season$(if ($item.Seasons -ne 1) { 's' })"; "$($item.Episodes) episodes" }; if ($hours) { "about $hours h" }) | Where-Object { $_ }) -join $dot
            $say = & $nice $item.Say
            if ($item.Phase -eq 'open' -and $item.LastAir) { $say = "No new season yet, last aired $(& $nice $item.LastAir)" }
            $latest = @(@($item.News | ForEach-Object Date) + @($(if ($item.Change) { $item.ChangedAt })) | Where-Object { $_ } | Sort-Object | Select-Object -Last 1) -join ''
            # The poster itself, out of focus, colors the card.
            $glow = if ($item.Poster -match '^/[\w.-]+$') { " style=`"--poster:url('https://image.tmdb.org/t/p/w92$($item.Poster)')`"" } else { '' }
            # Only shows written in the note can be removed from it.
            $listed = if (Get-PlaylistProp $item 'Listed' $false) { " data-listed=`"$(& $Encode $item.Note)`"" } else { '' }
            $html += "<li class=`"cand`" id=`"show-$($item.Id)`" data-group=`"$(& $group $item.Phase)`" data-score=`"$(Get-PlaylistShowScore (Get-PlaylistProp $item 'Rating'))`" data-started=`"$([int][bool]$progress)`" data-hours=`"$(([double]$left).ToString([Globalization.CultureInfo]::InvariantCulture))`" data-news=`"$latest`"$listed$glow><div class=`"thumb`">$(& $Poster $item.Poster $item.Title 'w342')</div><div class=`"what`"><h3 class=`"title`">$(& $Encode $item.Title)</h3>"
            if ($item.Original) { $html += "<span class=`"original`" dir=`"auto`">$(& $Encode $item.Original)</span>" }
            $html += "<p class=`"facts`">$(& $Encode $facts)</p><p class=`"facts`">$(& $Encode $length)</p><div class=`"line`">$(& $Scores (Get-PlaylistProp $item 'Rating') $item.Title)<span class=`"phase`" data-phase=`"$($item.Phase)`">$(& $Encode $say)</span></div>"
            $searchName = $item.Title; $searchText = 'Search'; $findUrl = Get-PlaylistSearchUrl -Template $SearchUrl -Show $item.Title
            if ($progress) {
                $next = $progress.Next; $name = ''
                $code = if ($next) { 'S{0:00}E{1:00}' -f [int]$next.S, [int]$next.E } else { '' }
                if ($next -and $progress.Out) {
                    $line = "Next: $code"; $name = [string]$next.Title
                    # A season still airing may have episodes Plex does not list yet.
                    if ($progress.WholeSeason -and -not ($item.Phase -eq 'airing' -and $item.Season -eq $next.S)) {
                        $searchText = 'Search S{0:00}' -f [int]$next.S
                        $findUrl = Get-PlaylistSearchUrl -Template $SearchUrl -Show $item.Title -Season $next.S
                    }
                    else { $searchText = "Search $code"; $findUrl = Get-PlaylistSearchUrl -Template $SearchUrl -Show $item.Title -Season $next.S -Episode $next.E }
                    $searchName = "$($item.Title) $($searchText.Substring(7))"
                }
                else {
                    $findUrl = ''
                    $line = if ($next) { "Up to date, $code $(if ($next.Date) { "airs $(& $nice $next.Date)" } else { 'has no date yet' })" } else { 'You have watched it all' }
                }
                $done = $progress.Watched + $progress.Holes; $share = [int][math]::Round(100 * $done / [math]::Max(1, $done + $progress.Left))
                $about = if ($progress.Left) { "$($progress.Left) episode$(if ($progress.Left -ne 1) { 's' }) left$(if ($item.Minutes) { ", about $([math]::Max(1, [math]::Round($left))) h" })" } else { '' }
                if ($about) { $about = "<p class=`"facts`">$about</p>" }
                $tip = "$($progress.Watched) marked as watched in Plex, last S{0:00}E{1:00}" -f [int]$progress.Last.S, [int]$progress.Last.E
                if ($progress.LastDate) { $tip += ", most recently $(& $nice $progress.LastDate)" }
                if ($progress.Holes) { $tip += ". $($progress.Holes) earlier ones are not marked." }
                $html += "<div class=`"next`" title=`"$(& $Encode $tip)`"><p><strong>$line</strong>$(if ($name) { "<span>$(& $Encode $name)</span>" })</p><i><u style=`"width:$share%`"></u></i>$about</div>"
            }
            if ($item.Shared -and -not $progress) { $html += '<p class="facts">Not sure this is the show you meant by &quot;' + (& $Encode $item.Note) + '&quot;. If it is not, write its full name and year in the note.</p>' }
            if ($item.Overview) { $html += "<p class=`"plot`" title=`"$(& $Encode $item.Overview)`">$(& $Encode $item.Overview)</p>" }
            $heads = @($item.News | Where-Object { $_.Url -match '^https://news\.google\.com/' } | ForEach-Object { "<p>$(& $link $_.Url 'headline' (& $Encode $_.Title)) <span class=`"date`">$(& $Encode $_.Source), $(& $nice $_.Date)</span></p>" })
            if ($heads.Count) {
                $html += "<div class=`"news`">$($heads[0])"
                if ($heads.Count -gt 1) { $html += "<details><summary>$($heads.Count - 1) more headline$(if ($heads.Count -gt 2) { 's' })</summary>$(-join @($heads | Select-Object -Skip 1))</details>" }
                $html += '</div>'
            }
            $search = if ($findUrl -match '^https?://') { "<a href=`"$(& $Encode $findUrl)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"go$(if ($progress) { ' main' })`" aria-label=`"Search for $(& $Encode $searchName)`">$searchText</a>" }
            $trailer = if ($item.Trailer) { & $link "https://www.youtube.com/watch?v=$($item.Trailer)" 'go' 'Trailer' }
            $html += "<div class=`"acts`">$search$trailer</div></div></li>"
        }
        $html += '</ul>'
    }
    if ($Wanted.Owned.Count) { $html += "<p class=`"facts more`">Already in Plex: $(& $Encode ($Wanted.Owned -join ', '))</p>" }
    if ($Wanted.Unmatched.Count) { $html += "<p class=`"facts more`">Not found on TMDb, check the name or add the year: $(& $Encode ($Wanted.Unmatched -join ', '))</p>" }
    return ($html -join "`n") + '</section>'
}
