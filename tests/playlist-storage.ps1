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
        @{ at = (& $ago 60); event = 'vanished'; path = 'D:\Films\old.mkv'; size = 500GB; library = 'Films' })
    foreach ($line in $lines) { [IO.File]::AppendAllText((Join-Path $tmp "events-$(([datetime]$line.at).ToString('yyyyMM')).jsonl"), (ConvertTo-Json -InputObject $line -Compress) + "`n") }
    [IO.File]::AppendAllText((Join-Path $tmp "events-$((Get-Date).ToString('yyyyMM')).jsonl"), "{`"event`":`"moved`" broken`n")
    $library = @(
        [pscustomobject]@{ Type = 'movie'; Title = 'Seen <Film>'; Show = ''; Paths = @('D:\Films\seen.mkv'); Watched = $true; AddedAt = 1700000000 }
        [pscustomobject]@{ Type = 'episode'; Title = 'A'; Show = 'Some: Show'; Paths = @('D:\Series\Some Show\S1\a.mkv'); Watched = $false; AddedAt = 1700000000 })
    $s = Get-PlaylistStorage -HistoryDirectory $tmp -ConfigPath $config -Library $library
    Assert-True 'only files still present count' ($s.Files -eq 4 -and $s.Size -eq 62GB -and $s.MovieCount -eq 2 -and $s.ShowCount -eq 1)
    Assert-True 'each drive knows its movies and shows' ($s.Drives['D'].Movies -eq 50GB -and $s.Drives['D'].Shows -eq 5GB -and $s.Drives['E'].Shows -eq 7GB)
    Assert-True 'a folder without punctuation is the same show' ($s.TopShows.Count -eq 1 -and $s.TopShows[0].Name -eq 'Some: Show' -and $s.TopShows[0].Size -eq 12GB)
    Assert-Equal 'a file unknown to Plex gets a readable name' $s.TopMovies[0].Name 'Big Film'
    Assert-True 'watched files are counted' ($s.Watched -eq 10GB -and $s.TopWatched.Count -eq 1)
    Assert-Equal 'the first scan is not an addition, and a move is neither' (($s.Days | Measure-Object Added -Sum).Sum / 1GB) 40
    Assert-Equal 'removed files count once, and only those of the period' (($s.Days | Measure-Object Removed -Sum).Sum / 1GB) 99
    Assert-True 'a file gone here and new there is one move' (@($s.Recent | Where-Object Kind -eq 'moved').Count -eq 1 -and $s.Recent[0].From -eq 'D' -and $s.Recent[0].To -eq 'E')

    $page = Join-Path $tmp 'page.html'
    $drives = @([pscustomobject]@{ Letter = 'D'; Free = 900GB; Total = 2TB }, [pscustomobject]@{ Letter = 'E'; Free = 1GB; Total = 1TB })
    $films = @(1..6 | ForEach-Object { [pscustomobject]@{ Title = "Film $_"; Id = "tmdb://$_"; Query = "Film $_"; Matched = $true; ReleaseDate = "20$($_)1-05-06"; Note = "Film $_"; Runtime = 60; Genres = 'Drama, Comedy'; Rating = [pscustomobject]@{ Imdb = '7.0' } } })
    Write-PlaylistDownloadList -Path $page -Drives $drives -Storage $s -Movies ([pscustomobject]@{ Missing = $films; Unreleased = 0 }) -DownloadItems @([pscustomobject]@{ Show = 'S'; Season = 1; Episode = 1; AirDate = '' })
    $text = [IO.File]::ReadAllText($page)
    Assert-Equal 'the dashboard has all its panels' (@([regex]::Matches($text, 'data-panel="(\w+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|') 'drives|watched|shows|days|recent|movies'
    Assert-True 'names are escaped' ($text.Contains('Seen &lt;Film&gt;') -and -not $text.Contains('Seen <Film>'))
    Assert-True 'moves say from where to where' ($text.Contains('Moved from D: to E:'))
    Assert-True 'large drives do not overflow' ($text -match 'title="56% used"' -and $text -match 'title="100% used"')
    Assert-True 'the movie list is summed up' ($text.Contains('Your list at a glance') -and $text.Contains('<strong>6 h</strong>') -and $text.Contains('Decades'))
    Assert-Equal 'each arrow leads to the next section, and the last has none' (@([regex]::Matches($text, 'class="down" href="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|') '#area-movies|#area-series'
    Assert-True 'no marker is left behind' (-not $text.Contains('<!--after'))
    Write-PlaylistDownloadList -Path $page -Drives $drives -DownloadItems @([pscustomobject]@{ Show = 'S'; Season = 1; Episode = 1; AirDate = '' })
    $plain = [IO.File]::ReadAllText($page)
    Assert-True 'without the history the drives still show' ($plain.Contains('class="drives"') -and -not $plain.Contains('class="panel"'))
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
Write-TestResult 'playlist-storage'
