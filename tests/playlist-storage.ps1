# The storage dashboard, the summary of the movie list and the arrows between sections. Offline.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('playlist-storage-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $tmp)
try {
    $config = Join-Path $tmp 'config.json'
    [IO.File]::WriteAllText($config, '{"libraries":[{"name":"Films","unit":"file"},{"name":"Series","unit":"show"}]}')
    Assert-True 'without a storage history there is no dashboard data' ($null -eq (Get-PlaylistStorage -HistoryDirectory $tmp -ConfigPath $config))

    $culture = [Globalization.CultureInfo]::InvariantCulture
    $ago = { param($Days, $Hour = 0) (Get-Date).Date.AddDays(-$Days).AddMinutes($Hour * 60).ToString('o', $culture) }
    $first = & $ago 20
    $file = { param($Path, $GB, $Library, $Root, $State = 'Present') [pscustomobject]@{ Path = $Path; Size = [long]($GB * 1GB); FirstSeen = $first; State = $State; Library = $Library; Root = $Root } }
    $files = [ordered]@{}
    foreach ($f in @(
            (& $file 'D:\Films\Big.Film.2020.1080p.mkv' 40 'Films' 'D:\Films'), (& $file 'D:\Films\seen.mkv' 10 'Films' 'D:\Films'), (& $file 'E:\Films\Gone.mkv' 99 'Films' 'E:\Films' 'Missing'),
            (& $file 'D:\Series\Some Show\S1\a.mkv' 5 'Series' 'D:\Series'), (& $file 'E:\Series\Some Show\S1\b.mkv' 7 'Series' 'E:\Series'))) { $files[$f.Path.ToLowerInvariant()] = $f }
    [IO.File]::WriteAllText((Join-Path $tmp 'index.json'), (ConvertTo-Json -InputObject ([ordered]@{ Version = 1; At = (& $ago 0); Files = $files }) -Depth 5))
    $lines = @(
        @{ at = $first; event = 'appeared'; path = 'D:\Films\seen.mkv'; size = 10GB; library = 'Films' }
        @{ at = (& $ago 3 1); event = 'appeared'; path = 'D:\Films\Big.Film.2020.1080p.mkv'; size = 40GB; library = 'Films' }
        @{ at = (& $ago 2 1); event = 'vanished'; path = 'E:\Films\Gone.mkv'; size = 99GB; library = 'Films' }
        @{ at = (& $ago 1 1); event = 'vanished'; path = 'D:\Series\Some Show\S1\b.mkv'; size = 7GB; library = 'Series' }
        @{ at = (& $ago 1 2); event = 'appeared'; path = 'E:\Series\Some Show\S1\b.mkv'; size = 7GB; library = 'Series' }
        @{ at = (& $ago 1 3); event = 'moved'; path = 'D:\Downloads\seen.mkv'; dest = 'D:\Films\seen.mkv'; size = 10GB; library = 'Films' }
        @{ at = (& $ago 1 4); event = 'vanished'; path = 'D:\Downloads\a.mkv'; size = 5GB; library = 'Series' }
        @{ at = (& $ago 1 5); event = 'appeared'; path = 'D:\Series\Some Show\S1\a.mkv'; size = 5GB; library = 'Series' }
        @{ at = (& $ago 60); event = 'vanished'; path = 'D:\Films\old.mkv'; size = 500GB; library = 'Films' })
    foreach ($line in $lines) { [IO.File]::AppendAllText((Join-Path $tmp "events-$(([datetime]$line.at).ToString('yyyyMM')).jsonl"), (ConvertTo-Json -InputObject $line -Compress) + "`n") }
    [IO.File]::AppendAllText((Join-Path $tmp "events-$((Get-Date).ToString('yyyyMM')).jsonl"), "{`"event`":`"moved`" broken`n")
    $library = @(
        [pscustomobject]@{ Type = 'movie'; Title = 'Seen <Film>'; Show = ''; Paths = @('D:\Films\seen.mkv'); Watched = $true; AddedAt = 1700000000 }
        [pscustomobject]@{ Type = 'episode'; Title = 'A'; Show = 'Some: Show'; Paths = @('D:\Series\Some Show\S1\a.mkv'); Watched = $false; AddedAt = 1700000000 })
    $s = Get-PlaylistStorage -HistoryDirectory $tmp -ConfigPath $config -Library $library
    Assert-True 'only files still present count' ($s.Files -eq 4 -and $s.Size -eq 62GB -and $s.MovieCount -eq 2 -and $s.ShowCount -eq 1)
    Assert-True 'each drive knows its movies and shows' ($s.Drives['D'].Movies -eq 50GB -and $s.Drives['D'].Shows -eq 5GB -and $s.Drives['E'].Shows -eq 7GB)
    Assert-True 'a folder without punctuation is the same show' ($s.ShowCount -eq 1 -and $s.Recent[0].Name -eq 'Some: Show')
    Assert-Equal 'a file unknown to Plex gets a readable name' (@($s.Recent | Where-Object Kind -eq 'added')[0].Name) 'Big Film'
    Assert-True 'a watched movie is not among those waiting' ('Seen <Film>' -notin @($s.Oldest | ForEach-Object Name))
    Assert-Equal 'the first scan is not an addition, and a move is neither' (($s.Days | Measure-Object Added -Sum).Sum / 1GB) 40
    Assert-Equal 'removed files count once, and only those of the period' (($s.Days | Measure-Object Removed -Sum).Sum / 1GB) 99
    Assert-True 'a file gone here and new there is one move' (@($s.Recent | Where-Object Kind -eq 'moved').Count -eq 1 -and $s.Recent[0].From -eq 'D' -and $s.Recent[0].To -eq 'E')
    Assert-Equal 'a move within one drive is not listed' @($s.Recent | Where-Object { $_.Kind -eq 'moved' -and $_.From -eq $_.To }).Count 0

    $page = Join-Path $tmp 'page.html'
    $s.Recent[0].Name = 'Seen <Film>'
    $drives = @([pscustomobject]@{ Letter = 'D'; Free = 900GB; Total = 2TB }, [pscustomobject]@{ Letter = 'E'; Free = 1GB; Total = 1TB })
    $films = @(1..6 | ForEach-Object { [pscustomobject]@{ Title = "Film $_"; Id = "tmdb://$_"; Query = "Film $_"; Matched = $true; ReleaseDate = "20$($_)1-05-06"; Note = "Film $_"; Runtime = 60; Genres = 'Drama, Comedy'; Rating = [pscustomobject]@{ Imdb = '7.0' } } })
    Write-PlaylistDownloadList -Path $page -Drives $drives -Storage $s -Movies ([pscustomobject]@{ Missing = $films; Unreleased = 0 }) -DownloadItems @([pscustomobject]@{ Show = 'S'; Season = 1; Episode = 1; AirDate = '' })
    $text = [IO.File]::ReadAllText($page)
    Assert-Equal 'the dashboard has all its panels' (@([regex]::Matches($text, 'data-panel="(\w+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|') 'drives|recent|waiting'
    Assert-True 'the page does not list what is watched and still here' (-not $text.Contains('already watched</span>') -and -not $text.Contains('Watched and still here'))
    Assert-True 'names are escaped' ($text.Contains('Seen &lt;Film&gt;') -and -not $text.Contains('Seen <Film>'))
    Assert-True 'moves say from where to where' ($text.Contains('Moved from <b class="drive" data-drive="D">D:</b> &rarr; <b class="drive" data-drive="E">E:</b>'))
    Assert-Equal 'a notice shows its drives the same way, but not a letter in a title' (Add-PlaylistDriveBadges 'Plan B: X is too slow to play from K:. Free 2 GB on C: first') 'Plan B: X is too slow to play from <b class="drive" data-drive="K">K:</b>. Free 2 GB on <b class="drive" data-drive="C">C:</b> first'
    Assert-True 'large drives do not overflow' ($text -match 'title="56% used"' -and $text -match 'title="100% used"')
    Assert-True 'the movie list is summed up' ($text.Contains('Your list at a glance') -and $text.Contains('<strong>6 h</strong>') -and $text.Contains('Decades'))
    Assert-Equal 'each arrow leads to the next section, and the last has none' (@([regex]::Matches($text, 'class="down" href="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|') '#area-movies|#area-series'
    Assert-Equal 'every section can be collapsed' ([regex]::Matches($text, '<button type="button" class="fold" aria-expanded="true">')).Count ([regex]::Matches($text, '<div class="area" ')).Count
    Assert-True 'the scale follows the window, never what the sections hold' ($text -match '(?s)const fit = \(\) => \{(.*?)main\.style\.zoom = zoom' -and $Matches[1] -notmatch 'offset|scrollHeight|getBoundingClientRect')
    Assert-True 'no marker is left behind' (-not $text.Contains('<!--after'))

    # What arrived in Plex after the page was made.
    $arrived = @([pscustomobject]@{ Type = 'episode'; Show = 'S'; Season = 1; Episode = 1; Ids = @() }, [pscustomobject]@{ Type = 'movie'; Show = ''; Season = 0; Episode = 0; Ids = @('tmdb://2') })
    $saved = @{ DownloadItems = @([pscustomobject]@{ Show = 'S'; Season = 1; Episode = 1 }, [pscustomobject]@{ Show = 'S'; Season = 1; Episode = 2 }); Movies = [pscustomobject]@{ Missing = $films }; Round = [pscustomobject]@{ Size = 5; Landed = @() } }
    Update-PlaylistPageArrivals -Page $saved -Library $arrived
    Assert-Equal 'an episode that arrived is no longer to download' (@($saved.DownloadItems | ForEach-Object Episode) -join '|') '2'
    Assert-Equal 'a movie that arrived leaves the list and fills the round' "$($saved.Movies.Missing.Count) $($saved.Round.Landed.Title -join '|')" '5 Film 2'
    # The forecast: 100 GB free, 250 needed, watching the playlist in order.
    $now = Get-Date
    $title = { param($Id, $Type = 'episode', $Watched = $false) [pscustomobject]@{ Identity = $Id; Type = $Type; Title = "T<$Id>"; Show = 'Show & Co'; Season = 1; Episode = 2; Paths = @("D:\$Id.mkv"); Watched = $Watched } }
    $queue = @((& $title 'a'), (& $title 'b'), (& $title 'c' 'movie'), (& $title 'd'), (& $title 'e'))
    $sizes = @{ 'D:\a.mkv' = 10GB; 'D:\b.mkv' = 40GB; 'D:\c.mkv' = 100GB; 'D:\d.mkv' = 50GB }
    $gone = { param([int[]]$DaysAgo) @($DaysAgo | ForEach-Object { [pscustomobject]@{ At = $now.AddDays(-$_).AddHours(1).ToString('o'); Bytes = 2GB } }) }
    $f = Get-PlaylistForecast -Queue $queue -Sizes $sizes -Free 100GB -Now $now -Retirements (& $gone (1..60))
    Assert-True 'the light turns green after the title that reaches the goal' ($f.Reached -and $f.Count -eq 3 -and $f.Path[-1].Item.Identity -eq 'c' -and $f.Path[-1].After -eq 250GB)
    Assert-True 'one title a day gives three days' ($f.Rate -eq 1 -and $f.Day -eq $now.Date.AddDays(3) -and $f.Early -eq $f.Late)
    Assert-True 'one more a day is sooner' ($f.Faster -eq 2 -and $f.FasterDay -eq $now.Date.AddDays(2))
    Assert-Equal 'a file of unknown size counts as an average one' ($f.Total / 1GB) 350
    $seen = Get-PlaylistForecast -Queue $queue -Library @((& $title 'b' 'episode' $true)) -Sizes $sizes -Free 100GB -Now $now
    Assert-True 'a watched title frees space without being watched again' ($seen.Count -eq 2 -and $seen.Path.Count -eq 3 -and (@($seen.Next | ForEach-Object { $_.Item.Identity }) -join ',') -eq 'a,c,d,e')
    Assert-True 'without past viewing there is no date' ($null -eq $seen.Day -and $seen.Rate -eq 0)
    $burst = Get-PlaylistForecast -Queue $queue -Sizes $sizes -Free 100GB -Now $now -Retirements (& $gone (@(1..14) + @(1..14) + 60))
    Assert-True 'an uneven pace gives a range around the date' ($burst.Early -lt $burst.Day -and $burst.Day -lt $burst.Late)
    Assert-True 'a playlist too small never reaches it' (-not (Get-PlaylistForecast -Queue $queue -Sizes $sizes -Free 100GB -StartGB 900 -Now $now).Reached)
    Assert-True 'enough space needs nothing' ((Get-PlaylistForecast -Queue $queue -Sizes $sizes -Free 250GB -Now $now).Ready)
    Assert-True 'an empty playlist is no error' (-not (Get-PlaylistForecast -Free 1GB -Now $now).Reached)
    $show = { param($Forecast) $s | Add-Member -NotePropertyName Forecast -NotePropertyValue $Forecast -Force; Write-PlaylistDownloadList -Path $page -Drives $drives -Storage $s; [IO.File]::ReadAllText($page) }
    $text = & $show $f
    Assert-True 'the page says when, where and what is next' ($text.Contains("Around $($now.AddDays(3).ToString('d MMM', $culture))") -and $text.Contains('2 episodes and 1 movie to go. The light turns green after <b>T&lt;c&gt;</b>') -and $text.Contains('Show &amp; Co') -and -not $text.Contains('T<c>'))
    Assert-Equal 'the bar ends exactly at the goal' ([math]::Round((@([regex]::Matches([regex]::Match($text, '<div class="road".*?</div>').Value, 'width:([\d.]+)%') | ForEach-Object { [double]::Parse($_.Groups[1].Value, $culture) }) | Measure-Object -Sum).Sum, 1)) 100
    Assert-True 'a green light still shows what is next' ((& $show (Get-PlaylistForecast -Queue $queue -Sizes $sizes -Free 260GB -Now $now)) -match 'Ready now(?s).*Up next')
    Assert-True 'an empty playlist still gives a page' ((& $show (Get-PlaylistForecast -Free 1GB -Now $now)).Contains('Not with this playlist'))

    Write-PlaylistDownloadList -Path $page -Drives $drives -DownloadItems @([pscustomobject]@{ Show = 'S'; Season = 1; Episode = 1; AirDate = '' })
    $plain = [IO.File]::ReadAllText($page)
    Assert-True 'without the history the drives still show' ($plain.Contains('class="drives"') -and -not $plain.Contains('class="panel"'))
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
Write-TestResult 'playlist-storage'
