# The storage dashboard at the top of the download page. Loaded by playlist-lib.ps1.
# It only reads: file sizes and events come from storage-history\ (see storage-history.ps1), names and
# what was watched come from Plex. Without that history the page still shows the drives.

function Get-PlaylistStorage {
    # Library is every movie and episode in Plex. Days counts back from today.
    param([string]$HistoryDirectory, [string]$ConfigPath, [object[]]$Library = @(), [int]$Days = 30, [int]$Top = 12)
    $indexPath = Join-Path $HistoryDirectory 'index.json'
    if (-not (Test-Path -LiteralPath $indexPath)) { return $null }
    $index = [IO.File]::ReadAllText($indexPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $showLibraries = @(if (Test-Path -LiteralPath $ConfigPath) { ([IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json).libraries | Where-Object { $_.unit -eq 'show' } | ForEach-Object name })
    $known = @{}
    # Folder names lack the punctuation of the real title, so both spellings must count as one show.
    $proper = @{}; $letters = { param($Text) ([string]$Text -replace '[^\p{L}\p{N}]', '') }
    foreach ($item in $Library) {
        foreach ($path in $item.Paths) { $known[[string]$path] = $item }
        if ($item.Type -eq 'episode' -and $item.Show) { $proper[(& $letters $item.Show)] = $item.Show }
    }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $time = { param($Text) [datetime]::Parse([string]$Text, $culture, [Globalization.DateTimeStyles]::RoundtripKind) }
    # A file Plex does not know goes by its folder or its own name.
    $nameOf = {
        param($Path, $Root, $IsShow)
        $item = $known[$Path]
        if ($item) { if ($item.Type -eq 'episode' -and $item.Show) { return $item.Show } else { return $item.Title } }
        $rest = if ($Root -and $Path.StartsWith($Root, [StringComparison]::OrdinalIgnoreCase)) { $Path.Substring($Root.Length).Trim('\') } else { [IO.Path]::GetFileName($Path) }
        $first = $rest.Split('\')[0]
        if (-not $IsShow -and $first -eq $rest) { $first = [IO.Path]::GetFileNameWithoutExtension($first) }
        $plain = ($first -replace '[._]', ' ') -replace '\s*\(?\b((19|20)\d\d|S\d\dE\d\d|2160p|1080p|720p)\b.*$', ''
        if (-not $plain.Trim()) { $plain = $first }
        $full = $proper[(& $letters $plain)]
        if ($IsShow -and $full) { return $full } else { return $plain.Trim() }
    }

    $drives = @{}; $titles = @{}; $sizes = @{}; $files = 0; $bytes = 0L; $watched = 0L; $watchedFiles = 0; $start = ''
    foreach ($property in $index.Files.PSObject.Properties) {
        $file = $property.Value
        if (-not $start -or [string]::CompareOrdinal([string]$file.FirstSeen, $start) -lt 0) { $start = [string]$file.FirstSeen }
        if ($file.State -ne 'Present') { continue }
        $size = [long]$file.Size; $isShow = $file.Library -in $showLibraries; $sizes[[string]$file.Path] = $size
        $letter = $file.Path.Substring(0, 1).ToUpperInvariant()
        if (-not $drives[$letter]) { $drives[$letter] = [pscustomobject]@{ Movies = 0L; Shows = 0L } }
        if ($isShow) { $drives[$letter].Shows += $size } else { $drives[$letter].Movies += $size }
        $name = & $nameOf $file.Path $file.Root $isShow
        $key = "$isShow|$name"
        if (-not $titles[$key]) { $titles[$key] = [pscustomobject]@{ Name = $name; IsShow = $isShow; Size = 0L; Files = 0; Watched = 0L; WatchedFiles = 0; Since = 0L } }
        $title = $titles[$key]; $title.Size += $size; $title.Files++; $files++; $bytes += $size
        if ($known[$file.Path]) { $title.Since = [long]$known[$file.Path].AddedAt }
        if ($known[$file.Path] -and $known[$file.Path].Watched) { $title.Watched += $size; $title.WatchedFiles++; $watched += $size; $watchedFiles++ }
    }

    # The first scan ever saw every file as new; those are not additions.
    $from = (Get-Date).Date.AddDays(1 - $Days); $events = @()
    foreach ($log in @(Get-ChildItem -LiteralPath $HistoryDirectory -Filter 'events-*.jsonl' -File | Where-Object { $_.BaseName -ge ('events-' + $from.ToString('yyyyMM', $culture)) } | Sort-Object Name)) {
        foreach ($line in [IO.File]::ReadAllLines($log.FullName, [Text.Encoding]::UTF8)) {
            if ($line -notmatch '"event":"(appeared|reappeared|vanished|moved)"') { continue }
            try { $entry = $line | ConvertFrom-Json; $at = & $time $entry.at } catch { continue }
            if ($at -lt $from -or [string]$entry.at -eq $start) { continue }
            $size = [long](Get-PlaylistProp $entry 'size' 0); if (-not $size) { $size = [long]([double](Get-PlaylistProp $entry 'sizeGB' 0) * 1GB) }
            $kind = switch ($entry.event) { 'vanished' { 'removed' } 'moved' { 'moved' } default { 'added' } }
            $events += [pscustomobject]@{ At = $at; Kind = $kind; Size = $size; Path = [string]$entry.path; Dest = [string](Get-PlaylistProp $entry 'dest' ''); File = [IO.Path]::GetFileName([string]$entry.path); Library = [string](Get-PlaylistProp $entry 'library' '') }
        }
    }
    # The same file gone here and new there was moved, even when the scans did not match them.
    foreach ($pair in @($events | Where-Object Kind -ne 'moved' | Group-Object { "$($_.File)|$($_.Size)" } | Where-Object Count -gt 1)) {
        $new = @($pair.Group | Where-Object Kind -eq 'added'); $gone = @($pair.Group | Where-Object Kind -eq 'removed')
        for ($i = 0; $i -lt [math]::Min($new.Count, $gone.Count); $i++) {
            if ([math]::Abs(($new[$i].At - $gone[$i].At).TotalHours) -gt 72) { continue }
            $new[$i].Kind = 'moved'; $new[$i].Dest = $new[$i].Path; $new[$i].Path = $gone[$i].Path; $gone[$i].Kind = ''
        }
    }
    $perDay = [ordered]@{}
    for ($i = 0; $i -lt $Days; $i++) { $day = $from.AddDays($i); $perDay[$day.ToString('yyyy-MM-dd', $culture)] = [pscustomobject]@{ Date = $day; Added = 0L; Removed = 0L } }
    foreach ($entry in $events) {
        $day = $perDay[$entry.At.ToString('yyyy-MM-dd', $culture)]
        if ($day -and $entry.Kind -eq 'added') { $day.Added += $entry.Size } elseif ($day -and $entry.Kind -eq 'removed') { $day.Removed += $entry.Size }
    }
    # Several episodes of a show handled together are one line. A move within one drive changes no space, so it is left out.
    $recent = @($events | Where-Object { $_.Kind -and -not ($_.Kind -eq 'moved' -and $_.Path.Substring(0, 1) -eq $_.Dest.Substring(0, 1)) } | ForEach-Object {
            $current = if ($_.Dest) { $_.Dest } else { $_.Path }
            $root = if ($current -match '^(?<root>.*?\\(Filmes|S.ries|Movies|Shows|TV Shows))\\') { $Matches.root } else { '' }
            $_ | Add-Member -NotePropertyName Name -NotePropertyValue (& $nameOf $current $root ($_.Library -in $showLibraries)) -PassThru
        } | Group-Object { "$($_.At.ToString('yyyy-MM-dd HH', $culture))|$($_.Kind)|$($_.Name)|$(if ($_.Kind -eq 'moved') { $_.Path.Substring(0, 1) + $_.Dest.Substring(0, 1) })" } | ForEach-Object {
            $one = $_.Group[0]
            [pscustomobject]@{ At = $one.At; Kind = $one.Kind; Name = $one.Name; Files = $_.Count; Size = [long]($_.Group | Measure-Object Size -Sum).Sum; From = $one.Path.Substring(0, 1).ToUpperInvariant(); To = $(if ($one.Dest) { $one.Dest.Substring(0, 1).ToUpperInvariant() } else { '' }) }
        } | Sort-Object At -Descending | Select-Object -First (4 * $Top))
    $all = @($titles.Values)
    return [pscustomobject]@{
        At = & $time $index.At; Files = $files; Size = $bytes; Watched = $watched; WatchedFiles = $watchedFiles; Drives = $drives
        MovieCount = @($all | Where-Object { -not $_.IsShow }).Count; ShowCount = @($all | Where-Object IsShow).Count
        MovieSize = [long](@($all | Where-Object { -not $_.IsShow }) | Measure-Object Size -Sum).Sum
        TopWatched = @($all | Where-Object Watched | Sort-Object Watched -Descending | Select-Object -First $Top)
        # Movies still not watched after the longest time here.
        Oldest = @($all | Where-Object { -not $_.IsShow -and -not $_.Watched -and $_.Since } | Sort-Object Since | Select-Object -First $Top)
        Days = @($perDay.Values); Recent = $recent; Sizes = $sizes
    }
}

function Format-PlaylistSize {
    param([double]$Bytes)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1TB) { return ($Bytes / 1TB).ToString('0.0', $culture) + ' TB' }
    if ($Bytes -gt 0 -and $Bytes -lt 1GB) { return ($Bytes / 1GB).ToString('0.0', $culture) + ' GB' }
    return ($Bytes / 1GB).ToString('0', $culture) + ' GB'
}

function Get-PlaylistDriveBadge {
    param([string]$Letter)
    return "<b class=`"drive`" data-drive=`"$Letter`">${Letter}:</b>"
}

function Add-PlaylistDriveBadges {
    # For a sentence that is already HTML. Only a letter after one of these words is a drive: a title can hold 'B:' too.
    param([string]$Html)
    return [regex]::Replace($Html, '(?<=\b(?:from|on|off) )([A-Z]):(?![\w\\/])', { param($Match) Get-PlaylistDriveBadge $Match.Groups[1].Value })
}

function Get-PlaylistForecast {
    # When watching the playlist in its order frees enough space for the next round of movies. Watched files are
    # deleted by the playlist run, so each title gives back its size. Retirements are those past deletions: they
    # tell how many titles a day the user really watches. New downloads are not foreseen.
    param([object[]]$Queue = @(), [object[]]$Library = @(), [object[]]$Retirements = @(), [hashtable]$Sizes = @{}, [double]$Free = 0, [int]$StartGB = 250, [datetime]$Now = (Get-Date), [int]$Show = 5)
    $goal = [double]$StartGB * 1GB
    $seen = @{}; foreach ($item in $Library) { if ($item.Watched) { $seen[[string]$item.Identity] = $true } }
    $steps = @(foreach ($item in @($Queue | Where-Object { $_ })) {
        $size = 0L
        foreach ($path in @($item.Paths | Where-Object { $_ })) { $size += [long]$Sizes[[string]$path] }
        [pscustomobject]@{ Item = $item; Size = $size; Watched = [bool]($item.Watched -or $seen[[string]$item.Identity]); Place = 0; After = 0.0; Poster = '' }
    })
    # A file the last scan did not see yet counts as an average one.
    $average = [long]($steps | Where-Object Size | Measure-Object Size -Average).Average
    $total = $Free; $place = 0; $path = @(); $reached = $Free -ge $goal
    foreach ($step in $steps) {
        if (-not $step.Size) { $step.Size = $average }
        $total += $step.Size; $step.After = $total
        # Already watched: its space comes back without watching anything more.
        if (-not $step.Watched) { $place++; $step.Place = $place }
        if (-not $reached) { $path += $step; if ($total -ge $goal) { $reached = $true } }
    }
    $count = @($path | Where-Object { -not $_.Watched }).Count

    $times = @(foreach ($record in @($Retirements | Where-Object { $_ })) {
        try { [pscustomobject]@{ At = [datetime]::Parse([string]$record.At, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind); Bytes = [double](Get-PlaylistProp $record 'Bytes' 0) } } catch { }
    }) | Sort-Object At
    $times = @($times); $rates = @()
    if ($times.Count) {
        # Watching comes in bursts: the middle of three periods is the estimate, the other two its range.
        $history = [math]::Max(7, ($Now - $times[0].At).TotalDays)
        $rates = @(foreach ($days in 14, 30, 60) { @($times | Where-Object { $_.At -gt $Now.AddDays(-$days) }).Count / [math]::Min($days, $history) }) | Sort-Object
        $rates = @($rates)
    }
    $dayFor = { param($Rate) if ($Rate -gt 0) { $Now.Date.AddDays([math]::Ceiling($count / $Rate)) } }
    $month = @($times | Where-Object { $_.At -gt $Now.AddDays(-30) })
    $rate = if ($rates.Count) { [double]$rates[1] } else { 0.0 }
    # One more title a day than now.
    $faster = [int][math]::Floor($rate) + 1
    return [pscustomobject]@{
        Goal = $goal; Free = $Free; Ready = $Free -ge $goal; Reached = $reached; Total = $total
        Path = $path; Count = $count; Next = @($steps | Where-Object { -not $_.Watched } | Select-Object -First $Show)
        Rate = $rate; MonthCount = $month.Count; MonthSize = [double]($month | Measure-Object Bytes -Sum).Sum
        Day = $(if ($rates.Count) { & $dayFor $rate }); Early = $(if ($rates.Count) { & $dayFor $rates[2] }); Late = $(if ($rates.Count) { & $dayFor $rates[0] })
        Faster = $faster; FasterDay = (& $dayFor $faster)
    }
}

function Get-PlaylistForecastPanel {
    param($Forecast, [double]$Added = 0, [scriptblock]$Encode, [scriptblock]$Poster)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $f = $Forecast; $next = @($f.Next); $goal = Format-PlaylistSize $f.Goal
    $plural = { param($Number, $Word) "$Number $Word$(if ($Number -ne 1) { 's' })" }
    $date = { param($Day) if (($Day - (Get-Date)).TotalDays -gt 180) { $Day.ToString('MMMM yyyy', $culture) } else { $Day.ToString('d MMM', $culture) } }
    $name = { param($Item) if ($Item.Type -eq 'episode') { '{0} S{1:00}E{2:00}' -f $Item.Show, [int]$Item.Season, [int]$Item.Episode } else { [string]$Item.Title } }
    $last = if (@($f.Path).Count) { @($f.Path)[-1] }
    if ($f.Ready) { $big = 'Ready now'; $say = "You already have the $goal for the next round. Watching on keeps it that way." }
    elseif (-not $f.Reached) { $big = 'Not with this playlist'; $say = "All of it would bring you to $(Format-PlaylistSize $f.Total) free. The rest has to be deleted by hand." }
    elseif (-not $f.Count) { $big = 'On the next run'; $say = 'What you already watched is enough. Its files are about to be deleted.' }
    else {
        $movies = @($f.Path | Where-Object { -not $_.Watched -and $_.Item.Type -eq 'movie' }).Count
        $mix = @(if ($f.Count - $movies) { & $plural ($f.Count - $movies) 'episode' }; if ($movies) { & $plural $movies 'movie' }) -join ' and '
        $big = if ($f.Day) { "Around $(& $date $f.Day)" } else { "After $(& $plural $f.Count 'title')" }
        $say = "$mix to go. The light turns green after <b>$(& $Encode (& $name $last.Item))</b>."
        if ($f.Day -and $f.Early -and $f.Late -and $f.Early -ne $f.Late) { $say += " Between $(& $date $f.Early) and $(& $date $f.Late), going by your last two months." }
        elseif ($f.Day -and $f.Early -and -not $f.Late) { $say += " As early as $(& $date $f.Early)." }
        elseif (-not $f.Day) { $say += ' A date appears once you have watched something lately.' }
    }
    $html = "<section class=`"panel`" data-panel=`"forecast`"><div class=`"panel-head`"><h3>Next green light</h3><p>$goal free across all drives</p></div><div class=`"goal`"><strong>$big</strong><p>$say</p></div>"
    if (-not $f.Ready) {
        # The whole bar is the goal: what is free now, then every title on the way as wide as its size.
        $part = { param($Bytes) (100 * [math]::Max([double]0, [double]$Bytes) / $f.Goal).ToString('0.###', $culture) }
        $html += "<div class=`"road`" role=`"img`" aria-label=`"$(Format-PlaylistSize $f.Free) of $goal free`"><u class=`"is-watched`" style=`"width:$(& $part $f.Free)%`" title=`"Free now: $(Format-PlaylistSize $f.Free)`"></u>"
        foreach ($step in $f.Path) {
            $kind = if ($step.Item.Type -eq 'movie') { 'movies' } else { 'shows' }
            $html += "<u class=`"is-$kind`" style=`"width:$(& $part ([math]::Min([double]$step.Size, $f.Goal - ($step.After - $step.Size))))%`" title=`"$(& $Encode (& $name $step.Item)): $(Format-PlaylistSize $step.Size)`"></u>"
        }
        $html += "</div><p class=`"axis date`"><span><b class=`"key is-watched`"></b>$(Format-PlaylistSize $(if ($f.Free -ge 1GB) { [math]::Floor($f.Free / 1GB) * 1GB } else { $f.Free })) free now<b class=`"key is-shows`"></b>Episodes<b class=`"key is-movies`"></b>Movies</span><span>$goal</span></p>"
    }
    if ($next.Count) {
        $html += '<div class="panel-head up-head"><h3>Up next</h3><p>Watched files are deleted for you</p></div><ol class="up">' + (-join @($next | ForEach-Object {
            $isEpisode = $_.Item.Type -eq 'episode'
            $title = if ($isEpisode) { $_.Item.Show } else { $_.Item.Title }
            $about = if ($isEpisode) { 'S{0:00}E{1:00} {2}' -f [int]$_.Item.Season, [int]$_.Item.Episode, $_.Item.Title } else { 'Movie' }
            "<li><div class=`"thumb`">$(& $Poster $_.Poster $title 'w185')</div><div class=`"up-text`"><h3 title=`"$(& $Encode $title)`">$(& $Encode $title)</h3><span class=`"date`" title=`"$(& $Encode $about)`">$(& $Encode $about)</span><strong>+$(Format-PlaylistSize $_.Size)</strong><span class=`"date`">then $(Format-PlaylistSize $_.After) free</span></div></li>"
        })) + '</ol>'
        $gain = [double]($next | Measure-Object Size -Sum).Sum
        $tips = @(if ($next.Count -gt 1) { "Watch these $($next.Count) to free <b>$(Format-PlaylistSize $gain)</b>$(if (-not $f.Ready) { ", $([int][math]::Min(100, [math]::Round(100 * $gain / ($f.Goal - $f.Free))))% of what is missing" })." })
        if (-not $f.Ready) {
            $largest = $f.Path | Where-Object { -not $_.Watched } | Sort-Object Size -Descending | Select-Object -First 1
            if ($largest) { $tips += "Biggest step on the way: <b>$(& $Encode (& $name $largest.Item))</b>, $(Format-PlaylistSize $largest.Size), number $($largest.Place) in line." }
            if ($f.Reached -and $f.Count -and $f.FasterDay -and (-not $f.Day -or $f.FasterDay -lt $f.Day)) { $tips += "Watch <b>$($f.Faster) a day</b> to get there by <b>$(& $date $f.FasterDay)</b>." }
        }
        $html += '<ul class="tips">' + (-join @($tips | ForEach-Object { "<li>$_</li>" })) + '</ul>'
    }
    $basis = @(if ($f.MonthCount) { "In the last 30 days you watched $(& $plural $f.MonthCount 'title') from the playlist and freed $(Format-PlaylistSize $f.MonthSize)." })
    if (-not $f.Ready) { $basis += "New downloads push the date back$(if ($Added) { ": $(Format-PlaylistSize $Added) arrived in the same time" })." }
    return $html + "<p class=`"basis date`">$($basis -join ' ')</p></section>"
}

function Get-PlaylistStorageSection {    # Signal is the traffic light, already written by the page.
    param($Storage, [object[]]$Drives = @(), [string]$Signal = '', [int]$StartGB = 250, [scriptblock]$Encode, [scriptblock]$Poster)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $known = @($Drives | Where-Object { $_ -and $_.Total })
    $width = { param($Part, $Whole) if ($Whole) { ([math]::Max([double]0, [math]::Min([double]100, [double](100 * $Part / $Whole)))).ToString('0.##', $culture) } else { '0' } }
    $space = ''
    if ($known.Count) {
        $space = '<ul class="drives" aria-label="Free space">' + (-join @($known | ForEach-Object {
            $taken = $_.Total - $_.Free
            $used = [int][math]::Round(100 * $taken / $_.Total)
            $free = if ($_.Free -ge 1TB) { Format-PlaylistSize $_.Free } else { '{0:0} GB' -f ($_.Free / 1GB) }
            # Same colors as the traffic light: green has room, amber is filling up, red is nearly full.
            $level = if ($used -ge 95) { 'full' } elseif ($used -ge 80) { 'filling' } else { 'room' }
            $holds = if ($Storage) { $Storage.Drives[[string]$_.Letter] }
            $bar = "<u style=`"width:$used%`"></u>"; $note = "$used% used"
            if ($Storage) {
                $movies = if ($holds) { $holds.Movies } else { 0 }; $shows = if ($holds) { $holds.Shows } else { 0 }; $other = [math]::Max([double]0, [double]($taken - $movies - $shows))
                $bar = "<u class=`"is-movies`" style=`"width:$(& $width $movies $_.Total)%`"></u><u class=`"is-shows`" style=`"width:$(& $width $shows $_.Total)%`"></u><u class=`"is-other`" style=`"width:$(& $width $other $_.Total)%`"></u>"
                $note = "<span class=`"detail`">" + "movies $(Format-PlaylistSize $movies), shows $(Format-PlaylistSize $shows), other $(Format-PlaylistSize $other), </span>of $(Format-PlaylistSize $_.Total)"
            }
            "<li data-level=`"$level`" title=`"$used% used`"><span>$(Get-PlaylistDriveBadge $_.Letter) <strong>$free</strong> free</span><i>$bar</i><span class=`"date`">$note</span></li>"
        })) + '</ul>'
    }
    if (-not $Storage) { return "<section class=`"top`">$Signal$space</section>" }

    $panel = { param($Name, $Title, $About, $Inner) "<section class=`"panel`" data-panel=`"$Name`"><div class=`"panel-head`"><h3>$Title</h3><p>$About</p></div>$Inner</section>" }
    $dot = '<b class="key is-{0}"></b>{1}'
    $bars = {
        # Each bar is as long as its share of the largest one; the green part is watched.
        param($Items, $Size, $Kind, $Count)
        $most = [double](@($Items | ForEach-Object { $_.$Size }) | Measure-Object -Maximum).Maximum
        '<ol class="bars">' + (-join @($Items | ForEach-Object {
            $done = if ($Size -eq 'Watched') { $_.Watched } else { [math]::Min([double]$_.Watched, [double]$_.Size) }
            "<li><span class=`"label`">$(& $Encode $_.Name)</span><strong>$(Format-PlaylistSize $_.$Size)</strong><i><u class=`"is-watched`" style=`"width:$(& $width $done $most)%`"></u><u class=`"is-$Kind`" style=`"width:$(& $width ($_.$Size - $done) $most)%`"></u></i><span class=`"date`">$(& $Count $_)</span></li>"
        })) + '</ol>'
    }
    $plural = { param($Number, $Word) "$Number $Word$(if ($Number -ne 1) { 's' })" }
    $freeAll = [double](@($known) | Measure-Object Free -Sum).Sum; $totalAll = [double](@($known) | Measure-Object Total -Sum).Sum
    $added = [double]($Storage.Days | Measure-Object Added -Sum).Sum; $removed = [double]($Storage.Days | Measure-Object Removed -Sum).Sum
    $tile = { param($Value, $Label, $About) "<div class=`"tile`"><strong>$Value</strong><span>$Label</span><span class=`"date`">$About</span></div>" }
    $short = [math]::Max([double]0, [double]($StartGB * 1GB - $freeAll))
    $enough = if (-not $Storage.Watched) { 'Nothing to clear yet' } elseif (-not $short) { 'Could be cleared for more space' } elseif ($Storage.Watched -ge $short) { "Clearing $(Format-PlaylistSize $short) of it starts the next round" } else { 'Not enough alone for the next round' }
    $html = "<section class=`"top dash`"><div class=`"tiles`">$Signal"
    if ($known.Count) { $html += & $tile (Format-PlaylistSize $(if ($freeAll -lt 1TB) { [math]::Floor($freeAll / 1GB) * 1GB } else { $freeAll })) 'free' "of $(Format-PlaylistSize $totalAll) on $(& $plural $known.Count 'drive')" }
    $html += & $tile (Format-PlaylistSize $Storage.Size) 'in the library' "$(& $plural $Storage.MovieCount 'movie'), $(& $plural $Storage.ShowCount 'show')"
    $html += & $tile (Format-PlaylistSize $Storage.Watched) 'already watched' $enough
    $html += (& $tile "$(if ($added -ge $removed) { '+' } else { '&minus;' })$(Format-PlaylistSize ([math]::Abs($added - $removed)))" "in $($Storage.Days.Count) days" "$(Format-PlaylistSize $added) added, $(Format-PlaylistSize $removed) removed") + '</div>'

    $forecast = Get-PlaylistProp $Storage 'Forecast'
    if ($forecast) { $html += Get-PlaylistForecastPanel -Forecast $forecast -Added $added -Encode $Encode -Poster $Poster }
    $html += & $panel 'drives' 'Drives' (($dot -f 'movies', 'Movies') + ($dot -f 'shows', 'Shows') + ($dot -f 'other', 'Other files') + ($dot -f 'free', 'Free')) $space
    $lines = -join @($Storage.Recent | ForEach-Object {
        $what = if ($_.Kind -eq 'moved') { "Moved from $(Get-PlaylistDriveBadge $_.From) &rarr; $(Get-PlaylistDriveBadge $_.To)" } elseif ($_.Kind -eq 'added') { "Added on $(Get-PlaylistDriveBadge $_.From)" } else { "Removed from $(Get-PlaylistDriveBadge $_.From)" }
        if ($_.Files -gt 1) { $what += ", $($_.Files) files" }
        "<li data-kind=`"$($_.Kind)`"><span class=`"label`">$(& $Encode $_.Name)</span><strong>$(Format-PlaylistSize $_.Size)</strong><span class=`"date`">$what</span><span class=`"date`">$($_.At.ToString('d MMM HH:mm', $culture))</span></li>"
    })
    $html += & $panel 'recent' 'Latest changes' "Files checked $($Storage.At.ToString('d MMM HH:mm', $culture))" $(if ($lines) { "<div class=`"log-box`"><ol class=`"log`">$lines</ol></div>" } else { '<p class="date">Nothing changed lately.</p>' })

    $oldest = if ($Storage.TopWatched.Count -lt 6 -and $Storage.Oldest.Count) {
        '<div class="panel-head more-space"><h3>Waiting the longest</h3><p>Movies not watched yet</p></div>' + (& $bars $Storage.Oldest 'Size' 'movies' { param($t) 'here since ' + [DateTimeOffset]::FromUnixTimeSeconds($t.Since).LocalDateTime.ToString('MMM yyyy', $culture) })
    }
    $html += & $panel 'watched' 'Watched and still here' 'What you could delete first' $(if ($Storage.TopWatched.Count) { & $bars $Storage.TopWatched 'Watched' 'shows' { param($t) if ($t.IsShow) { "$($t.WatchedFiles) of $(& $plural $t.Files 'episode')" } else { 'Movie' } } } else { '<p class="date">Nothing watched takes up space.</p>' }; $oldest)
    return $html + '</section>'
}

function Get-PlaylistMovieGlance {
    # The whole list of wanted movies in numbers. AverageSize is that of the movies already here.
    param([object[]]$Movies = @(), [double]$AverageSize = 0, [scriptblock]$Encode)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $matched = @($Movies | Where-Object Matched)
    if ($matched.Count -lt 5) { return '' }
    $minutes = [double](@($matched | ForEach-Object { [int](Get-PlaylistProp $_ 'Runtime' 0) }) | Measure-Object -Sum).Sum
    $scores = @($matched | ForEach-Object { $s = [string](Get-PlaylistProp (Get-PlaylistProp $_ 'Rating') 'Imdb' ''); if ($s -match '^\d') { [double]::Parse($s, $culture) } })
    $tile = { param($Value, $Label) "<div class=`"tile`"><strong>$Value</strong><span>$Label</span></div>" }
    $html = '<section class="glance"><div class="head"><h2>Your list at a glance</h2></div><div class="tiles">' + (& $tile $Movies.Count 'movies wanted')
    if ($minutes) { $html += & $tile ('{0:0} h' -f ($minutes / 60)) 'to watch them all' }
    if ($scores.Count) { $html += & $tile (($scores | Measure-Object -Average).Average.ToString('0.0', $culture)) 'average on IMDb' }
    if ($AverageSize) { $html += & $tile ('about ' + (Format-PlaylistSize ($AverageSize * $Movies.Count))) 'to download, at your usual size' }
    $chart = {
        param($Title, $Groups)
        $most = [double](@($Groups | ForEach-Object Count) | Measure-Object -Maximum).Maximum
        "<section class=`"panel`"><div class=`"panel-head`"><h3>$Title</h3></div><ol class=`"bars slim`">" + (-join @($Groups | ForEach-Object { "<li><span class=`"label`">$(& $Encode $_.Name)</span><i><u class=`"is-movies`" style=`"width:$((100 * $_.Count / $most).ToString('0.##', $culture))%`"></u></i><strong>$($_.Count)</strong></li>" })) + '</ol></section>'
    }
    $genres = @($matched | ForEach-Object { ([string](Get-PlaylistProp $_ 'Genres' '')) -split ',\s*' } | Where-Object { $_ } | Group-Object | Sort-Object @{ Expression = 'Count'; Descending = $true }, Name | Select-Object -First 7)
    $decades = @($matched | Where-Object { $_.ReleaseDate -match '^\d{4}' } | Group-Object { $_.ReleaseDate.Substring(0, 3) + '0s' } | Sort-Object Name -Descending | Select-Object -First 7)
    $html += '</div><div class="charts">'
    if ($genres.Count) { $html += & $chart 'Genres' $genres }
    if ($decades.Count) { $html += & $chart 'Decades' $decades }
    return $html + '</div></section>'
}

$script:PlaylistStorageStyle = @'

/* Every area is one screen tall, or more when it holds more. */
html { scroll-behavior: smooth; }
@media (prefers-reduced-motion: reduce) { html { scroll-behavior: auto; } }
:root { --screen: 100vh; }
main { max-width: 1640px; padding-top: 16px; padding-bottom: 16px; }
@media (max-width: 1199px) { .detail { display: none; } }
.first, .area { display: flex; flex-direction: column; }
.first { min-height: calc(var(--screen) - 32px); margin-bottom: 32px; scroll-margin-top: 16px; }
.first .area { flex: 1; margin-bottom: 0; padding-bottom: 20px; }
main > .area { min-height: calc(var(--screen) - 32px); padding-bottom: 12px; }
.first header { margin: 20px 0 0; }
.down { display: grid; place-items: center; flex: none; width: 48px; height: 48px; margin: auto auto 0; border-radius: 50%; background: var(--control); color: var(--accent); }
.down:hover { background: var(--fill); color: var(--on); }
.down svg { width: 26px; height: 26px; fill: none; stroke: currentColor; stroke-width: 2.5; stroke-linecap: round; stroke-linejoin: round; }
.area > section + .down, .area > .board + .down { margin-top: 12px; }
.area > .board, .area > .review-box, .area > section:last-of-type:not(.review-box) { flex: 1 0 auto; }
#shows { display: flex; flex-direction: column; }
@media (min-width: 621px) { #shows .cands { flex: 1 1 0; min-height: 520px; overflow-y: auto; padding: 4px 12px 4px 4px; scrollbar-width: thin; align-content: start; grid-auto-rows: max-content; }
  /* Below the episodes and the cycle, the shows to consider fill a screen of their own, with the arrow after them. */
  section + #shows { min-height: calc(var(--screen) - 44px); margin-top: 32px; }
  section + #shows:has(+ .down) { min-height: calc(var(--screen) - 104px); }
  section + #shows > .head { margin-top: 0; }
  #later .rounds { max-height: 600px; overflow-y: auto; padding-right: 12px; scrollbar-width: thin; } }
.review-box:not([hidden]) { display: flex; flex-direction: column; }
.review:has(> .cand:not([hidden])) { display: grid; flex: 1; width: 100%; }
.review-done { flex: 1; width: 100%; }
.review-done:not([hidden]) { display: grid; align-content: center; justify-items: center; }

/* Storage dashboard. */
.is-movies { background: var(--fill); }
.is-shows { background: #15a9fc; }
.is-other { background: #868c96; }
.is-watched { background: var(--good); }
.is-free { background: var(--line); }
.key { display: inline-block; width: 10px; height: 10px; margin: 0 6px 0 14px; border-radius: 3px; }
.key:first-child { margin-left: 0; }
/* A drive has the same color wherever it is named. None of them is a color that already means something here. */
.drive { padding: 0 5px; border-radius: 5px; background: #c9ced6; color: #1c1c1c; font-weight: 700; }
.drive[data-drive=C] { background: #b69cff; }
.drive[data-drive=D] { background: #ff8ccb; }
.drive[data-drive=E] { background: #f3ef7d; }
.drive[data-drive=F] { background: #35e0d0; }
.drive[data-drive=G] { background: #c0e34a; }
.drive[data-drive=H] { background: #ffb08a; }
.drive[data-drive=J] { background: #f2f2f2; }
.drive[data-drive=K] { background: #8f5a2e; color: #fff; }
.dash { flex: 1; display: grid; align-items: stretch; gap: 16px; }
.tiles { display: flex; flex-wrap: wrap; gap: 16px; }
.tile, .dash .light { flex: 1 1 170px; display: flex; flex-direction: column; justify-content: center; padding: 14px 20px; border-radius: 12px; background: #ffffff0d; }
.dash .light { flex: 2 1 380px; flex-direction: row; justify-content: flex-start; }
.tile strong { font: 600 32px/1.15 Bahnschrift, "Segoe UI", system-ui, sans-serif; }
.panel { display: flex; flex-direction: column; min-width: 0; min-height: 0; padding: 14px 20px 16px; border-radius: 12px; background: #ffffff0d; }
.panel-head { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 2px 16px; margin-bottom: 10px; }
.panel-head h3 { margin: 0; font: 600 19px/1.3 Bahnschrift, "Segoe UI", system-ui, sans-serif; }
.panel-head p { margin: 0; color: var(--muted); font-size: 13px; }
.dash .drives { flex: 1; display: flex; flex-direction: column; flex-wrap: nowrap; justify-content: space-between; gap: 8px; }
.dash .drives li { display: grid; grid-template-columns: 1fr auto; gap: 2px 12px; }
.dash .drives i { grid-column: 1 / -1; grid-row: 2; display: flex; width: 100%; height: 12px; margin: 0; border-radius: 6px; }
.dash .drives u { height: 100%; border-radius: 0; }
.dash .drives .is-movies { background: var(--fill); }
.dash .drives .is-shows { background: #15a9fc; }
.dash .drives .is-other { background: #868c96; }
.dash [data-level=full] strong { color: #ff7a5c; }
.dash [data-level=filling] strong { color: var(--accent); }
.dash [data-level=room] strong { color: var(--good); }
.bars, .log { flex: 1 1 0; display: flex; flex-direction: column; gap: 9px; min-height: 130px; overflow-y: auto; padding-right: 10px; scrollbar-width: thin; font-size: 14px; }
.log-box { flex: 1 1 0; display: flex; flex-direction: column; min-height: 130px; }
.bars li { display: grid; grid-template-columns: minmax(0, 1fr) auto; gap: 2px 12px; }
.bars .label, .log .label { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.bars i { grid-column: 1; align-self: center; display: flex; height: 8px; border-radius: 4px; background: #ffffff12; overflow: hidden; }
.bars strong, .log strong { text-align: right; }
.bars u { height: 100%; }
[data-panel=watched] .bars:first-of-type:not(:last-child) { flex: none; min-height: 0; }
.more-space { margin-top: 16px; }
.bars .date { font-size: 12px; text-align: right; }
.bars.slim { min-height: 0; justify-content: space-between; }
.bars.slim li { grid-template-columns: 120px minmax(0, 1fr) 32px; align-items: center; }
.bars.slim i { grid-column: 2; }
.bars.slim strong { text-align: right; }
.goal strong { font: 600 32px/1.15 Bahnschrift, "Segoe UI", system-ui, sans-serif; color: var(--good); }
.goal p, .basis { margin: 2px 0 0; }
.road { display: flex; gap: 1px; height: 16px; margin-top: 12px; border-radius: 8px; background: #ffffff12; overflow: hidden; }
.road u { flex: none; min-width: 0; }
.road u:hover { filter: brightness(1.35); }
.up-head { margin: 16px 0 8px; }
.up { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 170px), 1fr)); gap: 12px; }
.up li { display: grid; grid-template-columns: 64px minmax(0, 1fr); gap: 10px; align-items: center; }
.up .thumb { aspect-ratio: 2 / 3; border-radius: 6px; overflow: hidden; background: var(--art); }
.up li:first-child .thumb { outline: 2px solid var(--fill); outline-offset: 2px; }
.up-text { display: flex; flex-direction: column; min-width: 0; font-size: 13px; }
.up-text h3 { margin: 0; font-size: 14px; }
.up-text h3, .up-text .date { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.up-text strong { color: var(--good); font-size: 17px; }
.tips { display: flex; flex-wrap: wrap; gap: 8px; margin: 14px 0 8px; font-size: 14px; }
.tips li { flex: 1 1 220px; padding: 8px 12px; border-radius: 8px; background: #ffffff12; }
.basis { margin-top: auto; font-size: 13px; }
.log li { display: grid; grid-template-columns: minmax(0, 1fr) auto; gap: 0 12px; padding-left: 12px; border-left: 3px solid #868c96; }
.log li > :nth-child(even) { text-align: right; }
.log .date { overflow: hidden; font-size: 12px; text-overflow: ellipsis; white-space: nowrap; }
.log [data-kind=added] { border-color: var(--fill); }
.log [data-kind=moved] { border-color: #15a9fc; }
.axis { display: flex; justify-content: space-between; margin: 6px 0 0; font-size: 12px; }
.glance .charts { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 320px), 1fr)); gap: 16px; margin-top: 16px; }
@media (min-width: 760px) { .dash { grid-template-columns: repeat(2, minmax(0, 1fr)); } .dash .tiles, .dash [data-panel=forecast], .dash [data-panel=watched] { grid-column: 1 / -1; } }
/* Only the wide layout has room for the older changes. */
@media (max-width: 1099px) { .log li:nth-child(n+13) { display: none; } }
@media (min-width: 1100px) {
  .dash { grid-template-columns: repeat(3, minmax(0, 1fr)); grid-template-rows: auto minmax(min-content, 1.15fr) minmax(230px, 1fr); }
  /* The forecast and the drives get more of the height than the lists below, which can always show more. */
  .dash:has([data-panel=forecast]) { grid-template-rows: auto minmax(min-content, 1.4fr) minmax(300px, 1fr); }
  /* Spare height goes evenly above and below what is next; the tips stay with the line under them. */
  .dash .up-head { margin-top: auto; padding-top: 16px; }
  .dash .tips { margin-top: auto; padding-top: 14px; }
  .dash .tips + .basis { margin-top: 0; }
  .dash .road { height: 20px; border-radius: 10px; }
  .dash .up li { grid-template-columns: 72px minmax(0, 1fr); }
  .dash .drives i { height: 14px; border-radius: 7px; }
  .dash [data-panel=forecast], .dash [data-panel=recent] { grid-column: span 2; }
  .dash [data-panel=watched] { grid-column: auto; }
  .dash .tiles { display: grid; grid-template-columns: 2fr repeat(4, minmax(0, 1fr)); }
  .dash .tile, .dash .light { padding: 12px 18px; }
  .dash .tile .date { font-size: 14px; }
  .dash .tile strong { font-size: 28px; }
  /* As tall as the screen leaves them: these lists scroll by themselves. */
  .dash .bars { contain: size; }
  /* The latest changes read down one column, then down the next. What does not fit is further to the right. */
  .dash .log-box { position: relative; container-type: size; }
  .dash .log { --columns: 3; position: absolute; inset: 0; display: grid; grid-auto-flow: column; grid-template-rows: repeat(auto-fill, minmax(44px, 1fr)); grid-auto-columns: calc((100% - (var(--columns) - 1) * 24px) / var(--columns)); align-items: center; gap: 6px 24px; min-height: 0; padding: 0; overflow: auto hidden; }
  @container (max-width: 800px) { .dash .log { --columns: 2; } }
  @container (min-width: 1190px) { .dash .log { --columns: 4; } }
  /* Two lists share the narrow place: the watched titles take what they need, but leave room for the other list. */
  .dash [data-panel=watched] .bars { min-height: 90px; }
  .dash [data-panel=watched] .bars:first-of-type:not(:last-child) { flex: 0 1 auto; contain: none; }
  .first header { grid-template-columns: 1fr auto 1fr; align-items: center; justify-items: start; gap: 2px 24px; text-align: left; }
  .first header h1 { font-size: 34px; }
  .first header nav { grid-column: 3; grid-row: 1 / span 2; justify-self: end; justify-content: flex-end; margin: 0; }
  .first header .down { grid-column: 2; grid-row: 1 / span 2; margin: 0; }
}
@media (min-width: 1200px) {
  main { max-width: 3000px; padding-top: 16px; padding-bottom: 16px; }
  main > .area { padding-bottom: 12px; }
  .area-name { margin-bottom: 20px; padding-top: 10px; padding-bottom: 10px; }
  .bars, .log { font-size: 15px; }
  .bars .date, .log .date, .axis, .panel-head p, .basis, .up-text { font-size: 14px; }
  .up-text h3 { font-size: 15px; }
  .dash .drives .date { font-size: 14px; }
  .board { grid-template-columns: minmax(0, 3fr) minmax(0, 2fr); }
  #later .rounds { max-height: none; }
  /* What is coming stands beside the two cards, and the long list scrolls by itself. */
  #starwars { display: grid; grid-template-columns: minmax(0, 5fr) minmax(0, 2fr); grid-template-rows: auto auto minmax(420px, 1fr) auto; column-gap: 24px; }
  #starwars > * { grid-column: 1 / -1; }
  #starwars > .saga-cards:not(:last-child), #starwars > #saga-done { grid-column: 1; grid-row: 2; }
  #starwars > #saga-coming { grid-column: 2; grid-row: 2; margin-bottom: 24px; }
  #starwars > .eras-box { grid-row: 3; contain: size; overflow-y: auto; padding: 4px 12px 4px 4px; scrollbar-width: thin; }
  .saga-cards .cand { grid-template-columns: 190px minmax(0, 1fr); gap: 24px; padding: 24px; }
  .now { display: flex; flex-direction: column; }
  .glance { flex: 1; display: flex; flex-direction: column; }
  .glance .charts { flex: 1; }
  .review-box:not([hidden]) { display: grid; grid-template-rows: auto 1fr auto; }
  .review-box > .review, .review-box > .review-done { grid-row: 2; }
  .review-box > .review-keys { grid-row: 3; margin-bottom: 0; }
  .review-box > .review-lists { grid-row: 2 / span 2; }
  .review-box .rows { max-height: max(220px, calc(var(--screen) / 2 - 225px)); }
}
/* The posters of what is next grow with the height a screen has to spare: the dashboard needs about 1140px of it.
   Growing more than that would shrink the whole page to fit. The text beside them keeps 108px. */
@media (min-width: 1200px) {
  .dash .up li { grid-template-columns: clamp(72px, min(72px + (var(--screen) - 1140px) * .34, 100% - 118px), 104px) minmax(0, 1fr); }
  .dash .up-text { line-height: 1.3; }
  .dash .up-text h3 { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; font-size: 16px; line-height: 1.25; white-space: normal; }
  .dash .up-text strong { font-size: 19px; }
}
@media (min-width: 1700px) and (min-height: 1180px) { .dash .up-text h3 + .date { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; white-space: normal; } }
/* The page is enlarged here, so a screen holds fewer of its own pixels. */
@media (min-width: 2000px) { :root { --screen: calc(100vh / 1.15); } }
@media (min-width: 2300px) { :root { --screen: calc(100vh / 1.3); } .eras { columns: 4 480px; } }
@media (min-width: 3000px) { :root { --screen: calc(100vh / 1.4); } }
@media (max-width: 620px) { .first header .down { margin-top: 8px; } .tile, .dash .light { padding: 12px 14px; } }
'@
