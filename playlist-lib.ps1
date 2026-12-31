# Shared playlist engine. Dot-source this file; it has no startup side effects.
# Personal state and credentials are never stored alongside publishable code.
. (Join-Path $PSScriptRoot 'playlist-series.ps1')
. (Join-Path $PSScriptRoot 'playlist-review.ps1')
. (Join-Path $PSScriptRoot 'playlist-starwars.ps1')
. (Join-Path $PSScriptRoot 'playlist-storage.ps1')
function Get-PlaylistProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

function Get-PlaylistBackupPath {
    # Recovery copies live in backup\, apart from the live data. watch.ps1 expires old ones.
    param([string]$DataDirectory, [string]$Name)
    $root = if ([IO.Path]::GetFileName($DataDirectory) -eq 'playlist-data') { [IO.Path]::GetDirectoryName($DataDirectory) } else { $DataDirectory }
    return [IO.Path]::Combine($root, 'backup', $Name)
}

function Move-PlaylistFile {
    # Puts Temp in the place of Path. A browser, antivirus or backup reading Path at that
    # moment blocks it, so try for about three seconds before failing.
    param([string]$Temp, [string]$Path, [string]$Backup = '')
    $old = if ($Backup) { $Backup } else { [NullString]::Value }
    for ($try = 1; ; $try++) {
        try { [IO.File]::Replace($Temp, $Path, $old); return }
        catch {
            if ($try -ge 15 -or -not [IO.File]::Exists($Temp)) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
}

function Write-PlaylistJson {
    # Only the playlist state keeps its previous version; everything else can be rebuilt.
    param([string]$Path, $Value)
    $parent = [IO.Path]::GetDirectoryName($Path)
    $backup = if ([IO.Path]::GetFileName($Path) -eq 'state.json') { Get-PlaylistBackupPath $parent 'playlist-state.json' } else { '' }
    [void][IO.Directory]::CreateDirectory($parent)
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 30), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path) -and $backup) {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backup))
            Move-PlaylistFile $tmp $Path $backup
            # Its age counts from now, or an idle week would expire it at once.
            [IO.File]::SetLastWriteTime($backup, (Get-Date))
        }
        elseif ([IO.File]::Exists($Path)) { Move-PlaylistFile $tmp $Path }
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Invoke-PlaylistPlex {
    param([string]$Path, [ValidateSet('Get','Post','Put','Delete')][string]$Method = 'Get')
    if (-not $Path.StartsWith('/')) { throw 'Plex requests must use local relative API paths.' }
    # No DELETE library/metadata or filesystem operation is supported here.
    if ($Method -ne 'Get' -and $Path -notmatch '^/playlists/\d+(/items(/\d+(/move)?)?)?(\?|$)') {
        throw 'Playlist writes are restricted to the managed playlist.'
    }
    if ($Method -ne 'Get' -and ($Path -notmatch ('^/playlists/' + [regex]::Escape([string]$script:ManagedPlaylistId) + '(/|\?|$)') -or
        [string]$script:ManagedPlaylistId -eq [string]$script:SourcePlaylistId)) { throw 'Refusing a write outside the managed copy.' }
    if ($Method -ne 'Get' -and -not $script:PlaylistApply) { throw 'Writes require -Apply.' }
    $r = Invoke-WebRequest -Uri ($script:PlaylistBase + $Path) -Method $Method -Headers $script:PlaylistHeaders -UseBasicParsing -TimeoutSec 45 -ErrorAction Stop
    if ($r.RawContentStream.Length -gt 0) {
        $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
        if ($text.TrimStart().StartsWith('<')) { return ([xml]$text).DocumentElement }
    }
}

function Get-PlaylistPlexItems {
    param([string]$Path, [string]$Tag = 'Video')
    $offset = 0
    do {
        $sep = if ($Path.Contains('?')) { '&' } else { '?' }
        $page = Invoke-PlaylistPlex ($Path + $sep + "X-Plex-Container-Start=$offset&X-Plex-Container-Size=200")
        $nodes = @($page.SelectNodes($Tag))
        foreach ($node in $nodes) { Write-Output $node }
        $offset += $nodes.Count
        $total = if ($page.HasAttribute('totalSize')) { [int]$page.GetAttribute('totalSize') } else { [int]$page.GetAttribute('size') }
        if ($nodes.Count -eq 0 -and $offset -lt $total) { throw 'Plex returned an incomplete page.' }
    } while ($offset -lt $total)
}

function Convert-PlaylistMedia {
    param($Node, [string]$SectionId = '')
    $ids = @($Node.SelectNodes('Guid') | ForEach-Object { $_.GetAttribute('id') } | Where-Object { $_ } | Sort-Object -Unique)
    $guid = $Node.GetAttribute('guid')
    if ($guid) { $ids += $guid }
    $ids = @($ids | Sort-Object -Unique)
    if (-not $ids.Count) { throw ('No stable identity for ' + $Node.GetAttribute('title')) }
    $identity = @($ids | Where-Object { $_ -match '^plex://' } | Select-Object -First 1)
    if (-not $identity.Count) { $identity = @($ids[0]) }
    $sort = $Node.GetAttribute('titleSort')
    if (-not $sort) { $sort = $Node.GetAttribute('title') -replace '^(?i)(the|a|an)\s+', '' }
    $section = $Node.GetAttribute('librarySectionID')
    if (-not $section) { $section = $SectionId }
    return [pscustomobject]@{ Identity = $identity[0]; Ids = $ids; Key = $Node.GetAttribute('ratingKey')
        PlaylistItemId = $Node.GetAttribute('playlistItemID'); Type = $Node.GetAttribute('type')
        Title = $Node.GetAttribute('title'); SortTitle = $sort; Show = $Node.GetAttribute('grandparentTitle')
        ShowKey = $Node.GetAttribute('grandparentRatingKey'); Season = [int]$Node.GetAttribute('parentIndex')
        Episode = [int]$Node.GetAttribute('index'); ReleaseDate = $Node.GetAttribute('originallyAvailableAt')
        AddedAt = [long]$Node.GetAttribute('addedAt')
        Watched = ([int]$Node.GetAttribute('viewCount') -gt 0); SectionId = $section
        Paths = @($Node.SelectNodes('Media/Part') | ForEach-Object { $_.GetAttribute('file') } | Where-Object { $_ })
        Collections = @($Node.SelectNodes('Collection') | ForEach-Object { $_.GetAttribute('tag') }) }
}

function Get-PlaylistMediaMatches {
    param($Wanted, [object[]]$Library)
    @($Library | Where-Object {
        $candidate = $_
        $candidate.Type -eq $Wanted.Type -and @($Wanted.Ids | Where-Object { $_ -in $candidate.Ids }).Count -gt 0
    })
}

function Resolve-PlaylistMedia {
    param($Wanted, [object[]]$Library)
    $matches = @(Get-PlaylistMediaMatches -Wanted $Wanted -Library $Library)
    if ($matches.Count -eq 1) { return $matches[0] }
    # Multiple editions/matches must never be resolved by arbitrarily taking one.
    return $null
}

function Insert-PlaylistQueueItem {
    param([object[]]$Queue, [int]$Position, $Item)
    $list = [System.Collections.Generic.List[object]]::new()
    $list.AddRange([object[]]$Queue)
    $pos = [math]::Max(0, [math]::Min($Position, $list.Count))
    if ($pos -ge $list.Count) { $list.Add($Item) } else { $list.Insert($pos, $Item) }
    return @($list.ToArray())
}

# --- Temporary absence ---------------------------------------------------------
# The balancer moves files and Plex drops them until it has scanned the new place, often
# giving them new keys. "Not in Plex now" therefore never means "deleted". Everything seen
# in the library is remembered; while something the playlist depends on is away, the manager
# plans nothing, replaces nothing and gives no place away. Only a long absence is a deletion.
function Update-PlaylistLibrarySeen {
    param([hashtable]$Seen, [object[]]$Library, [object[]]$Shows, [datetime]$Now)
    $showIds = @{}; foreach ($show in $Shows) { $showIds[[string]$show.Key] = [string]$show.Identity }
    $result = @{}; $listed = @{}
    foreach ($item in $Library) {
        foreach ($path in $item.Paths) { $listed[$path.ToLowerInvariant()] = $true }
        # Before Plex has matched a new file its identity is provisional and will change.
        if ([string]$item.Identity -notlike 'plex://*') { continue }
        $result[[string]$item.Identity] = [pscustomobject]@{ Identity = [string]$item.Identity; Type = $item.Type; Title = $item.Title; Show = $item.Show
            ShowId = [string]$showIds[[string]$item.ShowKey]; Season = [int]$item.Season; Episode = [int]$item.Episode; SectionId = [string]$item.SectionId
            Paths = @($item.Paths); Watched = [bool]$item.Watched; AbsentSince = '' }
    }
    foreach ($id in $Seen.Keys) {
        if ($result.ContainsKey($id)) { continue }
        $entry = $Seen[$id]
        # The same file under another identity was matched again, not lost.
        if (@($entry.Paths | Where-Object { $_ -and $listed.ContainsKey($_.ToLowerInvariant()) }).Count) { continue }
        $copy = $entry.PSObject.Copy()
        if (-not $copy.AbsentSince) { $copy.AbsentSince = $Now.ToString('o') }
        $result[$id] = $copy
    }
    return $result
}

function Get-PlaylistAbsences {
    # Hold: away, but not proven gone, and the playlist depends on it. Gone: stop waiting.
    param([hashtable]$Seen, [string[]]$QueuedIds = @(), [string[]]$ShowIds = @(), [string[]]$RetiredIds = @(),
        [hashtable]$MovedFiles = @{}, [datetime]$Now, [double]$GraceHours = 48, [double]$FileGraceHours = 168)
    $hold = @(); $gone = @()
    foreach ($entry in @($Seen.Values | Where-Object AbsentSince)) {
        if ($entry.Watched -or $entry.Identity -in $RetiredIds) { $gone += $entry; continue }
        $hours = ($Now - [datetime]::Parse($entry.AbsentSince, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalHours
        $offline = $false; $exists = $false
        foreach ($path in @($entry.Paths | Where-Object { $_ })) {
            try {
                if (-not [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).IsReady) { $offline = $true }
                elseif ([IO.File]::Exists($path)) { $exists = $true }
            }
            catch { $offline = $true }
            if ($MovedFiles.ContainsKey([IO.Path]::GetFileName($path))) { $exists = $true }
        }
        $reason = if ($offline) { 'its drive is not connected' }
            elseif ($exists -and $hours -lt $FileGraceHours) { 'the file exists and Plex has not listed it yet' }
            elseif ($hours -lt $GraceHours) { 'it left Plex a short time ago' }
            else { '' }
        if (-not $reason) { $gone += $entry; continue }
        if ($entry.Identity -in $QueuedIds -or ($entry.ShowId -and $entry.ShowId -in $ShowIds)) {
            $hold += [pscustomobject]@{ Entry = $entry; Reason = $reason }
        }
    }
    return [pscustomobject]@{ Hold = @($hold); Gone = @($gone) }
}

function Get-PlaylistUnlistedMoves {
    # Files moved in the last day that Plex does not list at their new place.
    param([string]$LogDirectory, [object[]]$Library, [datetime]$Now)
    if (-not $LogDirectory -or -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return @() }
    $listed = @{}; foreach ($item in $Library) { foreach ($path in $item.Paths) { $listed[$path.ToLowerInvariant()] = $true } }
    $found = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $LogDirectory -Filter 'moves-*.jsonl' -File | Where-Object { $_.LastWriteTime -gt $Now.AddDays(-1) })) {
        foreach ($line in [IO.File]::ReadAllLines($file.FullName, [Text.Encoding]::UTF8)) {
            if (-not $line.Contains('"moved"')) { continue }
            try { $event = $line | ConvertFrom-Json; $at = [datetime]::Parse($event.at, [cultureinfo]::InvariantCulture) } catch { continue }
            $dest = [string](Get-PlaylistProp $event 'dest' '')
            if ($event.event -ne 'moved' -or $at -lt $Now.AddDays(-1) -or $dest -notmatch '\.(mkv|mp4|avi|m4v|mov|ts|m2ts|wmv|webm)$') { continue }
            if (-not $listed.ContainsKey($dest.ToLowerInvariant()) -and [IO.File]::Exists($dest)) { $found[$dest] = $true }
        }
    }
    return @($found.Keys)
}

function Get-PlaylistRestoreIndex {
    # The slot of a returning item, found by its saved neighbours: a plain position is
    # wrong as soon as anything before it is watched, added or also missing.
    param([object[]]$Queue, $Entry)
    $at = @{}; for ($i = 0; $i -lt $Queue.Count; $i++) { $at[[string]$Queue[$i].Identity] = $i }
    foreach ($id in @(Get-PlaylistProp $Entry 'After' @())) { if ($at.ContainsKey([string]$id)) { return $at[[string]$id] + 1 } }
    foreach ($id in @(Get-PlaylistProp $Entry 'Before' @())) { if ($at.ContainsKey([string]$id)) { return $at[[string]$id] } }
    return [math]::Max(0, [math]::Min([int]$Entry.Position, $Queue.Count))
}

function New-PlaylistMissingEntry {
    param($Item, [int]$Position, [string]$Reason = 'no Plex library item after section refresh', [object[]]$Queue = @())
    # Nearest neighbours first.
    $after = @(for ($i = $Position - 1; $i -ge 0 -and $i -ge $Position - 40 -and $i -lt $Queue.Count; $i--) { [string]$Queue[$i].Identity })
    $before = @(for ($i = $Position + 1; $i -lt $Queue.Count -and $i -le $Position + 40; $i++) { [string]$Queue[$i].Identity })
    $now = (Get-Date).ToString('o')
    [pscustomobject]@{ Identity = $Item.Identity; Ids = @($Item.Ids); Key = [string]$Item.Key
        Type = $Item.Type; Title = $Item.Title; Show = $Item.Show; ShowKey = $Item.ShowKey
        Season = [int]$Item.Season; Episode = [int]$Item.Episode; SectionId = $Item.SectionId
        Paths = @($Item.Paths); Position = $Position; After = $after; Before = $before; FirstSeen = $now; LastChecked = $now; Reason = $Reason }
}

function Update-PlaylistMissingLedger {
    param([string]$Path, [object[]]$Missing = @(), [object[]]$History = @())
    $start = '<!-- playlist-manager:missing:start -->'
    $end = '<!-- playlist-manager:missing:end -->'
    function Escape-LedgerCell { param($Value) ([string]$Value).Replace('|', '\|').Replace("`r", ' ').Replace("`n", ' ') }
    $block = @($start, '## Auto-tracked missing media', '')
    if (@($Missing).Count) {
        $block += '| Show | Episode | Missing since | Last checked | Saved slot | Reason |'
        $block += '| --- | --- | --- | --- | --- | --- |'
        foreach ($entry in @($Missing | Sort-Object Position)) {
            $episode = if ($entry.Type -eq 'episode') { ('S{0:00}E{1:00} {2}' -f [int]$entry.Season, [int]$entry.Episode, $entry.Title) } else { [string]$entry.Title }
            $slot = if ($null -ne $entry.Position) { '#' + ([int]$entry.Position + 1) } else { '' }
            $block += ('| {0} | {1} | {2} | {3} | {4} | {5} |' -f (Escape-LedgerCell $entry.Show), (Escape-LedgerCell $episode), `
                (Escape-LedgerCell $entry.FirstSeen), (Escape-LedgerCell $entry.LastChecked), $slot, (Escape-LedgerCell $entry.Reason))
        }
    }
    else { $block += '_None._' }
    $block += '', '### Auto-tracked resolved media', ''
    if (@($History).Count) {
        $block += '| Show | Episode | Missing since | Resolved | How |'
        $block += '| --- | --- | --- | --- | --- |'
        foreach ($entry in @($History | Sort-Object ResolvedAt)) {
            $episode = if ($entry.Type -eq 'episode') { ('S{0:00}E{1:00} {2}' -f [int]$entry.Season, [int]$entry.Episode, $entry.Title) } else { [string]$entry.Title }
            $block += ('| {0} | {1} | {2} | {3} | {4} |' -f (Escape-LedgerCell $entry.Show), (Escape-LedgerCell $episode), `
                (Escape-LedgerCell $entry.FirstSeen), (Escape-LedgerCell $entry.ResolvedAt), (Escape-LedgerCell $entry.How))
        }
    }
    else { $block += '_None._' }
    $block += '', $end
    $replacement = ($block -join "`n")
    if (Test-Path -LiteralPath $Path) { $text = [IO.File]::ReadAllText($Path) }
    else { $text = "# Library: episodes missing locally`n" }
    $pattern = '(?s)' + [regex]::Escape($start) + '.*?' + [regex]::Escape($end)
    if ([regex]::IsMatch($text, $pattern)) {
        $text = [regex]::Replace($text, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $replacement })
    }
    else { $text = $text.TrimEnd("`r", "`n") + "`n`n" + $replacement + "`n" }
    # Keep the hand-maintained header honest about when the ledger was last
    # reconciled. Only this exact metadata line is rewritten; the prose around
    # it (including any "from"/"jury duty" notes) is left untouched.
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm zzz')
    $text = [regex]::Replace($text, '(?m)^- \*\*Last updated:\*\*[^\r\n]*$', "- **Last updated:** $stamp")
    $parent = [IO.Path]::GetDirectoryName($Path)
    if ($parent) { [void][IO.Directory]::CreateDirectory($parent) }
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, $text, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { Move-PlaylistFile $tmp $Path }
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
    return $replacement
}

function Get-PlaylistRelocatedMedia {
    param([string]$LogDirectory)
    $found = @{}
    if (-not $LogDirectory -or -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return @() }
    foreach ($file in @(Get-ChildItem -LiteralPath $LogDirectory -Filter 'moves-*.jsonl' -File)) {
        foreach ($line in [IO.File]::ReadAllLines($file.FullName, [Text.Encoding]::UTF8)) {
            if (-not $line.Trim()) { continue }
            try { $event = $line | ConvertFrom-Json } catch { continue }
            if ($event.event -ne 'moved') { continue }
            $dest = [string](Get-PlaylistProp $event 'dest' '')
            if (-not $dest -or $dest -match '\.(srt|sub|idx|ass|ssa|vtt|nfo|jpg|png|txt)$' -or -not (Test-Path -LiteralPath $dest)) { continue }
            $episodeMatch = [regex]::Match([string]$dest, '(?i)\bs(?<s>\d{1,2})e(?<e>\d{1,2})\b')
            if (-not $episodeMatch.Success) { continue }
            $showMatch = [regex]::Match($dest, '(?:^|[\\/])(?<show>[^\\/]+)[\\/]Season\s*\d+')
            $show = [string]$showMatch.Groups['show'].Value
            if (-not $show) { continue }
            $season = [int]$episodeMatch.Groups['s'].Value
            $episode = [int]$episodeMatch.Groups['e'].Value
            $key = ('{0}|{1}|{2}' -f $show.ToLowerInvariant(), $season, $episode)
            if (-not $found.ContainsKey($key)) {
                $found[$key] = [pscustomobject]@{ Show = $show; Season = $season; Episode = $episode; Path = $dest }
            }
        }
    }
    return @($found.Values)
}

function Split-PlaylistRelocatedEpisodes {
    # Right after a balancer move Plex can briefly list neither the old nor the new
    # path. An episode whose moved file still exists is not missing. Folder names
    # often differ from Plex titles, so learn them from the show's other episodes.
    param($Show, [object[]]$Missing, [object[]]$Relocated, [object[]]$Episodes)
    $names = @{ (ConvertTo-PlaylistPlainText $Show.Title) = $true }
    if ($Relocated.Count) {
        foreach ($path in @($Episodes | Where-Object { $_.ShowKey -eq $Show.Key } | ForEach-Object Paths)) {
            $folder = [regex]::Match([string]$path, '(?:^|[\\/])(?<show>[^\\/]+)[\\/]Season\s*\d+')
            if ($folder.Success) { $names[(ConvertTo-PlaylistPlainText $folder.Groups['show'].Value)] = $true }
        }
    }
    $own = @($Relocated | Where-Object { $_ -and $names.ContainsKey((ConvertTo-PlaylistPlainText $_.Show)) })
    $moved = @(); $remaining = @()
    foreach ($item in @($Missing | Where-Object { $_ })) {
        $match = @($own | Where-Object { [int]$_.Season -eq [int]$item.Season -and [int]$_.Episode -eq [int]$item.Episode })
        if ($match.Count) { $moved += $match[0] } else { $remaining += $item }
    }
    return [pscustomobject]@{ Missing = $remaining; Moved = $moved }
}

function Get-PlaylistDestroyedMedia {
    param([string]$LogDirectory, [object[]]$Library = @())
    $found = @{}
    if (-not $LogDirectory -or -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return @() }
    foreach ($file in @(Get-ChildItem -LiteralPath $LogDirectory -Filter 'moves-*.jsonl' -File)) {
        foreach ($line in [IO.File]::ReadAllLines($file.FullName, [Text.Encoding]::UTF8)) {
            if (-not $line.Trim()) { continue }
            try { $event = $line | ConvertFrom-Json } catch { continue }
            if ($event.event -notin @('recycle_destroyed', 'move_failed', 'partial_removed')) { continue }
            $sourcePath = [string](Get-PlaylistProp $event 'from' (Get-PlaylistProp $event 'path' ''))
            $name = [string](Get-PlaylistProp $event 'name' '')
            $episodeMatch = [regex]::Match("$name $sourcePath", '(?i)\bs(?<s>\d{1,2})e(?<e>\d{1,2})\b')
            if (-not $episodeMatch.Success) { continue }
            $showMatch = [regex]::Match($sourcePath, '(?:^|[\\/])(?<show>[^\\/]+)[\\/]Season\s*\d+')
            $show = [string]$showMatch.Groups['show'].Value
            if (-not $show) { continue }
            if ($sourcePath -and (Test-Path -LiteralPath $sourcePath)) { continue }
            $season = [int]$episodeMatch.Groups['s'].Value
            $episode = [int]$episodeMatch.Groups['e'].Value
            $replacement = @($Library | Where-Object {
                $_.Type -eq 'episode' -and [string]$_.Show -ieq $show -and [int]$_.Season -eq $season -and [int]$_.Episode -eq $episode -and
                @(@($_.Paths) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }).Count
            })
            if ($replacement.Count) { continue }
            $key = ('{0}|{1}|{2}' -f $show.ToLowerInvariant(), $season, $episode)
            if (-not $found.ContainsKey($key)) {
                $found[$key] = [pscustomobject]@{ Show = $show; Season = $season; Episode = $episode; AirDate = '' }
            }
        }
    }
    return @($found.Values | Sort-Object Show, Season, Episode)
}

function ConvertTo-PlaylistPlainText {
    param([string]$Text)
    $plain = $Text.Normalize([Text.NormalizationForm]::FormD) -replace '\p{M}', '' -replace "['\u2019]", ''
    return ($plain -replace '[^\p{L}\p{Nd}]+', ' ').Trim().ToLowerInvariant()
}

function Get-PlaylistSearchUrl {
    # Release names have no accents or punctuation, so search on plain words only.
    param([string]$Template, [string]$Show, [int]$Season, [int]$Episode)
    if (-not $Template -or -not $Template.Contains('{query}')) { return '' }
    $query = ConvertTo-PlaylistPlainText $Show
    # Movies pass only their title and year.
    if ($Episode) { $query += ' s{0:00}e{1:00}' -f $Season, $Episode }
    elseif ($Season) { $query += ' s{0:00}' -f $Season }
    return $Template.Replace('{query}', [uri]::EscapeDataString($query))
}

# --- Wanted movies -----------------------------------------------------------
# playlist-data/filmes.txt holds one wanted movie per line ("Title 2026"). The
# matched TMDb ids are kept beside it, so a title is only searched for once.
function ConvertFrom-PlaylistWantedLine {
    param([string]$Text)
    $title = $Text.Trim(); $year = 0
    $m = [regex]::Match($title, '^(?<title>.+?)\s+\(?(?<year>(?:19|20)\d{2})\)?$')
    if ($m.Success -and [int]$m.Groups['year'].Value -le (Get-Date).Year + 10) {
        $title = $m.Groups['title'].Value; $year = [int]$m.Groups['year'].Value
    }
    return [pscustomobject]@{ Names = @($title -split '\s+/\s+' | Where-Object { $_ }); Year = $year }
}

function Find-PlaylistWantedMovie {
    # Accept only one exact title (and year, when written). Anything else is left
    # for the user to settle instead of guessing between remakes.
    param([string]$Text)
    $wanted = ConvertFrom-PlaylistWantedLine $Text
    $hits = @{}
    foreach ($name in $wanted.Names) {
        $plain = ConvertTo-PlaylistPlainText $name
        $path = 'search/movie?query=' + [uri]::EscapeDataString($name)
        if ($wanted.Year) { $path += '&year=' + $wanted.Year }
        foreach ($r in @((Get-PlaylistMetadata $path).results | Where-Object { $_ })) {
            if ($plain -notin @((ConvertTo-PlaylistPlainText $r.title), (ConvertTo-PlaylistPlainText $r.original_title))) { continue }
            $hits[[string]$r.id] = $r
        }
    }
    if ($wanted.Year) {
        $sameYear = @($hits.Values | Where-Object { [string]$_.release_date -like "$($wanted.Year)-*" })
        if ($sameYear.Count -eq 1) { return [string]$sameYear[0].id }
    }
    if ($hits.Count -eq 1) { return [string]@($hits.Keys)[0] }
    return ''
}

function Get-PlaylistMovedFiles {
    # Names of files the balancer moved that still exist at their new path.
    param([string]$LogDirectory)
    $names = @{}
    if (-not $LogDirectory -or -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return $names }
    foreach ($file in @(Get-ChildItem -LiteralPath $LogDirectory -Filter 'moves-*.jsonl' -File)) {
        foreach ($line in [IO.File]::ReadAllLines($file.FullName, [Text.Encoding]::UTF8)) {
            if (-not $line.Contains('"moved"')) { continue }
            try { $event = $line | ConvertFrom-Json } catch { continue }
            $dest = [string](Get-PlaylistProp $event 'dest' '')
            if ($event.event -eq 'moved' -and $dest -and (Test-Path -LiteralPath $dest)) { $names[[IO.Path]::GetFileName($dest)] = $dest }
        }
    }
    return $names
}

function Get-PlaylistWantedMovies {
    # Listed when not in Plex and not watched. Unlike episodes, unreleased movies stay
    # listed too (Released = false), because the user put them there. TMDb numbers movies
    # and episodes separately, so only movie items may be passed in.
    param([string]$ListPath, [string]$MatchPath, [object[]]$Library = @(), [string[]]$WatchedIds = @(), [hashtable]$MovedFiles = @{})
    $result = [pscustomobject]@{ Missing = @(); Unreleased = 0; Unmatched = 0; Failed = 0 }
    if (-not (Test-Path -LiteralPath $ListPath)) { return $result }
    $known = @{}
    if (Test-Path -LiteralPath $MatchPath) {
        foreach ($entry in @([IO.File]::ReadAllText($MatchPath) | ConvertFrom-Json | ForEach-Object { $_ })) { $known[[string]$entry.Text] = $entry }
    }
    $before = ConvertTo-Json -InputObject @($known.Values | Sort-Object Text) -Depth 5
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $seen = @{}
    foreach ($line in [IO.File]::ReadAllLines($ListPath, [Text.Encoding]::UTF8)) {
        $text = $line.Trim()
        if (-not $text -or $text.StartsWith('#')) { continue }
        if (-not $known.ContainsKey($text)) {
            $known[$text] = [pscustomobject]@{ Text = $text; TmdbId = ''; Title = ''; ReleaseDate = ''; Watched = $false; File = '' }
        }
        $entry = $known[$text]
        $hasDetails = $null -ne $entry.PSObject.Properties['Original']
        try {
            if (-not $entry.TmdbId) { $entry.TmdbId = Find-PlaylistWantedMovie $text }
            # A past release date is settled; a missing or future one can still change.
            if ($entry.TmdbId -and (-not $hasDetails -or -not $entry.Title -or -not $entry.ReleaseDate -or $entry.ReleaseDate -gt $today)) {
                $detail = Get-PlaylistMetadata "movie/$($entry.TmdbId)"
                $entry.Title = [string]$detail.title; $entry.ReleaseDate = [string]$detail.release_date
                $entry | Add-Member -NotePropertyName Poster -NotePropertyValue ([string](Get-PlaylistProp $detail 'poster_path' '')) -Force
                $entry | Add-Member -NotePropertyName Genres -NotePropertyValue (@(Get-PlaylistProp $detail 'genres' @() | Select-Object -First 2 | ForEach-Object name) -join ', ') -Force
                # A film from a non-English country keeps its original name beside the English one.
                $original = if ((Get-PlaylistProp $detail 'original_language' 'en') -ne 'en') { [string](Get-PlaylistProp $detail 'original_title' '') } else { '' }
                if ($original -ceq $entry.Title) { $original = '' }
                $entry | Add-Member -NotePropertyName Original -NotePropertyValue $original -Force
                $entry | Add-Member -NotePropertyName ImdbId -NotePropertyValue ([string](Get-PlaylistProp $detail 'imdb_id' '')) -Force
                $entry | Add-Member -NotePropertyName Runtime -NotePropertyValue ([int](Get-PlaylistProp $detail 'runtime' 0)) -Force
            }
        }
        catch { $result.Failed++ }
        if (-not $entry.TmdbId) {
            if ($seen.ContainsKey($text)) { continue }
            $seen[$text] = $true; $result.Unmatched++
            $result.Missing += [pscustomobject]@{ Title = $text; ReleaseDate = ''; Query = $text; Matched = $false; Id = ''; Note = $text; Poster = ''; Genres = ''; Runtime = 0 }
            continue
        }
        if ($seen.ContainsKey($entry.TmdbId)) { continue }
        $seen[$entry.TmdbId] = $true
        $id = 'tmdb://' + $entry.TmdbId
        $local = @($Library | Where-Object { $_.Type -eq 'movie' -and $id -in $_.Ids })
        if ($local.Count) {
            if (@($local | Where-Object Watched).Count) { $entry.Watched = $true }
            $path = @($local | ForEach-Object Paths | Where-Object { $_ } | Select-Object -First 1)
            if ($path.Count) { $entry.File = [IO.Path]::GetFileName($path[0]) }
            continue
        }
        if ($id -in $WatchedIds) { $entry.Watched = $true }
        if ($entry.Watched -or ($entry.File -and $MovedFiles.ContainsKey($entry.File))) { continue }
        $released = [bool]($entry.ReleaseDate -and $entry.ReleaseDate -le $today)
        if (-not $released) { $result.Unreleased++ }
        $year = if ($entry.ReleaseDate) { ' ' + $entry.ReleaseDate.Substring(0, 4) } else { '' }
        $title = if ($entry.Title) { $entry.Title } else { $text }
        $result.Missing += [pscustomobject]@{ Title = $title; ReleaseDate = $entry.ReleaseDate; Query = "$title$year"; Matched = $true; Released = $released
            Id = $id; Note = $text; Original = [string](Get-PlaylistProp $entry 'Original' ''); ImdbId = [string](Get-PlaylistProp $entry 'ImdbId' ''); Poster = [string](Get-PlaylistProp $entry 'Poster' ''); Genres = [string](Get-PlaylistProp $entry 'Genres' ''); Runtime = [int](Get-PlaylistProp $entry 'Runtime' 0) }
    }
    $after = @($known.Values | Sort-Object Text)
    if ((ConvertTo-Json -InputObject $after -Depth 5) -cne $before) { Write-PlaylistJson -Path $MatchPath -Value $after }
    return $result
}

function Update-PlaylistMovieRound {
    # The user downloads five movies, lets them land, then starts the next five, to
    # keep local storage under control. A wanted movie that reaches Plex fills a slot
    # whichever one it is; open slots always follow the note's current order.
    param($Movies, [string]$StatePath, [object[]]$Library = @(), [string[]]$WatchedIds = @(), [int]$Size = 5)
    $round = [pscustomobject]@{ Number = 1; Size = $Size; Landed = @(); Waiting = @() }
    if (Test-Path -LiteralPath $StatePath) {
        $saved = [IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
        $round.Number = [int](Get-PlaylistProp $saved 'Number' 1)
        $round.Landed = @(Get-PlaylistProp $saved 'Landed' @())
        $round.Waiting = @(Get-PlaylistProp $saved 'Waiting' @())
    }
    $missing = @($Movies.Missing | Where-Object { $_.Id })
    $missingIds = @($missing | ForEach-Object Id)
    $ownedIds = @($Library | Where-Object { $_.Type -eq 'movie' } | ForEach-Object Ids) + @($WatchedIds)
    $round.Landed = @($round.Landed | Where-Object { $_.Id -notin $missingIds })
    $landedIds = @($round.Landed | ForEach-Object Id)
    foreach ($item in $round.Waiting) {
        if ($item.Id -in $ownedIds -and $item.Id -notin $missingIds -and $item.Id -notin $landedIds) { $round.Landed += $item }
    }
    while ($round.Landed.Count -ge $Size) {
        $round.Number++
        $round.Landed = @($round.Landed | Select-Object -Skip $Size)
    }
    $round.Waiting = @($missing | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Title = $_.Title; Poster = $_.Poster } })
    Write-PlaylistJson -Path $StatePath -Value $round
    return $round
}

function Invoke-PlaylistOmdb {
    param([string]$Query, [string]$ApiKey)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try { return Invoke-RestMethod -Uri ("https://www.omdbapi.com/?$Query&apikey=" + [uri]::EscapeDataString($ApiKey)) -TimeoutSec 20 -ErrorAction Stop }
    catch {
        # Never pass on the original error: it can hold the address, and with it the key.
        $response = Get-PlaylistProp $_.Exception 'Response' $null
        $code = if ($response) { [int]$response.StatusCode } else { 0 }
        if ($code -eq 401) { throw 'OMDb refused the request: check omdbApiKey, or the daily limit is used up.' }
        throw "OMDb request failed ($(if ($code) { "HTTP $code" } else { 'no answer' }))."
    }
}

function Invoke-PlaylistPlexScores {
    # Plex's own metadata service knows both Rotten Tomatoes scores, also for titles outside the library.
    param([string]$ImdbId, [switch]$Show)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $type = if ($Show) { 2 } else { 1 }
    try { return Invoke-RestMethod -Uri "https://metadata.provider.plex.tv/library/metadata/matches?type=$type&guid=imdb%3A%2F%2F$ImdbId" -Headers $script:PlaylistHeaders -TimeoutSec 20 -ErrorAction Stop }
    catch { throw 'Plex metadata request failed; Rotten Tomatoes scores were not updated.' }
}

# Failed score requests in a row, and why the rest of this run asks for no more.
$script:PlaylistScoreFailures = 0
$script:PlaylistScoreStop = ''

function Get-PlaylistRating {
    # IMDb scores through OMDb, Rotten Tomatoes ones (critics and public) through Plex. Saved, because the free key allows
    # 1000 requests a day: titles out for 90 days are asked again after 30 days, rated or not, others after 7.
    # OMDb never answers for some titles (2026-12-30). Such a title waits 1 day, then 2, 4 and so on up to 30,
    # and the others go on. Three failures in a row, or a refused key, stop the requests of the whole run.
    param([string]$ImdbId, [int]$Season = 0, [int]$Episode = 0, [string]$ReleaseDate = '', [hashtable]$Cache, [string]$ApiKey, [switch]$Show)
    $none = [pscustomobject]@{ Imdb = ''; Rotten = ''; Audience = ''; ImdbId = ''; RottenUrl = ''; At = '' }
    if ($ImdbId -notmatch '^tt\d+$') { return $none }
    $key = if ($Episode) { "$ImdbId/$Season/$Episode" } else { $ImdbId }
    $saved = $Cache[$key]
    # Scores saved before the page linked to both sites are asked for again.
    if ($saved -and $saved.PSObject.Properties['RottenUrl'] -and $saved.At) {
        # The show of an episode comes without a date: a score is enough.
        $settled = if ($ReleaseDate) { $ReleaseDate -lt (Get-Date).AddDays(-90).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { [bool]$saved.Imdb }
        $days = if ($settled) { 30 } else { 7 }
        if ([datetime]$saved.At -gt (Get-Date).AddDays(-$days)) { return $saved }
    }
    $retryAt = [string](Get-PlaylistProp $saved 'RetryAt' '')
    if ($retryAt -and [datetime]$retryAt -gt (Get-Date)) { return $saved }
    if (-not $ApiKey -or $script:PlaylistScoreStop) { if ($saved) { return $saved } else { return $none } }
    $query = "i=$ImdbId&tomatoes=true"
    if ($Episode) { $query += "&Season=$Season&Episode=$Episode" }
    try {
        $answer = Invoke-PlaylistOmdb -Query $query -ApiKey $ApiKey
        # Rotten Tomatoes has no scores for single episodes.
        $match = if (-not $Episode) { (Invoke-PlaylistPlexScores -ImdbId $ImdbId -Show:$Show).SelectSingleNode('/MediaContainer/*[@guid]') }
    }
    catch {
        $reason = $_.Exception.Message
        $kept = if ($saved) { $saved } else { $none }
        if ($reason -like 'OMDb refused*') {
            $script:PlaylistScoreStop = $reason; $Cache['failed'] = $reason
            return $kept
        }
        $script:PlaylistScoreFailures++
        $tries = [int](Get-PlaylistProp $saved 'Failures' 0) + 1
        $wait = [math]::Min(30, [math]::Pow(2, [math]::Min($tries, 6) - 1))
        $kept | Add-Member -NotePropertyName Failures -NotePropertyValue $tries -Force
        $kept | Add-Member -NotePropertyName RetryAt -NotePropertyValue (Get-Date).AddDays($wait).ToString('o') -Force
        $Cache[$key] = $kept
        $Cache['failed'] = "No new scores for $key, asked again in $wait day(s): $reason"
        if ($script:PlaylistScoreFailures -ge 3) {
            $script:PlaylistScoreStop = $reason
            $Cache['failed'] = "Three score requests failed in a row, the rest wait for the next run: $reason"
        }
        return $kept
    }
    $script:PlaylistScoreFailures = 0
    $imdb = [string](Get-PlaylistProp $answer 'imdbRating' '')
    $rotten = [string](Get-PlaylistProp $answer 'Ratings' @() | Where-Object { $_.Source -eq 'Rotten Tomatoes' } | Select-Object -First 1 -ExpandProperty Value)
    # Plex gives them as 9.7 for 97%, and uses other sites when Rotten Tomatoes has none.
    $percent = {
        param($Value, $Source)
        if ($Value -and $Source -like 'rottentomatoes:*') { [string][int][math]::Round([double]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture) * 10) + '%' } else { '' }
    }
    # An episode has its own IMDb page. The http addresses OMDb still has are old and dead.
    $pageId = [string](Get-PlaylistProp $answer 'imdbID' '')
    if ($pageId -notmatch '^tt\d+$') { $pageId = $ImdbId }
    $rottenUrl = [string](Get-PlaylistProp $answer 'tomatoURL' '')
    if ($rottenUrl -notmatch '^https://(www\.)?rottentomatoes\.com/[\w./-]+$') { $rottenUrl = '' }
    $audience = ''
    if ($match) {
        $critics = & $percent $match.GetAttribute('rating') $match.GetAttribute('ratingImage')
        if ($critics) { $rotten = $critics }
        $audience = & $percent $match.GetAttribute('audienceRating') $match.GetAttribute('audienceRatingImage')
    }
    $rating = [pscustomobject]@{ Imdb = $(if ($imdb -match '^\d+(\.\d)?$') { $imdb } else { '' }); Rotten = $(if ($rotten -match '^\d+%$') { $rotten } else { '' }); Audience = $audience; ImdbId = $pageId; RottenUrl = $rottenUrl; At = (Get-Date).ToString('o') }
    $Cache[$key] = $rating
    return $rating
}

function Add-PlaylistRatings {
    # Puts Rating on movies, shows and episodes, and ShowRating on episodes.
    param([object[]]$Movies = @(), [object[]]$Episodes = @(), [object[]]$Shows = @(), [string]$CachePath, [string]$ApiKey)
    $cache = @{}
    if (Test-Path -LiteralPath $CachePath) {
        foreach ($p in ([IO.File]::ReadAllText($CachePath) | ConvertFrom-Json).PSObject.Properties) { $cache[$p.Name] = $p.Value }
    }
    foreach ($movie in $Movies) {
        $rating = Get-PlaylistRating -ImdbId (Get-PlaylistProp $movie 'ImdbId' '') -ReleaseDate $movie.ReleaseDate -Cache $cache -ApiKey $ApiKey
        $movie | Add-Member -NotePropertyName Rating -NotePropertyValue $rating -Force
    }
    foreach ($show in $Shows) {
        $rating = Get-PlaylistRating -ImdbId $show.ImdbId -Show -ReleaseDate $show.ReleaseDate -Cache $cache -ApiKey $ApiKey
        $show | Add-Member -NotePropertyName Rating -NotePropertyValue $rating -Force
    }
    foreach ($item in $Episodes) {
        $show = [string](Get-PlaylistProp $item 'ShowImdbId' '')
        $item | Add-Member -NotePropertyName ShowRating -NotePropertyValue (Get-PlaylistRating -ImdbId $show -Show -Cache $cache -ApiKey $ApiKey) -Force
        $item | Add-Member -NotePropertyName Rating -NotePropertyValue (Get-PlaylistRating -ImdbId $show -Season $item.Season -Episode $item.Episode -ReleaseDate $item.AirDate -Cache $cache -ApiKey $ApiKey) -Force
    }
    $failure = [string]$cache['failed']; $cache.Remove('failed')
    if ($ApiKey -and $cache.Count) { Write-PlaylistJson -Path $CachePath -Value $cache }
    return $failure
}

function Get-PlaylistDriveSpace {
    # Free space on every drive that holds a library root; absent drives are left out.
    param([string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return @() }
    $cfg = [IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $letters = @($cfg.libraries | ForEach-Object { $_.roots } | Where-Object { $_ -match '^[A-Za-z]:' } | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() } | Select-Object -Unique)
    foreach ($letter in $letters) {
        try {
            $drive = [IO.DriveInfo]::new($letter)
            if ($drive.IsReady) { [pscustomobject]@{ Letter = $letter; Free = $drive.AvailableFreeSpace; Total = $drive.TotalSize } }
        }
        catch { }
    }
}

function Write-PlaylistDownloadList {
    param([string]$Path, [object[]]$DownloadItems = @(), [string]$SearchUrl = '', $Movies = $null, [string]$MovieNote = '', $Round = $null, [object[]]$Drives = @(), [int]$MovieStartGB = 250, [string]$SyncedChange = '', $Shows = $null, $Review = $null, $StarWars = $null, $Cycle = $null, $MovieReview = $null, $Storage = $null, [string[]]$Notices = @(), [datetime]$CheckedAt = (Get-Date))
    $items = @($DownloadItems | Sort-Object Show, Season, Episode)
    # Never sort these: the order of the user's note is their download priority.
    $movieItems = @(if ($Movies) { $Movies.Missing })
    $encode = { param($Text) [Net.WebUtility]::HtmlEncode([string]$Text) }
    $poster = {
        param($File, $Title, $Size)
        if ($File -match '^/[\w.-]+$') { "<img src=`"https://image.tmdb.org/t/p/$Size$File`" alt=`"`" loading=`"lazy`" referrerpolicy=`"no-referrer`">" }
        else { "<span class=`"noposter`" aria-hidden=`"true`">$(& $encode ([string]$Title).Substring(0, 1))</span>" }
    }
    $searchLink = {
        param($Url, $Name, $Class)
        if ($Url -match '^https?://') { "<a href=`"$(& $encode $Url)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"$Class`" aria-label=`"Search for $(& $encode $Name)`">Search</a>" }
    }
    $scores = {
        param($Rating, $Name)
        $parts = @()
        $link = { param($Url, $Site, $Inner) "<a href=`"$(& $encode $Url)`" target=`"_blank`" rel=`"noopener noreferrer`" title=`"$Site`">$Inner</a>" }
        if (Get-PlaylistProp $Rating 'Imdb' '') { 
            $inner = "<i class=`"imdb`">IMDb</i>$(& $encode $Rating.Imdb)"
            $id = [string](Get-PlaylistProp $Rating 'ImdbId' '')
            $parts += if ($id) { & $link "https://www.imdb.com/title/$id/" 'IMDb' $inner } else { "<span title=`"IMDb`">$inner</span>" }
        }
        foreach ($kind in @(@('Rotten', 'critics', 'critics'), @('Audience', 'audience', 'public'))) {
            $value = [string](Get-PlaylistProp $Rating $kind[0] '')
            if ($value -notmatch '^\d+%$') { continue }
            # The site's own rule: 60% and up is fresh.
            $state = if ([int]$value.TrimEnd('%') -ge 60) { 'fresh' } else { 'rotten' }
            # Without the exact page, a search for the title.
            $url = [string](Get-PlaylistProp $Rating 'RottenUrl' '')
            if (-not $url) { $url = 'https://www.rottentomatoes.com/search?search=' + [uri]::EscapeDataString([string]$Name) }
            $parts += & $link $url "Rotten Tomatoes, $($kind[2])" "<img src=`"playlist-data/icons/$($kind[1])-$state.svg`" alt=`"$($kind[2])`">$value"
        }
        if ($parts.Count) { "<span class=`"scores`">$(-join $parts)</span>" }
    }
    $original = {
        param($Movie)
        $name = [string](Get-PlaylistProp $Movie 'Original' '')
        if ($name) { "<span class=`"original`" dir=`"auto`">$(& $encode $name)</span>" }
    }
    $movieFacts = {
        param($Movie)
        if (-not $Movie.Matched) { return 'not matched on TMDb' }
        $facts = @(if (-not (Get-PlaylistProp $Movie 'Released' $true)) { if ($Movie.ReleaseDate) { "out $($Movie.ReleaseDate)" } else { 'no release date yet' } } else { $Movie.ReleaseDate.Substring(0, 4) })
        $minutes = [int](Get-PlaylistProp $Movie 'Runtime' 0)
        if ($minutes) { $facts += '{0}h{1:00}' -f [math]::Floor($minutes / 60), ($minutes % 60) }
        if (Get-PlaylistProp $Movie 'Genres' '') { $facts += [string]$Movie.Genres }
        return ($facts -join ' &middot; ').Replace('&middot;', [string][char]0xB7)
    }
    $summary = @(); $body = @(); $signal = ''
    # Every area of the page is a block with its own symbol and name. Areas are divs: sections are the parts inside.
    $areaIcons = @{
        storage = '<path d="M4 6h16v5H4zM4 13h16v5H4zM7 8.5h.01M7 15.5h.01"/>'; review = '<path d="M4 6h16v14H4zM4 10h16M8 3v4M16 3v4M9 15l2 2 4-4"/>'
        movies = '<path d="M4 5h16v14H4zM8 5v14M16 5v14M4 12h4M16 12h4"/>'; series = '<path d="M3 8h18v12H3zM8 3l4 5 4-5"/>'
        starwars = '<path d="M12 3l2.6 5.8 6.4.7-4.8 4.2 1.4 6.3L12 16.8 6.4 20l1.4-6.3L3 9.5l6.4-.7z"/>'
    }
    $icon = { param($Area) "<svg viewBox=`"0 0 24 24`" aria-hidden=`"true`">$($areaIcons[$Area])</svg>" }
    $openArea = { param($Area, $Name, $Id = "area-$Area") "<div class=`"area`" id=`"$Id`" data-area=`"$Area`" role=`"region`" aria-label=`"$Name`"><div class=`"area-name`">$(& $icon $Area)<h2><button type=`"button`" class=`"fold`" aria-expanded=`"true`">$Name<svg viewBox=`"0 0 24 24`" aria-hidden=`"true`"><path d=`"M5 9l7 7 7-7`"/></svg></button></h2></div>" }
    # The arrow to the next area is only known once all areas are.
    $closeArea = { param($Area) "<!--after $Area--></div>" }

    $candidates = @(if ($Shows) { $Shows.Items })
    if ($Review -or $MovieReview) {
        $body += & $openArea 'review' $(if ($Review -and $MovieReview) { 'Daily review' } elseif ($Review) { 'Daily shows review' } else { 'Daily movies review' })
        if ($Review -and $MovieReview) { $body += '<div class="review-tabs" id="review-tabs" role="group" aria-label="What to review"></div>' }
        if ($Review) { $body += Get-PlaylistReviewSection -Review $Review -ConsideredIds @($candidates | ForEach-Object Id) -Encode $encode -Poster $poster -Scores $scores }
        if ($MovieReview) { $body += Get-PlaylistReviewSection -Review $MovieReview -ConsideredIds @($movieItems | ForEach-Object { ([string]$_.Id).Replace('tmdb://', '') }) -Encode $encode -Poster $poster -Scores $scores }
        $body += & $closeArea 'review'
    }

    # Shown first in the Shows area: they can be downloaded at any time, light or no light.
    $episodes = @()
    if ($items.Count) {
        $groups = @($items | Group-Object Show)
        $episodeWord = if ($items.Count -eq 1) { 'episode' } else { 'episodes' }
        $showWord = if ($groups.Count -eq 1) { 'show' } else { 'shows' }
        $summary = @("$($items.Count) $episodeWord across $($groups.Count) $showWord") + $summary
        $episodes += '<section id="episodes"><div class="head"><h2>Episodes to download</h2></div><div class="shows">'
        $episodeRow = {
            param($Item, $DateLabel)
            $episode = 'S{0:00}E{1:00}' -f [int]$Item.Season, [int]$Item.Episode
            $airDate = if ($Item.AirDate) { "<span class=`"date`">$DateLabel$(& $encode $Item.AirDate)</span>" } else { '' }
            $url = Get-PlaylistSearchUrl -Template $SearchUrl -Show $Item.Show -Season $Item.Season -Episode $Item.Episode
            "<li><div><b>$episode</b>$airDate$(& $scores (Get-PlaylistProp $Item 'Rating') $Item.Show)$(& $searchLink $url "$($Item.Show) $episode" 'go')</div></li>"
        }
        foreach ($group in $groups) {
            $episodes += "<section class=`"show`"><div class=`"thumb`">$(& $poster (Get-PlaylistProp $group.Group[0] 'Poster' '') $group.Name 'w185')</div><div><h2>$(& $encode $group.Name)</h2>$(& $scores (Get-PlaylistProp $group.Group[0] 'ShowRating') $group.Name)"
            if ($group.Count -le 6) {
                $episodes[-1] += '<ul>'
                foreach ($item in $group.Group) { $episodes += & $episodeRow $item 'aired ' }
                $episodes += '</ul></div></section>'
                continue
            }
            # One row per season: a show with many missing episodes would stretch the area, and the
            # page scales itself down until its tallest area fits the screen.
            $seasons = @($group.Group | Group-Object { [int]$_.Season } | Sort-Object { [int]$_.Name })
            $episodes += "<p class=`"facts`">$($group.Count) episodes in $($seasons.Count) $(if ($seasons.Count -eq 1) { 'season' } else { 'seasons' })</p></div><div class=`"seasons`">"
            foreach ($season in $seasons) {
                $number = [int]$season.Name
                $label = if ($number) { "Season $number" } else { 'Specials' }
                # Season 0 has no season search: the query would be the show's name alone.
                $link = if ($number) { & $searchLink (Get-PlaylistSearchUrl -Template $SearchUrl -Show $group.Name -Season $number) "$($group.Name) season $number" 'go' }
                $episodes += "<details name=`"$(& $encode $group.Name)`" data-season=`"$number`"><summary><strong>$label</strong><span class=`"date`">$($season.Count) $(if ($season.Count -eq 1) { 'episode' } else { 'episodes' })</span>$link</summary><ul>"
                foreach ($item in $season.Group) { $episodes += & $episodeRow $item '' }
                $episodes += '</ul></details>'
            }
            $episodes += '</div></section>'
        }
        $episodes += '</div></section>'
    }

    if ($Movies) { $body += & $openArea 'movies' 'Movies' }
    # On a wide screen what to download now stands beside the coming rounds.
    if ($movieItems.Count) { $body += '<div class="board"><div class="now">' }

    if ($movieItems.Count) {
        $size = if ($Round) { [int]$Round.Size } else { 5 }
        $landed = @(if ($Round) { $Round.Landed | Where-Object { $_ } })
        $number = if ($Round) { [int]$Round.Number } else { 1 }
        $open = [math]::Max(1, $size - $landed.Count)
        # An unreleased movie cannot be downloaded, so it waits outside the current round.
        $now = @($movieItems | Where-Object { Get-PlaylistProp $_ 'Released' $true } | Select-Object -First $open)
        $body += "<section class=`"round`" aria-labelledby=`"round`"><div class=`"head`"><h2 id=`"round`">Round $number</h2><p>$($landed.Count) of $size in Plex</p>"
        $body += "<div class=`"meter`" aria-hidden=`"true`">$(-join @(1..$size | ForEach-Object { if ($_ -le $landed.Count) { '<i class="on"></i>' } else { '<i></i>' } }))</div></div>"
        # The user starts a round of movies only with enough space free across all drives
        # together. Episodes have no such rule. A started round is never told to wait.
        $known = @($Drives | Where-Object { $_ -and $_.Total })
        if ($known.Count) {
            $freeGB = [math]::Floor(($known | Measure-Object -Property Free -Sum).Sum / 1GB)
            $light = if ($freeGB -ge $MovieStartGB) { 'go' } elseif ($landed.Count) { 'busy' } else { 'stop' }
            $say = @{ go = 'Go: start downloading this round'; busy = 'Round under way: finish it, then free up space'; stop = "Wait: free up $($MovieStartGB - $freeGB) GB first" }[$light]
            $signal = "<div class=`"light`" data-light=`"$light`"><span class=`"lamps`" aria-hidden=`"true`"><i></i><i></i><i></i></span><div><strong>$say</strong><span>$freeGB GB free across all drives. Movies start at $MovieStartGB GB.</span></div></div>"
        }
        $body += "<ol class=`"cards`" data-open=`"$open`" data-size=`"$size`">"
        foreach ($movie in $landed) {
            $body += "<li class=`"card landed`"><div class=`"art`">$(& $poster $movie.Poster $movie.Title 'w342')</div><h3>$(& $encode $movie.Title)</h3><p class=`"facts`">In Plex</p></li>"
        }
        foreach ($movie in $now) {
            $fresh = ''
            if ($movie.Matched) {
                $age = [int]((Get-Date).Date - [datetime]$movie.ReleaseDate).TotalDays
                if ($age -lt 45) { $fresh = "<span class=`"fresh`">Out $age days</span>" }
            }
            $body += "<li class=`"card`" data-note=`"$(& $encode (Get-PlaylistProp $movie 'Note' ''))`"><div class=`"art`">$(& $poster (Get-PlaylistProp $movie 'Poster' '') $movie.Title 'w342')$fresh</div><h3 class=`"title`">$(& $encode $movie.Title)</h3>$(& $original $movie)<p class=`"facts`">$(& $encode (& $movieFacts $movie))</p>$(& $scores (Get-PlaylistProp $movie 'Rating') $movie.Title)"
            $body += "<div class=`"acts`">$(& $searchLink (Get-PlaylistSearchUrl -Template $SearchUrl -Show $movie.Query) $movie.Title 'go')</div></li>"
        }
        $body += '</ol></section>'
        $movieWord = if ($movieItems.Count -eq 1) { 'movie' } else { 'movies' }
        $waiting = if ($Movies.Unreleased) { " ($($Movies.Unreleased) not out yet)" } else { '' }
        $summary += "$($movieItems.Count) $movieWord$waiting"
    }

    if ($Movies) {
        $body += '<section id="edit" data-synced="' + (& $encode $SyncedChange) + '"><div class="head"><h2>Add a movie</h2><p id="told" role="status"></p><form id="adder"><input id="add" placeholder="Title and year" aria-label="Title and year of the movie to add" autocomplete="off"><button class="drop" value="top">Add first</button><button class="drop" value="end">Add last</button></form></div><p id="unsaved" hidden><span></span> <button type="button" class="drop">Choose file</button></p><ul id="pending" class="rows"></ul></section>'
    }

    if ($movieItems.Count) {
        $body += Get-PlaylistMovieGlance -Movies $movieItems -Encode $encode -AverageSize $(if ($Storage -and $Storage.MovieCount) { $Storage.MovieSize / $Storage.MovieCount } else { 0 })
        $later = @($movieItems | Where-Object { $_ -notin $now })
        $body += '</div>'
        if ($later.Count) {
            $body += '<section id="later"><div class="head"><h2>Coming rounds</h2><p>In the order of your note</p><input id="find" type="search" placeholder="Find a movie" aria-label="Find a movie"></div><div class="rounds">'
            for ($i = 0; $i -lt $later.Count; $i += $size) {
                $number++
                $state = if ($i -eq 0) { ' open' } else { '' }
                $slice = @($later | Select-Object -Skip $i -First $size)
                $names = @($slice | ForEach-Object Title) -join ', '
                $body += "<details$state><summary><strong>Round $number</strong><span class=`"names`">$(& $encode $names)</span></summary><ol class=`"rows`">"
                foreach ($movie in $slice) {
                    $link = if (Get-PlaylistProp $movie 'Released' $true) { & $searchLink (Get-PlaylistSearchUrl -Template $SearchUrl -Show $movie.Query) $movie.Title 'go' } else { '<span class="soon">Not out yet</span>' }
                    $body += "<li data-note=`"$(& $encode (Get-PlaylistProp $movie 'Note' ''))`"><div class=`"thumb`">$(& $poster (Get-PlaylistProp $movie 'Poster' '') $movie.Title 'w92')</div><div class=`"what`"><span class=`"title`">$(& $encode $movie.Title)</span>$(& $original $movie)<span class=`"facts`">$(& $encode (& $movieFacts $movie))</span></div>$(& $scores (Get-PlaylistProp $movie 'Rating') $movie.Title)$link</li>"
                }
                $body += '</ol></details>'
            }
            $body += '<p id="none" class="date" hidden>No movie in your list matches.</p></div></section>'
        }
        $body += '</div>'
    }
    if ($Movies) { $body += & $closeArea 'movies' }
    $needsShows = $Cycle -and $Cycle.Needed -gt 0
    $hasSeries = $episodes.Count -or $needsShows -or ($Shows -and ($candidates.Count -or $Shows.Unmatched.Count))
    if ($hasSeries) { $body += @(& $openArea 'series' 'Shows') + $episodes }
    if ($needsShows) { $body += Get-PlaylistCycleSection -Cycle $Cycle -Items $candidates -Encode $encode -Poster $poster -Scores $scores }
    if ($Shows -and ($candidates.Count -or $Shows.Unmatched.Count)) {
        $body += Get-PlaylistShowsSection -Wanted $Shows -SearchUrl $SearchUrl -Encode $encode -Poster $poster -Scores $scores
    }
    if ($hasSeries) { $body += & $closeArea 'series' }
    if ($StarWars) { $body += (& $openArea 'starwars' 'Star Wars') + (Get-PlaylistStarWarsSection -Saga $StarWars -SearchUrl $SearchUrl -Encode $encode -Poster $poster -Scores $scores) + (& $closeArea 'starwars') }
    # In the order of the page.
    $jumps = @(
        if ($Review -or $MovieReview) { , @('review', '#area-review', 'Daily review') }
        if ($Movies) { , @('movies', '#area-movies', 'Movies') }
        if ($hasSeries) { , @('series', '#area-series', 'Shows') }
        if ($StarWars) { , @('starwars', '#area-starwars', 'Star Wars') }
    )
    $jump = if ($jumps.Count) { '<nav aria-label="Areas of this page">' + (-join @($jumps | ForEach-Object { "<a href=`"$($_[1])`" data-area=`"$($_[0])`">$(& $icon $_[0])$($_[2])</a>" })) + '</nav>' } else { '' }
    $notes = @()
    if ($MovieNote) { $notes += $MovieNote }
    if ($summary.Count) { $summary[0] = 'To download: ' + $summary[0] } else { $summary = @('Nothing to download'); $body += '<p class="empty">Everything released is in your library or already watched.</p>' }

    # Space decides what can be downloaded, so it comes before everything else.
    $top = if ($signal -or @($Drives | Where-Object { $_ }).Count) { (& $openArea 'storage' 'Storage') + (Get-PlaylistStorageSection -Storage $Storage -Drives $Drives -Signal $signal -StartGB $MovieStartGB -Encode $encode -Poster $poster) + '</div>' } else { '' }
    $down = { param($Next) if ($Next) { "<a class=`"down`" href=`"$($Next[1])`" title=`"Go to $($Next[2])`" aria-label=`"Go to $($Next[2])`"><svg viewBox=`"0 0 24 24`" aria-hidden=`"true`"><path d=`"M12 4v15M5 12.5l7 7 7-7`"/></svg></a>" } }
    $areas = $body -join "`n"
    for ($i = 0; $i -lt $jumps.Count; $i++) { $areas = $areas.Replace("<!--after $($jumps[$i][0])-->", [string](& $down $(if ($i + 1 -lt $jumps.Count) { $jumps[$i + 1] }))) }
    $firstDown = if ($jumps.Count) { & $down $jumps[0] } else { '' }
    $style = @'
/* The colors of Plex's own web app, app.plex.tv, which is always dark. */
:root { color-scheme: dark; --bg: #1f1f1f; --card: #282828; --line: #ffffff2e; --text: #eee; --muted: #ffffff99; --accent: #e5a00d; --fill: #e5a00d; --focus: #f3b125; --on: #1c1c1c; --art: #282a2d; --control: #ffffff1a; --control-hover: #ffffff2e; --good: #4db288; --bad: #f93706; --info: #8af; }
* { box-sizing: border-box; }
body { margin: 0; background: linear-gradient(160deg, #1c1c1c, #272727) fixed var(--bg); color: var(--text); font: 16px/1.5 "Segoe UI Variable Text", "Segoe UI", system-ui, sans-serif; }
main { max-width: 1120px; margin: 0 auto; padding: 32px 20px 48px; }
h1, h2, summary strong { font-family: Bahnschrift, "Segoe UI", system-ui, sans-serif; font-weight: 600; line-height: 1.15; }
h1 { margin: 0; font-size: 40px; }
h2 { margin: 0; font-size: 26px; }
h3 { margin: 10px 0 0; font-size: 16px; line-height: 1.3; }
ul, ol { list-style: none; margin: 0; padding: 0; }
header { display: grid; justify-items: center; gap: 8px; margin: 48px 0; text-align: center; }
header a:not(nav a) { color: var(--accent); }
header p, .head p, .date, .facts, footer { margin: 0; color: var(--muted); }
.top { display: flex; flex-direction: column; align-items: center; gap: 20px; }
.drives { display: flex; flex-wrap: wrap; justify-content: center; gap: 12px 24px; font-size: 14px; }
.drives i { display: block; width: 104px; height: 8px; margin-top: 4px; border-radius: 4px; background: var(--line); overflow: hidden; }
.drives u { display: block; height: 100%; border-radius: 4px; background: var(--good); }
.drives .date { font-size: 12px; }
[data-level=filling] u { background: var(--fill); }
[data-level=full] u { background: #c72c05; }
.head { display: flex; flex-wrap: wrap; align-items: center; gap: 4px 16px; margin: 32px 0 16px; }
.head h2 { font-size: 21px; }
.area { margin-bottom: 32px; padding: 0 24px 24px; background: #0000004d; border: 1px solid #ffffff0d; border-radius: 16px; scroll-margin-top: 16px; }
.area-name svg, nav svg { color: var(--accent); }
.area-name { display: flex; align-items: center; gap: 14px; margin: 0 -24px 24px; padding: 12px 24px; background: #00000099; border-radius: 15px 15px 0 0; }
.area-name h2 { flex: 1; font-size: 30px; }
/* The whole bar folds its area, not only the name. */
.area-name { position: relative; }
.fold { display: flex; align-items: center; justify-content: space-between; gap: 14px; width: 100%; padding: 0; border: 0; font: inherit; text-align: left; cursor: pointer; }
.fold::after { content: ""; position: absolute; inset: 0; }
.area-name:hover .fold { color: var(--accent); }
.folded .fold svg { transform: rotate(-90deg); }
.area.folded > :not(.area-name) { display: none !important; }
.area.folded > .area-name { margin-bottom: 0; border-radius: 15px; }
.first .area.folded, main > .area.folded { flex: none; min-height: 0; padding-bottom: 0; }
.first:has(> .folded) { min-height: 0; }
/* The review needs its script; without it there is nothing to show. */
.area:has(> .review-box):not(:has(> .review-box:not([hidden]))) { display: none; }
.area svg, nav svg { flex: none; width: 24px; height: 24px; fill: none; stroke: currentColor; stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }
.area-name + section > .head, .area-name + .board .round > .head, .area-name + .board #later > .head { margin-top: 0; }
nav { display: flex; flex-wrap: wrap; justify-content: center; gap: 10px; margin-top: 12px; }
nav a { display: inline-flex; align-items: center; gap: 8px; padding: 8px 16px; background: var(--control); border-radius: 24px; color: var(--text); text-decoration: none; }
nav a:hover { background: var(--control-hover); }
nav svg { width: 18px; height: 18px; }
#shows, #cycle { scroll-margin-top: 16px; }
.to-show { display: inline-block; margin-top: 8px; color: var(--accent); }
.meter { display: flex; gap: 4px; margin-left: auto; }
.meter i { width: 36px; height: 8px; border-radius: 4px; background: var(--line); }
.meter .on { background: var(--fill); }
.light { display: flex; align-items: center; gap: 20px; }
.light strong { display: block; font-size: 22px; line-height: 1.3; }
.light div span { color: var(--muted); font-size: 14px; }
.lamps { display: flex; gap: 6px; flex: none; padding: 9px; border-radius: 24px; background: #000; }
.lamps i { width: 30px; height: 30px; border-radius: 50%; background: #3f4245; }
[data-light=stop] .lamps i:nth-child(1) { background: var(--bad); box-shadow: 0 0 10px var(--bad); }
[data-light=busy] .lamps i:nth-child(2) { background: var(--fill); box-shadow: 0 0 10px var(--fill); }
[data-light=go] .lamps i:nth-child(3) { background: var(--good); box-shadow: 0 0 10px var(--good); }
.cards { display: grid; grid-template-columns: repeat(5, minmax(0, 1fr)); gap: 20px; }
.card { display: flex; flex-direction: column; min-width: 0; }
.art { position: relative; aspect-ratio: 2 / 3; border-radius: 8px; overflow: hidden; background: var(--art); }
.art img, .thumb img { width: 100%; height: 100%; object-fit: cover; display: block; }
.noposter { display: grid; place-items: center; height: 100%; color: var(--muted); font: 600 32px Bahnschrift, sans-serif; }
.thumb .noposter { font-size: 16px; }
.fresh { position: absolute; left: 8px; bottom: 8px; padding: 2px 8px; border-radius: 4px; background: #000c; color: #fff; font-size: 13px; }
.facts { font-size: 14px; }
.acts { display: flex; flex-wrap: wrap; gap: 8px; margin-top: auto; padding-top: 10px; }
.acts > *, .rows .go { min-height: 36px; padding: 6px 12px; border-radius: 6px; font: inherit; font-size: 14px; text-decoration: none; cursor: pointer; }
.acts .go { background: var(--fill); color: var(--on); font-weight: 600; }
.acts .go:hover { background: var(--focus); }
.landed .art img { opacity: .45; }
.landed .art::after { content: "\2713"; position: absolute; inset: 0; margin: auto; width: 56px; height: 56px; border-radius: 50%; background: var(--fill); color: var(--on); font: 700 30px/56px "Segoe UI", sans-serif; text-align: center; }
/* Wide enough for an episode with its date, score and search on one line. */
.shows { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(100%, 420px), 1fr)); gap: 16px; }
.show { display: grid; grid-template-columns: 72px minmax(0, 1fr); gap: 16px; padding: 16px; background: var(--card); border: 1px solid var(--line); border-radius: 8px; }
.show h2 { font-size: 19px; margin-bottom: 4px; }
.show .thumb { height: 108px; border-radius: 4px; overflow: hidden; background: var(--art); }
.show li > * { display: flex; flex-wrap: wrap; gap: 0 12px; padding: 6px 0; color: inherit; text-decoration: none; }
.show .go { margin-left: auto; color: var(--accent); text-decoration: underline; }
/* However many seasons there are, the card keeps its height and the list scrolls by itself. */
.shows { align-items: start; }
.seasons { grid-column: 1 / -1; max-height: 330px; overflow-y: auto; padding-right: 8px; scrollbar-width: thin; }
.seasons summary { gap: 12px; padding: 9px 4px; }
.seasons summary strong { min-width: 0; font-size: 16px; }
.seasons summary::before { content: ""; flex: none; align-self: center; width: 7px; height: 7px; border: solid var(--muted); border-width: 0 2px 2px 0; transform: rotate(-45deg); }
.seasons [open] > summary::before { transform: rotate(45deg); }
.seasons ul { padding: 0 4px 8px 23px; }
#unsaved { position: fixed; z-index: 1; left: 50%; bottom: 16px; width: min(1080px, 100% - 40px); margin: 0; transform: translateX(-50%); background: var(--card); display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 12px 16px; border: 1px solid var(--fill); border-radius: 8px; overflow-wrap: anywhere; }
#unsaved .drop { flex: none; }
#adder { display: flex; flex-wrap: wrap; gap: 8px; margin-left: auto; }
#find { margin-left: auto; }
#find, #add { width: 240px; max-width: 100%; padding: 8px 12px; border: 1px solid var(--line); border-radius: 6px; background: var(--card); color: var(--text); font: inherit; }
details { border-top: 1px solid var(--line); }
summary { display: flex; gap: 16px; align-items: baseline; padding: 14px 4px; cursor: pointer; }
summary strong { flex: none; min-width: 88px; font-size: 18px; }
summary:hover strong { color: var(--accent); }
.names { min-width: 0; overflow: hidden; color: var(--muted); font-size: 14px; text-overflow: ellipsis; white-space: nowrap; }
details[open] .names { visibility: hidden; }
.rows { padding-bottom: 12px; }
.rows li { display: grid; grid-template-columns: 40px minmax(0, 1fr) auto auto auto; gap: 14px; align-items: center; padding: 6px 4px; }
.rows li > .go, .rows li > .soon { grid-column: 4; }
.rows li > .drop { grid-column: 5; }
.rows .thumb { height: 60px; border-radius: 4px; overflow: hidden; background: var(--art); }
.what > span { display: block; }
.original { display: block; font-size: 14px; }
.scores { display: inline-flex; gap: 12px; font-size: 14px; font-weight: 600; font-variant-numeric: tabular-nums; }
/* Sized by the card, so the three scores share one line whatever font the computer has. */
.card { container-type: inline-size; }
.card .scores { flex-wrap: wrap; gap: 4px .7em; margin-top: 6px; font-size: clamp(10px, 6.4cqi, 15px); }
.card .scores i { margin-right: .3em; padding: 1px .3em; font-size: .75em; }
.card .scores img { width: 1.2em; height: 1.2em; margin-right: .25em; }
.scores i { margin-right: 5px; padding: 1px 5px; border-radius: 3px; font-size: 11px; font-style: normal; font-weight: 700; }
.imdb { background: #f5c518; color: #000; }
.scores a, .scores span { display: inline-flex; align-items: center; color: inherit; text-decoration: none; }
.scores img { width: 18px; height: 18px; margin-right: 4px; }
.what .title { font-weight: 600; }
.rows .go { color: var(--accent); border: 1px solid var(--line); }
.changes a { color: var(--accent); }
.changes { margin-bottom: 16px; padding: 12px 16px; background: var(--card); border: 1px solid var(--fill); border-radius: 8px; }
.changes h3 { margin: 0 0 4px; }
.changes .date, .news .date { margin-left: 8px; font-size: 13px; }
.tools { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 12px; margin-bottom: 16px; }
.tools div { display: flex; flex-wrap: wrap; gap: 8px; }
.tools [aria-pressed=true] { background: var(--fill); border-color: var(--fill); color: var(--on); font-weight: 600; }
.tools select { padding: 7px 10px; border: 1px solid var(--line); border-radius: 6px; background: var(--card); color: var(--text); font: inherit; font-size: 14px; }
.cands { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(100%, 520px), 1fr)); gap: 24px; }
/* The text lies on the show's own poster, out of focus. */
.cand { --text: #fff; --muted: #fffc; position: relative; isolation: isolate; overflow: hidden; display: grid; grid-template-columns: 168px minmax(0, 1fr); gap: 28px; padding: 24px; background: #1c1c1c; color: var(--text); border-radius: 16px; scroll-margin-top: 16px; }
.cand::before { content: ""; position: absolute; z-index: -2; inset: -48px; background: var(--poster) center / cover; filter: blur(30px) saturate(1.5); }
.cand::after { content: ""; position: absolute; z-index: -1; inset: 0; background: linear-gradient(100deg, rgb(0 0 0 / .5), rgb(0 0 0 / .75) 40%); }
.cand:target { outline: 3px solid var(--fill); }
.cand .thumb { aspect-ratio: 2 / 3; align-self: start; border-radius: 10px; overflow: hidden; background: rgb(255 255 255 / .1); box-shadow: 0 12px 32px rgb(0 0 0 / .5); }
.cand .what { display: flex; flex-direction: column; }
.cand h3 { margin: 0 0 4px; font: 600 25px/1.2 Bahnschrift, "Segoe UI", system-ui, sans-serif; text-wrap: balance; }
.cand p { margin: 0; }
.line { display: flex; flex-wrap: wrap; align-items: center; gap: 8px 20px; margin-top: 14px; }
.cand .scores { font-size: 16px; }
.phase { padding: 3px 12px; border-radius: 20px; background: rgb(0 0 0 / .4); font-size: 14px; }
.phase::before { content: ""; display: inline-block; width: 9px; height: 9px; margin-right: 8px; border-radius: 50%; background: var(--muted); }
.phase[data-phase=finished]::before { background: var(--good); }
.phase[data-phase=coming]::before, .phase[data-phase=airing]::before, .phase[data-phase=soon]::before { background: var(--info); }
.phase[data-phase=canceled]::before { background: var(--bad); border-radius: 2px; }
.next { margin-top: 18px; }
.next strong { margin-right: 10px; font-size: 18px; color: var(--accent); }
.next i { display: block; height: 4px; margin: 8px 0 6px; border-radius: 2px; background: rgb(255 255 255 / .22); overflow: hidden; }
.next u { display: block; height: 100%; border-radius: 2px; background: var(--fill); }
.plot { display: -webkit-box; -webkit-line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }
.cand .plot, .cand .news { margin-top: 16px; font-size: 15px; }
.news p + p, .news details p { margin-top: 8px; }
.news details { border: 0; margin-top: 6px; }
.news summary { display: list-item; padding: 2px 0; color: var(--muted); font-size: 14px; }
.news summary:hover { color: var(--text); }
.headline { color: inherit; text-decoration: none; }
.headline:hover { text-decoration: underline; }
.news .date { display: inline-block; margin-left: 0; }
.cand .acts { padding-top: 20px; gap: 10px; }
.cand .go { padding: 6px 18px; border-radius: 20px; background: rgb(255 255 255 / .14); color: var(--text); font-weight: 600; }
.cand .go:hover { background: rgb(255 255 255 / .26); }
.cand .drop { margin-left: auto; padding: 6px 14px; border-color: transparent; border-radius: 20px; background: none; color: var(--muted); }
.cand .drop:hover { background: rgb(255 255 255 / .14); color: var(--text); }
#shows-pending:not(:empty) { margin-bottom: 20px; }
.cand .main { background: var(--fill); color: var(--on); }
.cand .main:hover { background: var(--focus); }
.more { margin-top: 16px; }
.soon { color: var(--muted); font-size: 14px; }
.rows .go:hover { border-color: var(--fill); }
button { border: 1px solid var(--line); background: none; color: inherit; }
.drop { min-height: 36px; padding: 6px 12px; border-radius: 6px; color: var(--muted); font: inherit; font-size: 14px; cursor: pointer; }
.drop:hover { border-color: var(--fill); color: var(--text); }
button:focus-visible, a:focus-visible, summary:focus-visible, input:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
[hidden], .gone { display: none !important; }
.empty { margin-top: 40px; font-size: 18px; }
footer { margin-top: 40px; font-size: 14px; }
footer p { margin: 0 0 4px; }
@media (min-width: 1200px) {
  body { font-size: 17px; }
  main { max-width: 3000px; padding: 32px 48px 48px; }
  .board { display: grid; grid-template-columns: minmax(0, 11fr) minmax(0, 10fr); gap: 48px; min-height: 640px; }
  .board > .now:last-child { grid-column: 1 / -1; max-width: 1400px; }
  /* As tall as the left side, however many rounds there are: the list scrolls by itself. */
  #later { contain: size; display: flex; flex-direction: column; }
  .rounds { flex: 1; min-height: 0; overflow-y: auto; padding-right: 12px; scrollbar-width: thin; }
  .area { padding: 0 32px 32px; }
  .area-name { margin: 0 -32px 28px; padding: 14px 32px; }
  h1 { font-size: 48px; }
  .light strong { font-size: 26px; }
  .drives { font-size: 16px; gap: 12px 32px; }
  .drives i { width: 168px; height: 12px; border-radius: 6px; }
  /* A show with many episodes takes the whole row: its seasons stand beside the poster, their episodes in columns. */
  .show:has(> .seasons) { grid-column: 1 / -1; grid-template-columns: 72px minmax(0, 260px) minmax(0, 1fr); gap: 16px 24px; }
  .show > .seasons { grid-column: 3; max-height: 500px; }
  .seasons ul { display: grid; grid-template-columns: repeat(auto-fill, minmax(340px, 1fr)); gap: 0 40px; }
  .cands { grid-template-columns: repeat(auto-fill, minmax(640px, 1fr)); gap: 28px; }
  .cand { grid-template-columns: 216px minmax(0, 1fr); gap: 32px; padding: 28px; }
  .cand h3 { font-size: 28px; }
  .facts, .scores { font-size: 15px; }
  .cand .plot { font-size: 16px; }
}
/* Large screens without scaling, and 4K above all: everything would be tiny. --screen follows the same steps. */
@media (min-width: 2000px) { main { zoom: 1.15; } }
@media (min-width: 2300px) { main { zoom: 1.3; } }
@media (min-width: 3000px) { main { zoom: 1.4; } }
@media (max-width: 860px) { .cards { grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); } #find { margin-left: 0; width: 100%; } }
@media (max-width: 620px) { main { padding: 16px 10px 32px; } .area { padding: 0 14px 16px; } .area-name { margin: 0 -14px 18px; padding: 10px 14px; } #adder { flex-wrap: wrap; margin-left: 0; } #later .rows li { display: flex; flex-wrap: wrap; } #later .thumb { width: 40px; } #later .what { flex: 1 1 calc(100% - 60px); } }
'@ + $script:PlaylistReviewStyle + $script:PlaylistStarWarsStyle + $script:PlaylistStorageStyle
    $code = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'playlist-review.js'), [Text.Encoding]::UTF8) + [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'playlist-starwars.js'), [Text.Encoding]::UTF8) + @'
(() => {
  // Without a connection a poster falls back to the first letter of its title.
  for (const image of document.images) {
    const swap = () => {
      const box = image.closest('.card, .show, .cand, .rows li, .up li'), letter = document.createElement('span');
      letter.className = 'noposter';
      letter.textContent = (box.querySelector('h3, h2, .title').textContent || '?')[0];
      image.replaceWith(letter);
    };
    image.onerror = swap;
    if (image.complete && image.currentSrc && !image.naturalWidth) swap();
  }
  // Filter and order of the shows to consider, remembered while this tab is open.
  const order = document.getElementById('order');
  if (order) {
    const list = document.querySelector('.cands'), cands = [...list.children], chips = [...document.querySelectorAll('[data-show]')];
    const name = c => c.querySelector('.title').textContent, number = v => +v || Infinity;
    const by = {
      score: (a, b) => b.dataset.score - a.dataset.score,
      hours: (a, b) => number(a.dataset.hours) === number(b.dataset.hours) ? 0 : number(a.dataset.hours) - number(b.dataset.hours),
      news: (a, b) => b.dataset.news.localeCompare(a.dataset.news),
      name: () => 0
    };
    const arrange = (show, sort) => {
      if (!chips.some(c => c.dataset.show === show)) show = 'all';
      if (!by[sort]) sort = 'score';
      order.value = sort;
      for (const chip of chips) chip.setAttribute('aria-pressed', chip.dataset.show === show);
      for (const cand of cands) cand.hidden = show === 'started' ? cand.dataset.started !== '1' : show !== 'all' && cand.dataset.group !== show;
      list.append(...cands.sort((a, b) => by[sort](a, b) || name(a).localeCompare(name(b))));
      list.scrollTop = 0;
      sessionStorage.setItem('plex-balancer-shows', JSON.stringify([show, sort]));
    };
    const shown = () => chips.find(c => c.getAttribute('aria-pressed') === 'true').dataset.show;
    for (const chip of chips) chip.onclick = () => arrange(chip.dataset.show, order.value);
    order.onchange = () => arrange(shown(), order.value);
    // A link to a show must also work while a filter hides it.
    for (const jump of document.querySelectorAll('.changes a, .to-show')) jump.addEventListener('click', () => arrange('all', order.value));
    let last = [];
    try { last = JSON.parse(sessionStorage.getItem('plex-balancer-shows')) || []; } catch { }
    arrange(...last);
  }
  // Seasons opened in the episode list stay open when the page reloads itself.
  const seasons = [...document.querySelectorAll('.seasons details')], seasonKey = s => s.getAttribute('name') + '|' + s.dataset.season;
  let openSeasons = [];
  try { openSeasons = JSON.parse(sessionStorage.getItem('plex-balancer-seasons')) || []; } catch { }
  for (const season of seasons) {
    season.open = openSeasons.includes(seasonKey(season));
    season.addEventListener('toggle', () => sessionStorage.setItem('plex-balancer-seasons', JSON.stringify(seasons.filter(s => s.open).map(seasonKey))));
  }
  const find = document.getElementById('find');
  if (find) {
    const plain = s => s.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
    const groups = [...document.querySelectorAll('#later details')], opened = groups.map(g => g.open);
    find.oninput = () => {
      const words = plain(find.value.trim());
      let hits = 0;
      groups.forEach((group, i) => {
        let any = false;
        for (const row of group.querySelectorAll('li')) {
          row.hidden = !!words && !plain(row.querySelector('.what').textContent + ' ' + row.dataset.note).includes(words);
          if (!row.hidden) { any = true; hits++; }
        }
        group.hidden = !any;
        group.open = words ? any : opened[i];
      });
      document.getElementById('none').hidden = hits > 0;
    };
  }
  const add = document.getElementById('add');
  // Follow every new version of the page, but never reload while a search is typed or shows are reviewed.
  const reload = () => { if (!plexReview.busy() && !(find && find.value) && !(add && add.value)) location.reload(); };
  if (location.protocol.startsWith('http')) {
    const check = async () => {
      if (document.hidden) return;
      try {
        const latest = Date.parse((await fetch(location.pathname, { method: 'HEAD', cache: 'no-store' })).headers.get('Last-Modified'));
        if (latest > Date.parse(document.lastModified)) reload();
      } catch { }
    };
    setInterval(check, 20000);
    // A tab or a device that slept looks at once.
    document.addEventListener('visibilitychange', check);
    addEventListener('pageshow', check);
  } else setInterval(reload, 300000);

  // A page cannot write to Keep, so changes wait in playlist-data/page-changes.json until
  // keep_sync.py applies them on the next hourly run. The browser needs that file chosen once.
  if (!add) return;
  const edit = document.getElementById('edit'), told = document.getElementById('told'), pending = document.getElementById('pending');
  const films = [...document.querySelectorAll('[data-note]')].filter(f => f.dataset.note);
  const wanted = [...document.querySelectorAll('[data-listed]')];
  const read = () => { try { return JSON.parse(localStorage.getItem('plex-balancer-changes')) || []; } catch { return []; } };
  const make = (tag, className, text) => Object.assign(document.createElement(tag), { className, textContent: text });
  const store = work => new Promise((done, failed) => {
    const open = indexedDB.open('plex-balancer', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('files');
    open.onerror = () => failed(open.error);
    open.onsuccess = () => {
      const asked = work(open.result.transaction('files', 'readwrite').objectStore('files'));
      asked.onsuccess = () => done(asked.result);
      asked.onerror = () => failed(asked.error);
    };
  });
  const path = decodeURIComponent(location.pathname).replace(/^\//, '').replace(/[^/]*$/, 'playlist-data/page-changes.json').replaceAll('/', '\\');
  const mine = async file => { try { return JSON.parse(await (await file.getFile()).text()).app === 'plex-balancer'; } catch { return false; } };
  const KINDS = ['changes', 'shows', 'movies', 'starwars'];
  // Opened from the network, the page saves through page_server.py instead of the browser's file access.
  const online = location.protocol.startsWith('http');
  const remote = () => {
    const url = 'playlist-data/page-changes.json';
    let version = '', ahead = 0;
    return {
      // The server's clock, so that devices with a wrong one still agree on the order.
      now: () => Date.now() + ahead,
      queryPermission: async () => 'granted',
      requestPermission: async () => 'granted',
      getFile: async () => {
        const answer = await fetch(url, { cache: 'no-store' });
        if (!answer.ok) throw answer;
        version = answer.headers.get('ETag');
        ahead = +answer.headers.get('X-Now') - Date.now();
        return answer;
      },
      send: async text => {
        const answer = await fetch(url, { method: 'POST', headers: { 'Content-Type': 'application/json', 'If-Match': version }, body: text });
        if (!answer.ok) throw answer;
      }
    };
  };
  let file = online ? remote() : undefined, queue = Promise.resolve();
  const unsaved = document.getElementById('unsaved'), why = unsaved.querySelector('span'), saveNow = unsaved.querySelector('button');
  // It must stay visible while the Movies area is folded.
  document.querySelector('main').append(unsaved);
  const stores = {
    changes: { read, cutoff: edit.dataset.synced, write: list => { localStorage.setItem('plex-balancer-changes', JSON.stringify(list)); show(); } },
    shows: plexReview.shows, movies: plexReview.movies, starwars: plexStarWars.read && plexStarWars
  };
  const key = e => [e.at, e.id || e.text, e.action].join(' '), same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  // What changed here since base, applied to theirs. Of several answers about one title the last one counts.
  const merge = (base, mine, theirs) => {
    const before = new Set(base), here = new Set(mine.map(key)), all = new Map();
    const kept = [...theirs.filter(e => !before.has(key(e)) || here.has(key(e))), ...mine.filter(e => !before.has(key(e)))];
    for (const e of kept.sort((a, b) => a.at < b.at ? -1 : a.at > b.at ? 1 : 0)) all.set(e.id || key(e), e);
    return [...all.values()];
  };
  const writeFile = async text => {
    if (online) return file.send(text);
    const out = await file.createWritable();
    await out.write(text);
    await out.close();
  };
  const exchange = async () => {
    const text = await (await file.getFile()).text();
    let old = {}, base = {};
    try { old = JSON.parse(text) || {}; } catch { }
    try { base = JSON.parse(localStorage.getItem('plex-balancer-base')) || {}; } catch { }
    const next = { app: 'plex-balancer' }, sent = {};
    for (const kind of KINDS) {
      const store = stores[kind], theirs = old[kind] || [];
      if (!store) { next[kind] = theirs; continue; }
      const fresh = theirs.filter(e => e.at > store.cutoff), known = new Set([...base[kind] || [], ...fresh.map(key)]);
      // New answers get their time here, so one that waited unsaved is not skipped.
      let at = Math.max(online ? file.now() : Date.now(), ...[store.cutoff, ...fresh.map(e => e.at)].map(t => (Date.parse(t) || 0) + 1));
      const mine = store.read().map(e => known.has(key(e)) ? e : { ...e, at: new Date(at++).toISOString() });
      if (!same(mine, store.read())) store.write(mine);
      sent[kind] = mine.map(key);
      next[kind] = merge(base[kind] || [], mine, fresh);
    }
    if (KINDS.some(kind => !same(next[kind], old[kind] || []))) await writeFile(JSON.stringify(next, null, 2) + '\n');
    for (const kind of KINDS) {
      if (!stores[kind]) continue;
      // Something may have been pressed meanwhile; the next save sends it.
      const list = merge(sent[kind], stores[kind].read(), next[kind]);
      if (!same(list, stores[kind].read())) stores[kind].write(list);
      base[kind] = next[kind].map(key);
    }
    localStorage.setItem('plex-balancer-base', JSON.stringify(base));
  };
  const save = async () => {
    try {
      if (!file || await file.requestPermission({ mode: 'readwrite' }) !== 'granted') throw 0;
      for (let tries = 1; ; tries++) {
        try { await exchange(); break; }
        // 412: another device saved in between, so merge with what it wrote.
        catch (error) { if (!online || error.status !== 412 || tries >= 5) throw error; }
      }
      unsaved.hidden = true;
    }
    catch {
      if (online) {
        why.textContent = 'Not saved yet: the computer with the library did not accept it. It may be off.';
        saveNow.hidden = false;
        saveNow.textContent = 'Try again';
        unsaved.hidden = false;
        return;
      }
      const can = !!window.showOpenFilePicker;
      why.textContent = !can ? 'Not saved: this needs Chrome or Edge.'
        : file ? 'Not saved: the browser needs your permission to write page-changes.json.'
        : 'Not saved yet. Choose this file once, so the page can write to it: ' + path;
      saveNow.hidden = !can;
      saveNow.textContent = file ? 'Save' : 'Choose file';
      unsaved.hidden = false;
    }
  };
  saveNow.onclick = async () => {
    if (!file) {
      try {
        const [chosen] = await showOpenFilePicker({ id: 'changes', types: [{ description: 'page-changes.json', accept: { 'application/json': ['.json'] } }] });
        if (!await mine(chosen)) { why.textContent = 'That is another file. Choose ' + path; return; }
        file = chosen;
        await store(files => files.put(file, 'changes')).catch(() => {});
      }
      catch { return; }
    }
    await (queue = queue.then(save));
  };
  const change = list => {
    localStorage.setItem('plex-balancer-changes', JSON.stringify(list));
    show();
    queue = queue.then(save);
  };
  const button = (label, name, action) => {
    const node = make('button', 'drop', label);
    node.type = 'button';
    node.setAttribute('aria-label', label + ': ' + name);
    node.onclick = action;
    return node;
  };
  // Rounds always hold five: when a movie goes, the next ones move up at once.
  const cards = document.querySelector('.cards'), rounds = [...document.querySelectorAll('#later details')];
  const current = films.filter(f => f.matches('.card')), rows = films.filter(f => !f.matches('.card')), promoted = new Map();
  const asCard = row => {
    if (promoted.has(row)) return promoted.get(row);
    const card = make('li', 'card', ''), art = make('div', 'art', ''), acts = make('div', 'acts', ''), title = make('h3', 'title', row.querySelector('.title').textContent);
    const poster = row.querySelector('.thumb').firstElementChild.cloneNode(true), search = row.querySelector('.go');
    if (poster.src) poster.src = poster.src.replace('/w92/', '/w342/');
    art.append(poster);
    card.append(art, title, ...[...row.querySelectorAll('.original, .facts, .scores')].map(n => n.cloneNode(true)));
    if (search) acts.append(search.cloneNode(true));
    acts.append(button('Remove', title.textContent, () => put({ action: 'remove', text: row.dataset.note })));
    card.append(acts);
    promoted.set(row, card);
    return card;
  };
  const refill = () => {
    if (!cards) return;
    const size = +cards.dataset.size, left = rows.filter(r => !r.classList.contains('gone'));
    let free = +cards.dataset.open - current.filter(f => !f.classList.contains('gone')).length;
    // Like the hourly run, a movie that is not out yet never takes a slot in the current round.
    const up = left.filter(r => !r.querySelector('.soon') && free-- > 0), later = left.filter(r => !up.includes(r));
    for (const card of promoted.values()) card.remove();
    cards.append(...up.map(asCard));
    rounds.forEach((round, i) => {
      const slice = later.slice(i * size, (i + 1) * size);
      round.querySelector('ol').replaceChildren(...slice);
      round.querySelector('.names').textContent = slice.map(r => r.querySelector('.title').textContent).join(', ');
      round.hidden = !slice.length;
    });
    const section = document.getElementById('later');
    if (section) section.hidden = !later.length;
    if (find && find.value) find.oninput();
  };
  const show = () => {
    const list = read(), ofShows = c => c.list === 'shows';
    const removed = of => new Set(list.filter(c => c.action === 'remove' && of(c)).map(c => c.text));
    const gone = removed(c => !ofShows(c)), goneShows = removed(ofShows);
    for (const film of films) film.classList.toggle('gone', gone.has(film.dataset.note));
    refill();
    for (const card of wanted) card.classList.toggle('gone', goneShows.has(card.dataset.listed));
    for (const jump of document.querySelectorAll('.changes a, .to-show')) {
      const card = document.getElementById(jump.hash.slice(1));
      jump.closest('li').classList.toggle('gone', !!card && card.classList.contains('gone'));
    }
    const here = [...document.querySelectorAll('.cands .cand:not(.gone)')];
    for (const chip of document.querySelectorAll('[data-show]')) {
      const kind = chip.dataset.show;
      chip.textContent = chip.textContent.replace(/\d+$/, here.filter(c => kind === 'all' || (kind === 'started' ? c.dataset.started === '1' : c.dataset.group === kind)).length);
    }
    const waiting = of => list.filter(of).map(c => {
      const row = make('li', '', ''), what = make('div', 'what', '');
      what.append(make('span', 'title', c.text), make('span', 'facts', (c.action === 'remove' ? 'Remove' : c.place === 'top' ? 'Add first' : 'Add last') + ', on the next hourly sync'));
      row.append(make('span', '', ''), what, button('Undo', c.text, () => change(read().filter(o => o.at !== c.at))));
      return row;
    });
    pending.replaceChildren(...waiting(c => !ofShows(c)));
    if (wanted.length) document.getElementById('shows-pending').replaceChildren(...waiting(ofShows));
  };
  const put = c => change([...read(), { at: new Date().toISOString(), ...c }]);
  for (const film of films) {
    (film.querySelector('.acts') || film).append(button('Remove', film.querySelector('.title').textContent, () => put({ action: 'remove', text: film.dataset.note })));
  }
  for (const card of wanted) {
    card.querySelector('.acts').append(button('Remove', card.querySelector('.title').textContent, () => put({ action: 'remove', list: 'shows', text: card.dataset.listed })));
  }
  const has = text => {
    const same = s => s.toLowerCase() === text.toLowerCase();
    return films.some(f => !f.classList.contains('gone') && (same(f.dataset.note) || same(f.querySelector('.title').textContent))) || read().some(c => c.action === 'add' && same(c.text));
  };
  document.getElementById('adder').onsubmit = event => {
    event.preventDefault();
    const text = add.value.trim().replace(/\s+/g, ' ');
    if (!text) return;
    told.textContent = has(text) ? 'Already on your list.' : '';
    if (told.textContent) return;
    put({ action: 'add', text, place: event.submitter && event.submitter.value === 'top' ? 'top' : 'end' });
    add.value = '';
  };
  // The sync applied everything up to this moment, and this page was built after it.
  localStorage.setItem('plex-balancer-changes', JSON.stringify(read().filter(c => c.at > edit.dataset.synced)));
  show();
  plexReview.start(() => { queue = queue.then(save); }, {
    add: text => { if (!has(text)) put({ action: 'add', text, place: 'end', by: 'review' }); },
    // Only what the review itself added, and only until the hourly run.
    cancel: text => { const left = read().filter(c => !(c.by === 'review' && c.text === text)); if (left.length < read().length) change(left); }
  });
  plexStarWars.start(() => { queue = queue.then(save); });
  // Bring in what another window changed, and offer again what never reached the file.
  store(files => files.get('changes')).catch(() => {}).then(async found => {
    file = file || found;
    const waiting = KINDS.some(kind => stores[kind] && stores[kind].read().length);
    if (waiting || file && await file.queryPermission({ mode: 'readwrite' }) === 'granted') queue = queue.then(save);
  });
})();
// The bar of an area folds it. This browser remembers which ones are folded.
(() => {
  const KEY = 'plex-balancer-folded', areas = [...document.querySelectorAll('.area')];
  const fold = (area, folded) => {
    area.classList.toggle('folded', folded);
    area.querySelector('.fold').setAttribute('aria-expanded', !folded);
  };
  const load = () => { try { return JSON.parse(localStorage.getItem(KEY)) || []; } catch { return []; } };
  const set = (area, folded) => {
    fold(area, folded);
    const name = area.dataset.area;
    localStorage.setItem(KEY, JSON.stringify([...load().filter(n => n !== name), ...folded ? [name] : []]));
  };
  const before = load();
  for (const area of areas) {
    fold(area, before.includes(area.dataset.area));
    area.querySelector('.fold').onclick = () => set(area, !area.classList.contains('folded'));
  }
  // A link into a folded area opens it first.
  document.addEventListener('click', event => {
    const link = event.target.closest('a[href^="#"]'), target = link && document.getElementById(link.hash.slice(1));
    const area = target && target.closest('.area.folded');
    if (area) set(area, false);
  });
})();
// From 1200px on, the page is scaled so that every area fits one screen: larger on a 4K screen, smaller
// on a laptop. It needs 1700px of its own for the wide layout, and below 70% it would be hard to read.
(() => {
  const main = document.querySelector('main'), root = document.documentElement;
  // The shows to consider have a screen of their own, so their area counts as two parts.
  const own = document.querySelector('section + #shows');
  const height = area => {
    const above = own && area.contains(own) ? own.offsetTop - area.offsetTop : 0;
    return Math.max(above, area.offsetHeight - above);
  };
  const fit = () => {
    if (innerWidth < 1200) { main.style.zoom = ''; root.style.removeProperty('--screen'); return; }
    const LEAST = 0.7;
    // Measured with every area open, so folding one never changes the scale of the others.
    const folded = [...document.querySelectorAll('.folded')];
    for (const area of folded) area.classList.remove('folded');
    const start = innerWidth >= 3000 ? 1.4 : Math.max(LEAST, Math.min(1, innerWidth / 1700));
    const scale = zoom => { main.style.zoom = zoom; root.style.setProperty('--screen', innerHeight / zoom + 'px'); };
    let zoom = start, first = 0, excess = 0;
    for (let tries = 0; tries < 12; tries++) {
      scale(zoom);
      const tallest = Math.max(...[...document.querySelectorAll('.first, main > .area')].map(height)) + 32;
      excess = tallest - innerHeight / zoom;
      if (excess * zoom <= 2) { excess = 0; break; }
      first = first || excess;
      if (zoom === LEAST) break;
      zoom = Math.max(LEAST, innerHeight / tallest);
    }
    // An area that grows as fast as the screen never fits: a smaller page would only be harder to read. Judged at
    // the end, since posters that grow a little with the screen take a few steps to fit.
    if (excess > first / 2) scale(start);
    for (const area of folded) area.classList.add('folded');
  };
  let wait;
  addEventListener('resize', () => { clearTimeout(wait); wait = setTimeout(fit, 150); });
  fit();
})();
'@
    $text = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="theme-color" content="#1f1f1f">
<title>What to watch next</title>
<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%2032%2032%22%3E%3Cpath%20d=%22M10%202l6%206%206-6%22%20fill=%22none%22%20stroke=%22%23e5a00d%22%20stroke-width=%223%22%20stroke-linecap=%22round%22%20stroke-linejoin=%22round%22/%3E%3Crect%20x=%221%22%20y=%228%22%20width=%2230%22%20height=%2222%22%20rx=%225%22%20fill=%22%23e5a00d%22/%3E%3Cpath%20d=%22M16%2012v12M10.5%2018.5l5.5%205.5%205.5-5.5%22%20fill=%22none%22%20stroke=%22%231f2326%22%20stroke-width=%223.5%22%20stroke-linecap=%22round%22%20stroke-linejoin=%22round%22/%3E%3C/svg%3E">
<style>
$style
</style>
</head>
<body>
<main>
<div class="first">
$top
<header><h1>What to watch next</h1><p>$($summary -join ', '). Checked $($CheckedAt.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)).$(if ($needsShows) { " <a href=`"#cycle`">Add $($Cycle.Needed) $(if ($Cycle.Needed -eq 1) { 'show' } else { 'shows' }) to continue the cycle</a>" })$(if ($Notices.Count) { " <strong>$(Add-PlaylistDriveBadges (& $encode $Notices[0]))</strong>$(if ($Notices.Count -gt 1) { " And $($Notices.Count - 1) more like it." })" })</p>$jump$firstDown</header>
</div>
$areas
$(if ($notes.Count) { '<footer>' + (-join @($notes | ForEach-Object { "<p>$(& $encode $_)</p>" })) + '</footer>' })
</main>
<script>
$code
</script>
</body>
</html>

"@ -replace "`r`n", "`n"
    $parent = [IO.Path]::GetDirectoryName($Path)
    if ($parent) { [void][IO.Directory]::CreateDirectory($parent) }
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, $text, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { Move-PlaylistFile $tmp $Path }
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Invoke-PlaylistPageLock {
    # Two programs can write the page: the playlist run and page-refresh.ps1.
    param([scriptblock]$Work)
    $mutex = [Threading.Mutex]::new($false, 'Global\PlexBalancerPage'); $held = $false
    try {
        try { $held = $mutex.WaitOne(60000) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw 'The page is being written by another run.' }
        & $Work
    }
    finally { if ($held) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
}

function Save-PlaylistPageInput {
    # What the page was made from, so that it can be made again without asking Plex and the other services.
    param([string]$Path, [hashtable]$Page, [object[]]$Library = @())
    $files = @($Library | Select-Object Identity, Type, Title, Show, Watched, AddedAt, Paths)
    $tmp = $Path + '.tmp'
    [pscustomobject]@{ Page = $Page; Library = $files } | Export-Clixml -LiteralPath $tmp -Depth 12 -Encoding UTF8
    if ([IO.File]::Exists($Path)) { Move-PlaylistFile $tmp $Path } else { [IO.File]::Move($tmp, $Path) }
}

function Read-PlaylistPlexNow {
    # Every movie, episode and show in Plex as it is now. It only reads.
    $media = @(); $shows = @()
    foreach ($section in @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory'))) {
        $id = $section.GetAttribute('key'); $type = $section.GetAttribute('type')
        if ($type -notin 'show', 'movie') { continue }
        $media += @(Get-PlaylistPlexItems "/library/sections/$id/all?type=$(if ($type -eq 'show') { 4 } else { 1 })&includeGuids=1" | ForEach-Object { Convert-PlaylistMedia $_ $id })
        if ($type -eq 'show') { $shows += @(Get-PlaylistPlexItems "/library/sections/$id/all?type=2&includeGuids=1" 'Directory' | ForEach-Object { Convert-PlaylistMedia $_ $id }) }
    }
    if (-not $media.Count) { throw 'Plex lists nothing.' }
    return [pscustomobject]@{ Library = $media; Shows = $shows; At = Get-Date }
}

function Update-PlaylistPageArrivals {
    # What reached Plex since the page was made is no longer to download, and fills its place in the round.
    param([hashtable]$Page, [object[]]$Library)
    $here = @{}
    foreach ($item in $Library) {
        if ($item.Type -eq 'episode') { $here["$($item.Show)|$($item.Season)|$($item.Episode)"] = $true }
        else { foreach ($id in $item.Ids) { if ($id -like 'tmdb://*') { $here[$id] = $true } } }
    }
    $Page.DownloadItems = @($Page.DownloadItems | Where-Object { $_ -and -not $here["$($_.Show)|$($_.Season)|$($_.Episode)"] })
    if (-not $Page.Movies) { return }
    $landed = @($Page.Movies.Missing | Where-Object { $_.Id -and $here[[string]$_.Id] })
    if (-not $landed.Count) { return }
    $Page.Movies.Missing = @($Page.Movies.Missing | Where-Object { -not $_.Id -or -not $here[[string]$_.Id] })
    if ($Page.Round) {
        $open = [math]::Max(0, [int]$Page.Round.Size - @($Page.Round.Landed | Where-Object { $_ }).Count)
        $Page.Round.Landed = @($Page.Round.Landed | Where-Object { $_ }) + @($landed | Select-Object -First $open Id, Title, Poster)
    }
}

function Update-PlaylistPage {
    # Makes the page again with today's code and what this computer knows now: the space on the drives, the
    # files, the deletions and the state of the JustWatch sync. Now is what Plex says, from Read-PlaylistPlexNow;
    # without it the last answers stay. Returns whether there was a page to renew.
    param([string]$Root, [string]$DataDirectory, $Now = $null)
    $inputPath = Join-Path $DataDirectory 'page-input.xml'
    if (-not (Test-Path -LiteralPath $inputPath)) { return $false }
    Invoke-PlaylistPageLock {
        $saved = Import-Clixml -LiteralPath $inputPath
        $page = @{}; foreach ($name in $saved.Page.Keys) { $page[$name] = $saved.Page[$name] }
        $config = Join-Path $Root 'config.json'
        $library = @(if ($Now) { $Now.Library } else { $saved.Library })
        $newer = $Now -and $Now.At -gt $page.CheckedAt
        if ($newer) { $page.CheckedAt = $Now.At; Update-PlaylistPageArrivals -Page $page -Library $library }
        $page.Drives = @(Get-PlaylistDriveSpace $config)
        $retired = @(Get-ChildItem -LiteralPath $DataDirectory -Filter 'retirement-*.json' -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json } | Where-Object Status -eq 'Complete')
        $before = Get-PlaylistProp $page.Storage 'Forecast'
        $storage = Get-PlaylistStorage -HistoryDirectory (Join-Path $Root 'storage-history') -ConfigPath $config -Library $library
        if ($storage) {
            $statePath = Join-Path $DataDirectory 'state.json'
            if ($before -and $page.Drives.Count -and (Test-Path -LiteralPath $statePath)) {
                $queue = @(([IO.File]::ReadAllText($statePath) | ConvertFrom-Json).Queue)
                $forecast = Get-PlaylistForecast -Queue $queue -Library $library -Retirements $retired -Sizes $storage.Sizes -Free ([double]($page.Drives | Measure-Object Free -Sum).Sum) -StartGB $page.MovieStartGB
                $posters = @{}; foreach ($step in @($before.Next)) { $posters[[string]$step.Item.Identity] = [string]$step.Poster }
                foreach ($step in $forecast.Next) {
                    $step.Poster = [string]$posters[[string]$step.Item.Identity]
                    if ($step.Poster -or -not $Now) { continue }
                    # Without a poster the page shows the first letter.
                    try {
                        $isEpisode = $step.Item.Type -eq 'episode'
                        $owner = if ($isEpisode) { $Now.Shows | Where-Object { $_.Key -eq $step.Item.ShowKey } | Select-Object -First 1 } else { $step.Item }
                        $id = if ($owner) { Get-PlaylistProviderId $owner 'tmdb' }
                        if ($id) { $step.Poster = [string](Get-PlaylistProp (Get-PlaylistMetadata "$(if ($isEpisode) { 'tv' } else { 'movie' })/$id") 'poster_path' '') }
                    }
                    catch { }
                }
                $storage | Add-Member -NotePropertyName Forecast -NotePropertyValue $forecast -Force
            }
            $page.Storage = $storage
        }
        foreach ($list in @(@('Review', 'justwatch-sync.json'), @('MovieReview', 'justwatch-movies-sync.json'))) {
            $syncPath = Join-Path $DataDirectory $list[1]
            if ($page[$list[0]] -and (Test-Path -LiteralPath $syncPath)) { $page[$list[0]].Sync = [IO.File]::ReadAllText($syncPath) | ConvertFrom-Json }
        }
        Write-PlaylistDownloadList @page
        # Kept, so that a refresh without Plex never goes back to older answers.
        if ($newer) { Save-PlaylistPageInput -Path $inputPath -Page $page -Library $library }
    }
    return $true
}

function Assert-PlaylistQueueInvariants {
    param([object[]]$Queue, [int]$EpisodesPerMovie = 5, [int]$RotationSize = 25)
    if (@($Queue.Identity | Select-Object -Unique).Count -ne $Queue.Count) {
        throw 'Queue invariant violated: duplicate playlist identities.'
    }
    $lastByShow = @{}
    foreach ($item in @($Queue)) {
        if ($item.Type -ne 'episode' -or -not $item.ShowKey) { continue }
        $number = ([long]$item.Season * 10000) + [long]$item.Episode
        $key = [string]$item.ShowKey
        if ($lastByShow.ContainsKey($key) -and $number -lt [long]$lastByShow[$key]) {
            throw "Queue invariant violated: $($item.Show) S$($item.Season)E$($item.Episode) plays before an earlier queued episode."
        }
        $lastByShow[$key] = $number
    }
    $episodes = @($Queue | Where-Object Type -eq 'episode')
    for ($i = 0; $i -le ($episodes.Count - $RotationSize); $i++) {
        $window = @($episodes | Select-Object -Skip $i -First $RotationSize)
        if (@($window | ForEach-Object { [string]$_.ShowKey } | Select-Object -Unique).Count -lt $window.Count) {
            throw "Queue invariant violated: a show repeats within a $RotationSize-episode cycle."
        }
    }
    $blockEpisodes = 0
    foreach ($item in @($Queue)) {
        if ($item.Type -eq 'movie') { $blockEpisodes = 0; continue }
        if ($item.Type -eq 'episode') {
            $blockEpisodes++
            if ($blockEpisodes -gt $EpisodesPerMovie) {
                throw "Queue invariant violated: more than $EpisodesPerMovie episodes before a movie."
            }
        }
    }
    return $true
}

function Test-PlaylistMediaPresent {
    param($Item)
    foreach ($path in $Item.Paths) {
        try {
            $root = [IO.Path]::GetPathRoot($path)
            $drive = [IO.DriveInfo]::new($root)
            if (-not $drive.IsReady) { continue }
            if ([IO.File]::Exists($path)) { return $true }
        } catch { }
    }
    return $false
}

function Test-PlaylistMediaProbeJson {
    param([string]$Json, [long]$ExpectedSize = 0)
    try { $document = $Json | ConvertFrom-Json -ErrorAction Stop }
    catch { return [pscustomobject]@{ Healthy=$false; Reason='MediaInfo returned invalid metadata JSON.' } }
    $tracks = @($document.media.track)
    $generalTracks = @($tracks | Where-Object { $_.'@type' -eq 'General' })
    $videoTracks = @($tracks | Where-Object { $_.'@type' -eq 'Video' })
    if (-not $generalTracks.Count) {
        return [pscustomobject]@{ Healthy=$false; Reason='MediaInfo could not read a general/container track.' }
    }
    if (-not $videoTracks.Count) {
        return [pscustomobject]@{ Healthy=$false; Reason='MediaInfo found no video stream; the file may be truncated or corrupt.' }
    }
    $general = $generalTracks[0]
    $reportedSize = 0L
    if ($ExpectedSize -gt 0 -and [long]::TryParse([string]$general.FileSize, [ref]$reportedSize) -and $reportedSize -ne $ExpectedSize) {
        return [pscustomobject]@{ Healthy=$false; Reason=("MediaInfo reports {0} bytes but the file has {1}; possible truncation." -f $reportedSize,$ExpectedSize) }
    }
    return [pscustomobject]@{ Healthy=$true; Reason='' }
}

function Test-PlaylistMediaPartIntegrity {
    param([string]$Path, [string]$MediaInfoPath = '')
    if (-not $MediaInfoPath) {
        $command = Get-Command MediaInfo.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $MediaInfoPath = $command.Source }
    }
    if (-not $MediaInfoPath -or -not (Test-Path -LiteralPath $MediaInfoPath -PathType Leaf)) {
        return [pscustomobject]@{ Available=$false; Healthy=$false; Reason='MediaInfo is not installed or configured.' }
    }
    if (-not [IO.File]::Exists($Path)) {
        return [pscustomobject]@{ Available=$true; Healthy=$false; Reason='File is unavailable; integrity probe skipped.' }
    }
    try {
        $size = [long]([IO.FileInfo]::new($Path)).Length
        $output = & $MediaInfoPath --Output=JSON $Path 2>&1
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) { return [pscustomobject]@{ Available=$true; Healthy=$false; Reason=("MediaInfo exited with code {0}." -f $exitCode) } }
        $json = @($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        $probe = Test-PlaylistMediaProbeJson -Json $json -ExpectedSize $size
        return [pscustomobject]@{ Available=$true; Healthy=$probe.Healthy; Reason=$probe.Reason }
    }
    catch { return [pscustomobject]@{ Available=$true; Healthy=$false; Reason='MediaInfo could not read the file.' } }
}

function Get-PlaylistTmdbCredential {
    param($Config = $script:PlaylistCfg)
    $token = ([string](Get-PlaylistProp $Config 'tmdbReadToken' '')).Trim()
    $key = ([string](Get-PlaylistProp $Config 'tmdbApiKey' '')).Trim()
    # An explicitly saved local credential takes precedence over stale environment
    # values. Either field is enough; never emit this object in console reports.
    if (-not $token -and -not $key) {
        $token = ([string]$env:TMDB_READ_TOKEN).Trim()
        $key = ([string]$env:TMDB_API_KEY).Trim()
    }
    $token = $token -replace '^(?i)Bearer\s+', ''
    return [pscustomobject]@{ Token=$token; ApiKey=$key; Configured=([bool]($token -or $key)) }
}

function Get-PlaylistMetadata {
    param([string]$Path, [switch]$Fresh)
    $cachePath = Join-Path $script:PlaylistData ('metadata/' + (($Path -replace '[^a-zA-Z0-9-]', '_')) + '.json')
    if (-not $Fresh -and (Test-Path -LiteralPath $cachePath)) {
        $file = Get-Item -LiteralPath $cachePath
        if ($file.LastWriteTime -gt (Get-Date).AddHours(-[double](Get-PlaylistProp $script:PlaylistCfg 'metadataCacheHours' 24))) {
            return [IO.File]::ReadAllText($cachePath) | ConvertFrom-Json
        }
    }
    $headers = @{ Accept = 'application/json' }
    $credential = Get-PlaylistTmdbCredential
    if ($credential.Token) { $headers.Authorization = 'Bearer ' + $credential.Token }
    elseif ($credential.ApiKey) { $sep = if ($Path.Contains('?')) { '&' } else { '?' }; $Path += $sep + 'api_key=' + [uri]::EscapeDataString($credential.ApiKey) }
    else { throw 'TMDb credential missing: fill tmdbReadToken or tmdbApiKey in playlist.config.json.' }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $r = Invoke-WebRequest -Uri ('https://api.themoviedb.org/3/' + $Path.TrimStart('/')) -Headers $headers -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        $data = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
        if (-not $Fresh) { Write-PlaylistJson -Path $cachePath -Value $data }
        return $data
    }
    catch { throw 'TMDb metadata request failed; credential and request URL suppressed.' }
}

function Get-PlaylistProviderId {
    param($Item, [string]$Provider)
    $id = @($Item.Ids | Where-Object { $_ -match ('^' + [regex]::Escape($Provider) + '://') } | Select-Object -First 1)
    if ($id.Count) { return ($id[0] -replace '^[^:]+://', '') }
    return ''
}

function Update-PlaylistWatchedEpisodes {
    # Every episode seen as watched, for justwatch_sync.py. Kept after its file, or the whole show, has left Plex.
    param([object[]]$Watched = @(), [object[]]$Shows = @(), [string]$Path)
    $known = [ordered]@{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($entry in @([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json | ForEach-Object { $_ })) { $known[[string]$entry.Id] = $entry }
    }
    $before = $known.Count
    $byKey = @{}; foreach ($show in $Shows) { $byKey[[string]$show.Key] = $show }
    foreach ($item in $Watched) {
        $id = [string](Get-PlaylistProp $item 'Identity' '')
        # Before Plex has matched a file its identity is provisional.
        if ((Get-PlaylistProp $item 'Type' '') -ne 'episode' -or $id -notlike 'plex://*' -or $known.Contains($id) -or [int]$item.Season -lt 1) { continue }
        $show = $byKey[[string](Get-PlaylistProp $item 'ShowKey' '')]
        $tmdb = if ($show) { Get-PlaylistProviderId $show 'tmdb' }
        if (-not $tmdb) { continue }
        $known[$id] = [pscustomobject]@{ Id = $id; Show = [string]$show.Title; ShowTmdb = [string]$tmdb; Season = [int]$item.Season; Episode = [int]$item.Episode; Title = [string]$item.Title }
    }
    if ($known.Count -ne $before) { Write-PlaylistJson -Path $Path -Value @($known.Values) }
}

function Get-PlaylistCollectionStart {
    # Where the download list of a show begins: its first unwatched episode in Plex. With none
    # left, the one after the furthest watched, so finishing a show never lists its old seasons.
    # Watched may also hold episodes whose file is already deleted.
    param($Show, [object[]]$Episodes = @(), [object[]]$Watched = @())
    $numbers = { param($Items) @($Items | Where-Object { $_ -and [string](Get-PlaylistProp $_ 'ShowKey' '') -eq [string]$Show.Key -and [int](Get-PlaylistProp $_ 'Season' 0) -gt 0 } | ForEach-Object { [long]$_.Season * 10000 + $_.Episode } | Sort-Object) }
    $unwatched = @(& $numbers @($Episodes | Where-Object { $_ -and -not $_.Watched }))
    if ($unwatched.Count) { return [long]$unwatched[0] }
    $seen = @(& $numbers $Watched)
    if ($seen.Count) { return [long]$seen[-1] + 1 }
    return [long]1
}

function Get-PlaylistTvStatus {
    param($Show, [object[]]$Episodes, [long]$Anchor, [long]$DownloadAnchor = 0, [string[]]$WatchedEpisodeIds = @())
    $id = Get-PlaylistProviderId $Show 'tmdb'
    $local = @($Episodes | Where-Object { $_.ShowKey -eq $Show.Key -and $_.Season -gt 0 })
    if (-not $id) { return [pscustomobject]@{ Known = $false; Ended = $false; Final = 0; Missing = @(); DownloadMissing = @(); Message = 'No TMDb ID'; NextAirDate = '' } }
    try {
        $tv = Get-PlaylistMetadata "tv/$id"
        $released = @()
        $future = @()
        foreach ($season in @($tv.seasons | Where-Object { $_.season_number -gt 0 })) {
            $detail = Get-PlaylistMetadata "tv/$id/season/$($season.season_number)"
            foreach ($e in $detail.episodes) {
                $number = [long]$e.season_number * 10000 + [long]$e.episode_number
                if (-not $e.air_date) { continue }
                $entry = [pscustomobject]@{ Number = $number; Season = $e.season_number; Episode = $e.episode_number; AirDate = $e.air_date
                    EpisodeId = if ($e.id) { 'tmdb://' + [string]$e.id } else { '' } }
                if ([datetime]$e.air_date -le (Get-Date).Date) { $released += $entry } else { $future += $entry }
            }
        }
        # Plex can number a season differently from TMDb: a Christmas special TMDb counts as
        # an episode is a Plex special, and every later number moves by one. So an episode is
        # recognised by its TMDb id, specials included. Its number counts only without one.
        $releasedIds = @($released | ForEach-Object EpisodeId | Where-Object { $_ })
        $localIds = @($Episodes | Where-Object { $_.ShowKey -eq $Show.Key } | ForEach-Object { Get-PlaylistProp $_ 'Ids' @() } | Where-Object { $_ -in $releasedIds })
        $localNumbers = @($local | Where-Object { -not @(Get-PlaylistProp $_ 'Ids' @() | Where-Object { $_ -in $releasedIds }).Count } | ForEach-Object { [long]$_.Season * 10000 + $_.Episode })
        $absent = @($released | Where-Object { $_.Number -notin $localNumbers -and (-not $_.EpisodeId -or $_.EpisodeId -notin $localIds) })
        $missing = @($absent | Where-Object { $_.Number -ge $Anchor })
        # The download checklist must include aired episodes behind the rotation
        # cursor too. $Anchor advances with the cursor for retirement decisions;
        # $DownloadAnchor stays at the show's collection start.
        $downloadFrom = if ($DownloadAnchor) { $DownloadAnchor } else { $Anchor }
        $watched = @($WatchedEpisodeIds | Where-Object { $_ })
        $downloadMissing = @($absent | Where-Object {
            $_.Number -ge $downloadFrom -and
            (-not $_.EpisodeId -or $_.EpisodeId -notin $watched)
        })
        $allNumbers = @($released.Number) + @($future.Number)
        $final = if ($allNumbers.Count) { [long](($allNumbers | Measure-Object -Maximum).Maximum) } else { 0 }
        return [pscustomobject]@{ Known = $true; Ended = ($tv.status -in @('Ended','Canceled')); Final = $final; Missing = $missing; DownloadMissing = $downloadMissing; Future = $future
            Message = [string]$tv.status; NextAirDate = if ($future.Count) { ($future | Sort-Object AirDate | Select-Object -First 1).AirDate } else { '' } }
    }
    catch { return [pscustomobject]@{ Known = $false; Ended = $false; Final = 0; Missing = @(); DownloadMissing = @(); Message = $_.Exception.Message; NextAirDate = '' } }
}

function Get-PlaylistCycleNotification {
    param([int]$CycleNumber, [int]$ConsumedCount, [int]$CycleSize = 25)
    if ($CycleNumber -lt 1 -or $CycleSize -lt 1 -or $ConsumedCount -lt 0 -or $ConsumedCount -gt $CycleSize) {
        throw 'Invalid playlist cycle progress.'
    }
    if ($ConsumedCount -eq $CycleSize) {
        return "Cycle $CycleNumber is scheduled ($CycleSize/$CycleSize show slots); the next cycle is $($CycleNumber + 1)."
    }
    $remaining = $CycleSize - $ConsumedCount
    return "Cycle ${CycleNumber}: $ConsumedCount/$CycleSize show slots scheduled; $remaining remain until cycle end."
}

function Get-PlaylistEpisodeAvailabilitySummary {
    param([hashtable]$TvStatus, [switch]$NotChecked)
    if ($NotChecked) { return 'Download check not run during recovery-only maintenance.' }
    if (-not $TvStatus -or $TvStatus.Count -eq 0) { return 'Download check unavailable: no episode status was collected.' }
    $known = @($TvStatus.Values | Where-Object { $_ -and $_.Known })
    $unknownCount = $TvStatus.Count - $known.Count
    $missingCount = 0
    $affectedShows = 0
    foreach ($entry in $known) {
        $download = @(Get-PlaylistProp $entry 'DownloadMissing' @())
        $count = if ($download.Count -or $entry.PSObject.Properties['DownloadMissing']) { $download.Count } else { @(Get-PlaylistProp $entry 'Missing' @()).Count }
        $missingCount += $count
        if ($count) { $affectedShows++ }
    }
    if ($known.Count -eq 0) {
        $showWord = if ($unknownCount -eq 1) { 'show' } else { 'shows' }
        return "Download check incomplete: episode availability could not be determined for $unknownCount $showWord; no conclusion about missing downloads is possible."
    }
    if ($missingCount) {
        $episodeWord = if ($missingCount -eq 1) { 'episode is' } else { 'episodes are' }
        $showWord = if ($affectedShows -eq 1) { 'show' } else { 'shows' }
        $text = "Download check: $missingCount aired/released $episodeWord missing locally across $affectedShows $showWord; they may be available to download."
        if ($unknownCount) {
            $unknownShowWord = if ($unknownCount -eq 1) { 'show' } else { 'shows' }
            $text += " Status is unavailable for another $unknownCount $unknownShowWord."
        }
        return $text
    }
    if ($unknownCount) {
        $checkedShowWord = if ($known.Count -eq 1) { 'show' } else { 'shows' }
        $unknownShowWord = if ($unknownCount -eq 1) { 'show' } else { 'shows' }
        return "Download check incomplete: no known aired/released episodes are missing locally across $($known.Count) checked $checkedShowWord; status is unavailable for $unknownCount $unknownShowWord."
    }
    return "Download check: no known aired/released episodes are missing locally across $($known.Count) checked shows."
}

function Get-PlaylistWaitingShows {
    # Shows listed in startAtFirstEpisode that cannot be planned yet: S01E01 has not arrived.
    # Known also holds queued and watched episodes, because a watched file is deleted.
    param([object[]]$Shows, [object[]]$Known, [string[]]$Titles = @())
    @($Shows | Where-Object { $_ -and $_.Title -in $Titles } | Where-Object {
        $show = $_
        -not @($Known | Where-Object {
            $_ -and [int](Get-PlaylistProp $_ 'Season' 0) -eq 1 -and [int](Get-PlaylistProp $_ 'Episode' 0) -eq 1 -and
            ([string](Get-PlaylistProp $_ 'ShowKey' '') -eq [string]$show.Key -or [string](Get-PlaylistProp $_ 'Show' '') -eq [string]$show.Title)
        }).Count
    })
}

function Get-PlaylistRounds {
    param([object[]]$Shows, [object[]]$Episodes, [object[]]$Original, [object[]]$Replacements,
        [hashtable]$TvStatus, [int]$Count = 25, [int]$StartRound = 1, [hashtable]$Cursors = @{}, [string[]]$ActiveIds = @(),
        [string[]]$CycleConsumed = @(), [string[]]$PreserveCursorIds = @(), [object[]]$QueueHistory = @(), [string[]]$CycleShowIds = @())
    $standby = @($Replacements | ForEach-Object { $_.to })
    $active = if ($ActiveIds.Count) { @($Shows | Where-Object { $_.Identity -in $ActiveIds }) } else { @($Shows | Where-Object { $_.Title -notin $standby }) }
    $missingActiveIds = @($ActiveIds | Where-Object { $_ -notin $Shows.Identity })
    $queue = @{}
    $lastQueued = @{}   # show key -> its latest episode already in the managed queue
    foreach ($item in @($QueueHistory | Where-Object { $_ -and $_.Type -eq 'episode' -and $_.ShowKey })) {
        $n = [long]$item.Season * 10000 + $item.Episode
        if ($n -gt [long]$lastQueued[[string]$item.ShowKey]) { $lastQueued[[string]$item.ShowKey] = $n }
    }
    foreach ($show in $Shows) {
        $seed = @($Original | Where-Object { $_.Type -eq 'episode' -and $_.ShowKey -eq $show.Key } | Sort-Object Season, Episode | Select-Object -First 1)
        $anchor = if ($seed.Count) { [long]$seed[0].Season * 10000 + $seed[0].Episode } else { 1 }
        $newActiveShow = $ActiveIds.Count -gt 0 -and $show.Identity -notin $ActiveIds
        $preserveCursor = $PreserveCursorIds.Count -gt 0 -and $show.Identity -in $PreserveCursorIds
        $after = if ($Cursors.ContainsKey($show.Identity) -and (-not $newActiveShow -or $preserveCursor)) { [long]$Cursors[$show.Identity] } else { 0 }
        # A newly activated show must not inherit a stale cursor from a prior
        # roster. Without a source-playlist anchor, begin at its first local
        # unwatched episode rather than blocking on earlier missing seasons.
        # Exception: shows with episodes already in the saved managed queue keep
        # their cursor so continuation never re-adds queued items.
        if (-not $preserveCursor -and -not $seed.Count -and -not $after) {
            $firstLocal = @($Episodes | Where-Object { $_.ShowKey -eq $show.Key -and $_.Season -gt 0 -and -not $_.Watched } | Sort-Object Season, Episode | Select-Object -First 1)
            if ($firstLocal.Count) { $anchor = [long]$firstLocal[0].Season * 10000 + $firstLocal[0].Episode }
        }
        $queue[$show.Identity] = @($Episodes | Where-Object {
            $_.ShowKey -eq $show.Key -and $_.Season -gt 0 -and -not $_.Watched -and
            ([long]$_.Season * 10000 + $_.Episode) -ge $anchor -and ([long]$_.Season * 10000 + $_.Episode) -gt $after
        } | Sort-Object Season, Episode, Key | Group-Object Season, Episode | ForEach-Object { $_.Group[0] })
        # A show outside the roster continues after what it already has in the queue.
        # Planning a queued episode again would use up its turn and add nothing.
        if ($show.Identity -notin $active.Identity -and $lastQueued.ContainsKey([string]$show.Key)) {
            $queue[$show.Identity] = @($queue[$show.Identity] | Where-Object { ([long]$_.Season * 10000 + $_.Episode) -gt $lastQueued[[string]$show.Key] })
        }
        $status = $TvStatus[$show.Identity]
        $relevantMissing = @()
        if ($status -and $status.Known) {
            foreach ($gap in @($status.Missing)) { if ([long]$gap.Number -ge [long]$anchor) { $relevantMissing += $gap } }
        }
        if ($relevantMissing.Count) {
            $firstMissing = [long](($relevantMissing.Number | Measure-Object -Minimum).Minimum)
            $queue[$show.Identity] = @($queue[$show.Identity] | Where-Object { ([long]$_.Season * 10000 + $_.Episode) -lt $firstMissing })
        }
        if ($status -and $status.Known -and @(Get-PlaylistProp $status 'Future' @()).Count) {
            $futureNumbers = @($status.Future.Number)
            $queue[$show.Identity] = @($queue[$show.Identity] | Where-Object { ([long]$_.Season * 10000 + $_.Episode) -notin $futureNumbers })
        }
    }
    # A saved active show can disappear from Plex because the user deliberately
    # deleted it (the whole series, not a temporary disk/key problem). That is a
    # roster vacancy, not a reason to pause every future cycle: drop the dead id
    # and promote an eligible standby so the rotation keeps its 25-show shape.
    # A standby is eligible only when Plex already has a downloadable unwatched
    # episode for it, matching the normal replacement rule below.
    $rosterPromotions = @()
    if ($missingActiveIds.Count -and $active.Count -lt $Count) {
        $reserves = @($Shows | Where-Object { $_.Identity -notin $active.Identity -and $queue[$_.Identity].Count } |
            Sort-Object SortTitle, Identity)
        foreach ($reserve in $reserves) {
            if ($active.Count -ge $Count) { break }
            $active += $reserve
            $rosterPromotions += [pscustomobject]@{ From='deleted active show'; To=$reserve.Title; Round=$StartRound; ManualOverride=$false }
        }
        # Dead ids that were part of an unfinished cycle must not keep occupying
        # a slot in that cycle's consumed prefix after the roster is repaired.
        $CycleConsumed = @($CycleConsumed | Where-Object { $_ -in $Shows.Identity })
    }
    # A vacant place is enough to admit a new series: fill every one, newest first.
    # Alphabetical order never makes a show wait. It only decides the position, which
    # Repair-PlaylistEpisodeOrder sets on every run. Waiting for the next cycle would
    # deadlock, because a cycle that is short of shows never ends.
    # A show that left the roster but has a next episode may return, continuing after its
    # queued ones: Plex can drop and re-add a show, and that must not lock it out.
    $newSeriesAdmissions = @()
    $vacancies = $Count - $active.Count
    if ($vacancies -gt 0) {
        $knownKeys = @($QueueHistory | Where-Object { $_ -and $_.Type -eq 'episode' -and $_.ShowKey } | ForEach-Object { [string]$_.ShowKey } | Where-Object { $_ } | Select-Object -Unique)
        $knownTitles = @($QueueHistory | Where-Object { $_ -and $_.Type -eq 'episode' -and $_.Show } | ForEach-Object { [string]$_.Show } | Where-Object { $_ } | Select-Object -Unique)
        $candidates = @($Shows | Where-Object {
            $_.Identity -notin $active.Identity -and
            $queue[$_.Identity].Count -gt 0
        } | Sort-Object @{Expression='AddedAt';Descending=$true}, SortTitle, Identity)
        foreach ($candidate in @($candidates | Select-Object -First $vacancies)) {
            $active += $candidate
            $newSeriesAdmissions += [pscustomobject]@{ From='roster vacancy'; To=$candidate.Title
                Round=$StartRound; ManualOverride=$false
                NewSeries=([string]$candidate.Key -notin $knownKeys -and [string]$candidate.Title -notin $knownTitles) }
        }
    }
    if (-not $active.Count) {
        $safeCursors = @{}; foreach ($key in $Cursors.Keys) { $safeCursors[$key] = $Cursors[$key] }
        return [pscustomobject]@{ Rounds=@(); ActiveIds=@(); Cursors=$safeCursors; Replacements=@($rosterPromotions)
            Stop=@('TV rotation paused: no saved active shows are visible in Plex; refresh or recover the roster before continuing.')
            CycleConsumed=@($CycleConsumed); NextCycleNumber=$StartRound }
    }
    if ($active.Count -gt $Count) { throw "Rotation needs $Count active shows; found $($active.Count). Configure standby replacements explicitly." }
    $rounds = @()
    $cursor = @{}; foreach ($k in $Cursors.Keys) { $cursor[$k] = $Cursors[$k] }
    $retired = @($rosterPromotions) + @($newSeriesAdmissions)
    $stop = @()
    # The queue itself also says who had a turn in this cycle. The saved list alone
    # forgets a show that Plex briefly dropped, and would give it a second turn.
    [string[]]$consumed = @(@($CycleConsumed) + @($CycleShowIds) | Where-Object { $_ } | Select-Object -Unique)
    $number = $StartRound
    while ($true) {
        $nextActive = @($active)
        $blocked = @{}; $exhausted = 0
        foreach ($show in @($active)) {
            if ($show.Identity -in $consumed) { continue }
            if ($queue[$show.Identity].Count) { continue }
            $replacement = @($Replacements | Where-Object { $_.from -eq $show.Title })
            $status = $TvStatus[$show.Identity]
            $last = if ($cursor.ContainsKey($show.Identity)) { [long]$cursor[$show.Identity] } else { 0 }
            # An explicitly configured pairing is a manual override. Otherwise
            # require confirmed ending AND its final episode already queued.
            $manual = $replacement.Count -eq 1
            if ($manual -and $status -and $status.Known -and @($status.Missing).Count) {
                $blocked[$show.Identity] = "$($show.Title): released episodes missing; replacement deferred"
                continue
            }
            $finished = $status -and $status.Known -and $status.Ended -and $status.Final -gt 0 -and $last -ge $status.Final
            # Downloadability, not production/status labels, controls replacement:
            # any released-but-missing episode blocks it; otherwise an exhausted
            # show may be replaced when an inactive show has downloadable episodes.
            $noMissing = $status -and $status.Known -and @($status.Missing).Count -eq 0
            # An ended show with no next local episode is replaceable even when
            # Plex/TMDb reports old released gaps. A newly added show must have
            # an unwatched local episode and becomes the 25th active show.
            $done = $finished -or $noMissing -or ($status -and $status.Known -and $status.Ended)
            if ($manual) {
                $candidate = @($Shows | Where-Object { $_.Title -eq $replacement[0].to })
                # A replacement is eligible only when the Plex library already
                # contains an unwatched local episode for it; downloadability or
                # metadata alone is not sufficient.
                if ($candidate.Count -eq 1 -and $candidate[0].Identity -notin $nextActive.Identity -and $candidate[0].Identity -notin $consumed -and $queue[$candidate[0].Identity].Count) {
                    $nextActive = @($nextActive | Where-Object { $_.Identity -ne $show.Identity }) + $candidate[0]
                    if (-not $lastQueued.ContainsKey([string]$candidate[0].Key)) { [void]$cursor.Remove($candidate[0].Identity) }
                    $retired += [pscustomobject]@{ From = $show.Title; To = $candidate[0].Title; Round = $number; ManualOverride = $true }
                    continue
                }
            }
            elseif ($done -or -not $status -or -not $status.Known) {
                # Stop at the blocker when no replacement is actually available.
                # An exhausted show with unknown provider status may still be
                # replaced when Plex has no eligible next episode and a standby
                # has downloaded unwatched content. Known missing releases remain
                # protected by the checks above.
                $downloadedStandby = @($Shows | Where-Object { $_.Identity -notin $nextActive.Identity -and $_.Identity -notin $consumed -and $queue[$_.Identity].Count } |
                    Sort-Object @{Expression='AddedAt';Descending=$true}, SortTitle, Identity)
                if ($downloadedStandby.Count) {
                    $candidate = $downloadedStandby[0]
                    $nextActive = @($nextActive | Where-Object { $_.Identity -ne $show.Identity }) + $candidate
                    if (-not $lastQueued.ContainsKey([string]$candidate.Key)) { [void]$cursor.Remove($candidate.Identity) }
                    $retired += [pscustomobject]@{ From = $show.Title; To = $candidate.Title; Round = $number; ManualOverride = $false }
                    continue
                }
                $exhausted++
                if ($done) { $blocked[$show.Identity] = "$($show.Title): no downloadable episodes remain; cycle stops here" }
                else { $blocked[$show.Identity] = "$($show.Title): no eligible next episode and no downloaded standby is ready; verify status or add content" }
                continue
            }
            $reason = if ($status -and $status.Known -and $status.NextAirDate) { 'waiting until ' + $status.NextAirDate } else { 'no next local episode; update content or verify series status' }
            $blocked[$show.Identity] = "$($show.Title): $reason"
        }
        $active = @($nextActive)
        $items = @()
        foreach ($show in @($active | Sort-Object SortTitle, Identity)) {
            if ($show.Identity -in $consumed) { continue }
            if ($consumed.Count -ge $Count) { break }   # a show that left the roster may hold a place
            $q = @($queue[$show.Identity])
            if (-not $q.Count) {
                $reason = if ($blocked.ContainsKey($show.Identity)) { $blocked[$show.Identity] } else { "$($show.Title): no next local episode" }
                $stop += "Cycle $number stopped after $($items.Count) of $Count show slots; blocked: $reason. Resume at this show when an eligible episode or replacement is available."
                break
            }
            $items += $q[0]
            $e = $q[0]
            $cursor[$show.Identity] = [long]$e.Season * 10000 + $e.Episode
            $queue[$show.Identity] = @($q | Select-Object -Skip 1)
            $consumed += $show.Identity
        }
        if ($items.Count) { $rounds += [pscustomobject]@{ Number = $number; Episodes = $items; Complete = ($consumed.Count -ge $Count) } }
        if ($stop.Count) { break }
        if ($consumed.Count -lt $Count) {
            # 25 is the roster size, not a gate requiring 25 eligible episodes.
            # Continue from the saved prefix; stop when no remaining active show
            # has a next episode or a ready replacement, and resume at that slot.
            $stop += "Cycle $number queued $($consumed.Count) of $Count show slots; no remaining active show has an eligible next episode or a ready replacement. Resume at this slot when content or a substitution becomes available."
            break
        }
        $consumed = @(); $number++
    }
    return [pscustomobject]@{ Rounds = $rounds; ActiveIds = @($active.Identity); Cursors = $cursor; Replacements = $retired; Stop = @($stop | Select-Object -Unique)
        CycleConsumed = $consumed; NextCycleNumber = $number
        # Places only a new show can fill: vacant ones, and shows that ran out with no standby.
        # A show waiting for a missing episode needs that episode instead.
        NeededShows = $Count - $active.Count + $exhausted }
}

function Get-PlaylistMovieGroups {
    param([object[]]$Movies, [object[]]$ThematicGroups)
    $groups = @()
    $assigned = @{}
    foreach ($g in $ThematicGroups) {
        $members = @($Movies | Where-Object { $_.Title -match $g.titlePattern -or $_.Title -in $g.extraTitles } | Sort-Object ReleaseDate, Identity)
        if ($members.Count -gt 1) {
            $group = [pscustomobject]@{ Id = 'theme:' + $g.name; Name = $g.name; Kind = 'documentary'; Members = $members; Evidence = 'User-confirmed theme + Plex release dates' }
            $groups += $group
            foreach ($m in $members) { $assigned[$m.Identity] = $true }
        }
    }
    if ((Get-PlaylistTmdbCredential).Configured) {
        $collectionIds = @{}
        foreach ($movie in $Movies) {
            if ($assigned.ContainsKey($movie.Identity)) { continue }
            $id = Get-PlaylistProviderId $movie 'tmdb'
            if (-not $id) { continue }
            try {
                $detail = Get-PlaylistMetadata "movie/$id"
                if ($detail.belongs_to_collection) { $collectionIds[[string]$detail.belongs_to_collection.id] = $true }
            } catch { Add-PlaylistAlert 'movie-metadata' 'TMDb movie grouping is incomplete; unresolved items will not be guessed from shared actors or broad universes.' }
        }
        foreach ($id in $collectionIds.Keys) {
            try {
                $c = Get-PlaylistMetadata "collection/$id"
                $members = @()
                foreach ($part in @($c.parts | Sort-Object release_date, id)) {
                    $local = @($Movies | Where-Object { ('tmdb://' + $part.id) -in $_.Ids })
                    if ($local.Count -eq 1 -and -not $assigned.ContainsKey($local[0].Identity)) { $members += $local[0] }
                }
                if ($members.Count -gt 1) {
                    $groups += [pscustomobject]@{ Id = 'tmdb:' + $id; Name = $c.name; Kind = 'franchise'; Members = $members
                        Evidence = 'TMDb collection, release/installment order; custom narrative orders require an override' }
                    foreach ($m in $members) { $assigned[$m.Identity] = $true }
                }
            } catch { }
        }
    }
    # Conservative title fallback: same base with numeric/Roman installment
    # suffixes. A shared actor, genre or director is NOT a franchise.
    $bases = @{}
    $prefixes = @($Movies | Where-Object { -not $assigned.ContainsKey($_.Identity) -and $_.Title -match '^(.+?):\s+' } |
        ForEach-Object { ($_.Title -split ':', 2)[0] } | Select-Object -Unique)
    foreach ($prefix in $prefixes) {
        $members = @($Movies | Where-Object {
            -not $assigned.ContainsKey($_.Identity) -and $_.Title -match ('^' + [regex]::Escape($prefix) + '(?:\s*[:(]|$)')
        } | Sort-Object ReleaseDate, Identity)
        if ($members.Count -gt 1) {
            $groups += [pscustomobject]@{ Id = 'title-series:' + $prefix; Name = $prefix; Kind = 'franchise'; Members = $members
                Evidence = 'Shared series title prefix, release order (fallback; no broad actor/genre grouping)' }
            foreach ($m in $members) { $assigned[$m.Identity] = $true }
        }
    }
    foreach ($m in $Movies) {
        if ($assigned.ContainsKey($m.Identity)) { continue }
        $base = ($m.Title -replace '(?i)\s+(?:part\s+)?(?:\d+|[IVX]+)(?:\s*[:\-].*)?$', '').Trim()
        if (-not $bases.ContainsKey($base)) { $bases[$base] = @() }
        $bases[$base] += $m
    }
    foreach ($base in $bases.Keys) {
        $members = @($bases[$base] | Sort-Object ReleaseDate, Identity)
        if ($members.Count -gt 1) {
            $groups += [pscustomobject]@{ Id = 'title:' + $base; Name = $base; Kind = 'franchise'; Members = $members; Evidence = 'Numbered-title fallback, release order' }
        }
    }
    return $groups
}

function Get-PlaylistShowMovieAnchors {
    param([object[]]$Shows, [object[]]$Episodes, [object[]]$Movies, [object[]]$ShowMovieLinks = @())
    $anchors = @()
    foreach ($movie in $Movies) {
        if ($movie.Watched) { continue }
        $movieTmdbId = Get-PlaylistProviderId $movie 'tmdb'
        if (-not $movieTmdbId) { continue }
        $links = @($ShowMovieLinks | Where-Object { [string]$movieTmdbId -in @($_.movieTmdbIds | ForEach-Object { [string]$_ }) })
        if ($links.Count -ne 1) { continue }
        $showsForMovie = @($Shows | Where-Object { (Get-PlaylistProviderId $_ 'tmdb') -eq [string]$links[0].showTmdbId })
        if ($showsForMovie.Count -ne 1) { continue }
        $show = $showsForMovie[0]
        if (-not $movie.ReleaseDate) { continue }
        $movieDate = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$movie.ReleaseDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$movieDate)) { continue }
        $prior = @()
        foreach ($candidate in $Episodes) {
            if ($candidate.ShowKey -ne $show.Key -or $candidate.Season -le 0 -or -not $candidate.ReleaseDate) { continue }
            $episodeDate = [datetime]::MinValue
            if ([datetime]::TryParse([string]$candidate.ReleaseDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$episodeDate) -and $episodeDate -lt $movieDate) {
                $prior += [pscustomobject]@{ Media=$candidate; Date=$episodeDate }
            }
        }
        $prior = @($prior | Sort-Object @{Expression='Date';Descending=$true}, @{Expression={ $_.Media.Season };Descending=$true}, @{Expression={ $_.Media.Episode };Descending=$true})
        if (-not $prior.Count) { continue }
        $episode = $prior[0].Media
        $anchors += [pscustomobject]@{ ShowIdentity=$show.Identity; ShowTitle=$show.Title; MovieIdentity=$movie.Identity
            Movie=$movie; MovieDate=$movieDate.ToString('yyyy-MM-dd'); EpisodeIdentity=$episode.Identity
            Episode=$episode; EpisodeDate=$episode.ReleaseDate }
    }
    return @($anchors | Sort-Object MovieDate, MovieIdentity)
}

function Set-PlaylistAnchoredMovieQueue {
    param([object[]]$Queue, [object[]]$Anchors)
    $result = @($Queue)
    foreach ($anchor in $Anchors) {
        $episode = @($result | Where-Object Identity -CEQ $anchor.EpisodeIdentity | Select-Object -First 1)
        $movieExists = @($result | Where-Object Identity -CEQ $anchor.MovieIdentity).Count -gt 0
        if (-not $episode.Count -or $anchor.Episode.Watched) {
            if ($movieExists) { $result = @($result | Where-Object Identity -CNE $anchor.MovieIdentity) }
            continue
        }
        if ($movieExists) { $result = @($result | Where-Object Identity -CNE $anchor.MovieIdentity) }
        $episodeIndex = -1
        for ($i = 0; $i -lt $result.Count; $i++) { if ($result[$i].Identity -eq $anchor.EpisodeIdentity) { $episodeIndex = $i; break } }
        if ($episodeIndex -lt 0) { continue }
        $result = @($result | Select-Object -First ($episodeIndex + 1)) + @($anchor.Movie) + @($result | Select-Object -Skip ($episodeIndex + 1))
    }
    if (@($result.Identity | Select-Object -Unique).Count -ne $result.Count) { throw 'Show/movie anchoring created a duplicate playlist identity.' }
    return $result
}

function Get-PlaylistCadencePlan {
    param([object[]]$Rounds, [int]$EpisodeOffset = 0, [int]$EpisodesPerMovie = 5, [object[]]$Anchors = @())
    $byEpisode = @{}
    foreach ($anchor in $Anchors) {
        if (-not $byEpisode.ContainsKey($anchor.EpisodeIdentity)) { $byEpisode[$anchor.EpisodeIdentity] = @() }
        $byEpisode[$anchor.EpisodeIdentity] += $anchor
    }
    $sinceMovie = $EpisodeOffset
    $regularSlots = 0
    $triggered = @()
    foreach ($round in $Rounds) {
        foreach ($episode in @($round.Episodes)) {
            if ($byEpisode.ContainsKey($episode.Identity)) {
                $triggered += @($byEpisode[$episode.Identity])
                $sinceMovie = 0
                continue
            }
            $sinceMovie++
            if ($sinceMovie -ge $EpisodesPerMovie) { $regularSlots++; $sinceMovie = 0 }
        }
    }
    return [pscustomobject]@{ RegularMovieSlots=$regularSlots; TriggeredAnchors=@($triggered); TrailingEpisodeOffset=$sinceMovie }
}

function Get-PlaylistMovies {
    param([object[]]$Movies, [object[]]$Groups, [int]$Slots, [int]$Seed, [object[]]$Existing = @(), [object[]]$Preferred = @(), [string[]]$ReservedIdentities = @())
    $pool = @($Movies | Where-Object { -not $_.Watched -and $_.Identity -notin $ReservedIdentities } | Sort-Object Identity)
    $byId = @{}; foreach ($m in $pool) { $byId[$m.Identity] = $m }
    $groupByMovie = @{}
    foreach ($g in $Groups) { foreach ($m in $g.Members) {
        if ($groupByMovie.ContainsKey($m.Identity)) { throw 'A movie belongs to multiple scheduling groups; resolve the ambiguity.' }
        $groupByMovie[$m.Identity] = $g
    } }
    [object[]]$result = @($Existing | Where-Object { $null -ne $_ })
    $used = @{}; foreach ($m in $result) { $used[$m.Identity] = $true }
    $random = [Random]::new($Seed)
    $activeGroups = @()
    foreach ($g in $Groups) { if (@($result.Identity | Where-Object { $_ -in $g.Members.Identity }).Count) { $activeGroups += $g } }
    $stop = ''
    while ($true) {
        $pending = @($activeGroups | Where-Object { @($_.Members | Where-Object { -not $used.ContainsKey($_.Identity) -and $byId.ContainsKey($_.Identity) }).Count })
        if ($result.Count -ge $Slots -and -not $pending.Count) { break }
        $next = $null
        if ($pending.Count) {
            $g = $pending[0]
            $positions = @(for ($i = 0; $i -lt $result.Count; $i++) { if ($result[$i].Identity -in $g.Members.Identity) { $i } })
            $gap = if ($positions.Count) { $result.Count - 1 - $positions[-1] } else { $result.Count }
            if ($gap -ge 2) { $next = @($g.Members | Where-Object { -not $used.ContainsKey($_.Identity) -and $byId.ContainsKey($_.Identity) })[0] }
            else {
                # Fillers are unrelated singletons, so filling one group cannot
                # recursively enqueue every other franchise in the library.
                $filler = @($pool | Where-Object { -not $used.ContainsKey($_.Identity) -and -not $groupByMovie.ContainsKey($_.Identity) })
                if (-not $filler.Count) { $stop = 'Not enough unrelated movies to finish the selected group with two-movie spacing.'; break }
                $preferredFiller = @($Preferred | Where-Object { $_.Identity -in $filler.Identity } | Select-Object -First 1)
                $next = if ($preferredFiller.Count) { $byId[$preferredFiller[0].Identity] } else { $filler[$random.Next($filler.Count)] }
            }
        }
        else {
            $choices = @($pool | Where-Object { -not $used.ContainsKey($_.Identity) })
            if (-not $choices.Count) { $stop = 'Not enough unwatched movies for the ready TV rounds.'; break }
            $preferredChoice = @($Preferred | Where-Object { $_.Identity -in $choices.Identity } | Select-Object -First 1)
            $draw = if ($preferredChoice.Count) { $byId[$preferredChoice[0].Identity] } else { $choices[$random.Next($choices.Count)] }
            if ($groupByMovie.ContainsKey($draw.Identity)) {
                $g = $groupByMovie[$draw.Identity]
                $activeGroups += $g
                # Restart at the group's FIRST available entry, not the randomly
                # drawn sequel. Two random movies precede its first entry too.
                continue
            }
            $next = $draw
        }
        $result += $next; $used[$next.Identity] = $true
    }
    return [pscustomobject]@{ Movies = $result; Stop = $stop }
}

function Merge-PlaylistQueue {
    param([object[]]$Rounds, [object[]]$Movies, [int]$EpisodesPerMovie = 5, [int]$EpisodeOffset = 0, [object[]]$MovieAnchors = @())
    $queue = @(); $usedMovies = @{}; $episodeCount = $EpisodeOffset
    $movieById = @{}; foreach ($movie in $Movies) { $movieById[$movie.Identity] = $movie }
    $anchorByEpisode = @{}; $anchoredMovieIds = @{}
    foreach ($anchor in $MovieAnchors) {
        if (-not $anchorByEpisode.ContainsKey($anchor.EpisodeIdentity)) { $anchorByEpisode[$anchor.EpisodeIdentity] = @() }
        $anchorByEpisode[$anchor.EpisodeIdentity] += $anchor
        $anchoredMovieIds[$anchor.MovieIdentity] = $true
    }
    $mi = 0
    foreach ($round in $Rounds) {
        if (@($round.Episodes).Count -gt 25) { throw 'Rotation segment cannot contain more than 25 shows.' }
        for ($i = 0; $i -lt $round.Episodes.Count; $i++) {
            $episode = $round.Episodes[$i]
            $queue += $episode
            if ($anchorByEpisode.ContainsKey($episode.Identity)) {
                foreach ($anchor in @($anchorByEpisode[$episode.Identity] | Sort-Object MovieDate, MovieIdentity)) {
                    if (-not $movieById.ContainsKey($anchor.MovieIdentity)) { throw "Anchored movie '$($anchor.MovieIdentity)' is not in the movie plan." }
                    if ($usedMovies.ContainsKey($anchor.MovieIdentity)) { throw 'An anchored movie would be queued more than once.' }
                    $queue += $movieById[$anchor.MovieIdentity]
                    $usedMovies[$anchor.MovieIdentity] = $true
                }
                $episodeCount = 0
                continue
            }
            $episodeCount++
            if ($episodeCount -ge $EpisodesPerMovie) {
                while ($mi -lt $Movies.Count -and ($anchoredMovieIds.ContainsKey($Movies[$mi].Identity) -or $usedMovies.ContainsKey($Movies[$mi].Identity))) { $mi++ }
                if ($mi -ge $Movies.Count) { throw 'Not enough movies to complete the TV/movie cadence.' }
                $queue += $Movies[$mi]
                $usedMovies[$Movies[$mi].Identity] = $true
                $mi++
                $episodeCount = 0
            }
        }
    }
    while ($mi -lt $Movies.Count) {
        $movie = $Movies[$mi]; $mi++
        if ($anchoredMovieIds.ContainsKey($movie.Identity) -or $usedMovies.ContainsKey($movie.Identity)) { continue }
        $queue += $movie
        $usedMovies[$movie.Identity] = $true
    }
    $unplacedAnchors = @($MovieAnchors | Where-Object { -not $usedMovies.ContainsKey($_.MovieIdentity) })
    if ($unplacedAnchors.Count) { throw 'A reserved show movie could not be placed after its anchor episode.' }
    return $queue
}

function Get-PlaylistSyncOperations {
    param([object[]]$Desired, [object[]]$Current)
    if (@($Desired.Identity | Select-Object -Unique).Count -ne $Desired.Count) { throw 'Desired playlist contains duplicates.' }
    $ops = @()
    foreach ($item in $Current) {
        if ($item.Identity -notin $Desired.Identity) { $ops += [pscustomobject]@{ Kind = 'remove'; Item = $item } }
    }
    foreach ($item in $Desired) {
        if ($item.Identity -notin $Current.Identity) { $ops += [pscustomobject]@{ Kind = 'add'; Item = $item } }
    }
    return $ops
}

function Assert-PlaylistBaseQueuePreserved {
    param([object[]]$BaseQueue, [object[]]$Desired)
    if (@($BaseQueue.Identity | Select-Object -Unique).Count -ne $BaseQueue.Count) {
        throw 'Saved managed queue contains duplicates; explicit review required.'
    }
    $desiredIndex = 0
    foreach ($item in $BaseQueue) {
        while ($desiredIndex -lt $Desired.Count -and $Desired[$desiredIndex].Identity -cne $item.Identity) {
            $desiredIndex++
        }
        if ($desiredIndex -ge $Desired.Count) {
            throw "Queue proposal omitted or reordered saved managed item '$($item.Identity)'; refusing playlist changes."
        }
        $desiredIndex++
    }
    return $true
}

function New-PlaylistContinuationState {
    param([object[]]$Queue, [object[]]$Shows, [object[]]$Replacements,
        [string]$Server, [string]$SourceId, [string]$TargetId)
    if (-not $Queue.Count) { throw 'A continuation needs an existing queue; refusing to invent a new starting point.' }
    if (@($Queue.Identity | Select-Object -Unique).Count -ne $Queue.Count) { throw 'Existing queue contains duplicates; explicit review required.' }
    $cursors = @{}
    foreach ($show in $Shows) {
        $queued = @($Queue | Where-Object { $_.Type -eq 'episode' -and $_.ShowKey -eq $show.Key })
        if ($queued.Count) { $cursors[$show.Identity] = [long](($queued | ForEach-Object { [long]$_.Season * 10000 + $_.Episode } | Measure-Object -Maximum).Maximum) }
    }
    $excluded = @()
    foreach ($pair in $Replacements) {
        $incoming = @($Shows | Where-Object Title -eq $pair.to)
        if ($incoming.Count -eq 1 -and $incoming[0].Key -in $Queue.ShowKey) { $excluded += $pair.from }
        else { $excluded += $pair.to }
    }
    return [pscustomobject]@{ Version = 2; At = (Get-Date).ToString('o'); Server = $Server
        SourceId = $SourceId; TargetId = $TargetId; Queue = @($Queue); BaseQueue = @($Queue)
        Rounds = @(); Movies = @($Queue | Where-Object Type -eq 'movie'); Groups = @()
        Cursors = $cursors; ActiveIds = @($Shows | Where-Object { $_.Title -notin $excluded } | ForEach-Object { $_.Identity })
        CycleConsumed = @(); NextCycleNumber = 1
        DeletionEnabled = $false; Applied = $false }
}

function Get-PlaylistWatchedQueueItems {
    param([object[]]$Queue, [int]$WindowSize = 5)
    if ($WindowSize -lt 1) { return @() }
    return @($Queue | Select-Object -First $WindowSize | Where-Object { $_.Type -in @('episode','movie') -and $_.Watched })
}

function Get-PlaylistWatchedQueueItem {
    param([object[]]$Queue, [int]$WindowSize = 5)
    $items = @(Get-PlaylistWatchedQueueItems -Queue $Queue -WindowSize $WindowSize)
    if ($items.Count) { return $items[0] }
    return $null
}

function Update-PlaylistResultAfterRetirement {
    param($Result, [int]$RetiredCount, [int]$DesiredCount, [int]$MovieCount)
    if ($RetiredCount -lt 0 -or $DesiredCount -lt 0 -or $MovieCount -lt 0) { throw 'Playlist result counts cannot be negative.' }
    $Result.DesiredCount = $DesiredCount
    $Result.RemovesFromCopy += $RetiredCount
    $Result.Movies = $MovieCount
    $Result | Add-Member -NotePropertyName RetiredWatchedItems -NotePropertyValue $RetiredCount -Force
    return $Result
}

function Test-PlaylistPendingRetirementFileMissing {
    param($Transaction, [string[]]$Roots)
    $script:PlaylistRetirementRecoveryDiagnostic = 'transaction flags do not permit recovery'
    if (-not $Transaction -or $Transaction.Status -ne 'Pending' -or $Transaction.Deleted -or $Transaction.QueueUpdated) { return $false }
    $path = [string]$Transaction.Path
    if (-not (Test-PlaylistPathUnderRoots -Path $path -Roots $Roots)) { $script:PlaylistRetirementRecoveryDiagnostic = 'recorded path is outside configured roots'; return $false }
    try {
        $path = [IO.Path]::GetFullPath($path)
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))
        $exists = [IO.File]::Exists($path)
        $script:PlaylistRetirementRecoveryDiagnostic = "volumeReady=$($drive.IsReady); fileExists=$exists"
        return $drive.IsReady -and -not $exists
    }
    catch { $script:PlaylistRetirementRecoveryDiagnostic = $_.Exception.Message; return $false }
}

function Test-PlaylistPathUnderRoots {
    param([string]$Path, [string[]]$Roots)
    if (-not $Path -or -not [IO.Path]::IsPathRooted($Path)) { return $false }
    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        foreach ($configuredRoot in $Roots) {
            $fullRoot = [IO.Path]::GetFullPath([string]$configuredRoot).TrimEnd('\') + '\'
            if ($fullPath.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    catch { return $false }
    return $false
}

function Remove-PlaylistRetirementFile {
    param([string]$Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    if (-not [IO.File]::Exists($fullPath)) { throw 'Retirement file is already missing.' }
    $info = [IO.FileInfo]::new($fullPath)
    if (($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Refusing to retire a reparse-point file.' }
    $bytes = [long]$info.Length
    $originalAttributes = $info.Attributes
    $clearedReadOnly = ($originalAttributes -band [IO.FileAttributes]::ReadOnly) -ne 0
    try {
        if ($clearedReadOnly) { [IO.File]::SetAttributes($fullPath, ($originalAttributes -band (-bnot [IO.FileAttributes]::ReadOnly))) }
        $handle = [IO.FileStream]::new($fullPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
        $handle.Dispose()
        if ([IO.File]::Exists($fullPath)) { throw 'File still exists after DeleteOnClose.' }
        return [pscustomobject]@{ Bytes=$bytes; ReadOnlyCleared=$clearedReadOnly }
    }
    catch {
        if ($clearedReadOnly -and [IO.File]::Exists($fullPath)) {
            try { [IO.File]::SetAttributes($fullPath, $originalAttributes) }
            catch { Write-Warning "Could not restore original file attributes for ${fullPath}: $($_.Exception.Message)" }
        }
        throw
    }
}

function Get-PlaylistPlayingKeys {
    # Everything that identifies what is playing now, paused included: Plex's number, its ids and its files.
    param($Sessions)
    foreach ($video in $Sessions.SelectNodes('Video')) {
        $video.GetAttribute('ratingKey'); $video.GetAttribute('guid')
        foreach ($part in $video.SelectNodes('Media/Part')) { if ($part.GetAttribute('file')) { [IO.Path]::GetFullPath($part.GetAttribute('file')) } }
    }
}

function Test-PlaylistFileInUse {
    # Asks for the same exclusive access a deletion needs, without deleting anything.
    param([string]$Path)
    try { [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None).Dispose(); return $false }
    catch {
        # Sharing violation and lock violation. Anything else is not a program holding the file.
        if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -in 32, 33) { return $true }
        throw
    }
}

function Get-PlaylistFileUsers {
    # The names of the processes that have a file open, as Windows itself knows them.
    param([string]$Path)
    if (-not ('PlaylistFileUsers' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.ComponentModel; using System.Runtime.InteropServices; using System.Text;
public static class PlaylistFileUsers {
    [StructLayout(LayoutKind.Sequential)] struct Unique { public int Id; public System.Runtime.InteropServices.ComTypes.FILETIME Start; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Info {
        public Unique Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string App;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Service;
        public int Type; public uint Status; public uint Session; [MarshalAs(UnmanagedType.Bool)] public bool Restartable; }
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint handle, int flags, StringBuilder key);
    [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint handle);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint handle, uint files, string[] names, uint apps, IntPtr app, uint services, IntPtr service);
    [DllImport("rstrtmgr.dll")] static extern int RmGetList(uint handle, out uint needed, ref uint count, [In, Out] Info[] list, ref uint reasons);
    static void Check(int error) { if (error != 0) throw new Win32Exception(error); }
    public static int[] Find(string path) {
        uint handle; Check(RmStartSession(out handle, 0, new StringBuilder(64)));
        try {
            Check(RmRegisterResources(handle, 1, new[] { path }, 0, IntPtr.Zero, 0, IntPtr.Zero));
            uint needed, count = 64, reasons = 0; var list = new Info[64];
            Check(RmGetList(handle, out needed, ref count, list, ref reasons));
            var ids = new List<int>(); for (int i = 0; i < count; i++) ids.Add(list[i].Process.Id);
            return ids.ToArray();
        } finally { RmEndSession(handle); }
    }
}
'@
    }
    foreach ($id in [PlaylistFileUsers]::Find($Path)) {
        $process = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($process) { $process.ProcessName }
    }
}

function Get-PlaylistRestartObstacle {
    # Why restarting Plex would not free a watched file. Empty when it would. What else is playing is no reason to wait.
    param([string[]]$Users = @(), [string]$ServerPath)
    $others = @($Users | Where-Object { $_ -notin $script:PlaylistPlexProcesses } | Select-Object -Unique)
    if (-not $Users.Count) { return 'an unknown program has it open' }
    if ($others.Count) { return "$($others -join ', ') has it open" }
    if (-not $ServerPath) { return 'Plex has it open, but its server was not found on this computer' }
    return ''
}

$script:PlaylistPlexProcesses = @('Plex Media Server', 'Plex Transcoder', 'Plex Media Scanner', 'Plex Script Host', 'Plex Tuner Service', 'Plex DLNA Server', 'Plex Commercial Skipper')

function Get-PlaylistPlexServerPath {
    return [string](Get-Process -Name 'Plex Media Server' -ErrorAction SilentlyContinue | Select-Object -First 1).Path
}

function Stop-PlaylistPlexServer {
    # Asks it to close first. The other processes go too: a transcoder left behind is what keeps a file open.
    $running = { @(Get-Process -Name $script:PlaylistPlexProcesses -ErrorAction SilentlyContinue) }
    try { [void](& taskkill.exe /IM 'Plex Media Server.exe' 2>&1) } catch { }
    $deadline = (Get-Date).AddSeconds(20)
    while (@(Get-Process -Name 'Plex Media Server' -ErrorAction SilentlyContinue).Count -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    & $running | Stop-Process -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(15)
    while (@(& $running).Count -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
}

function Start-PlaylistPlexServer {
    # Never throws: the caller still has to record what it deleted.
    param([string]$ServerPath, [int]$TimeoutSeconds = 180)
    try {
        if (-not (Get-PlaylistPlexServerPath)) { Start-Process -FilePath $ServerPath }
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            try { if (@((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory')).Count) { Write-Host 'Plex is running again.'; return } } catch { }
        }
        Write-Warning "Plex was started again but did not answer within $TimeoutSeconds seconds."
    }
    catch { Write-Warning "Plex could not be started again: $($_.Exception.Message)" }
}

function Get-PlaylistWatchedFileObstacle {
    # Why a watched file cannot be deleted now. Empty when it can, by restarting Plex if need be.
    param([string]$Path)
    if (-not (Test-PlaylistFileInUse $Path)) { return '' }
    return Get-PlaylistRestartObstacle -Users @(Get-PlaylistFileUsers $Path) -ServerPath (Get-PlaylistPlexServerPath)
}

function Remove-PlaylistWatchedFile {
    # Plex can keep a finished file open. Then it is stopped, the file is deleted, and it is always started again.
    param([string]$Path)
    if (-not (Test-PlaylistFileInUse $Path)) { return Remove-PlaylistRetirementFile -Path $Path }
    $obstacle = Get-PlaylistWatchedFileObstacle $Path
    if ($obstacle) { throw "The file is in use: $obstacle." }
    $server = Get-PlaylistPlexServerPath
    if (-not $server) { throw 'The file is in use and Plex is not running.' }
    Write-Host 'Plex still has the watched file open: stopping Plex to delete it.'
    try {
        Stop-PlaylistPlexServer
        return Remove-PlaylistRetirementFile -Path $Path
    }
    finally { Start-PlaylistPlexServer $server }
}

function Test-PlaylistSourceMatchesAfterRetirements {
    param([object[]]$Original, [object[]]$Current, [string[]]$RetiredIdentities)
    $expected = @($Original | Where-Object { $_.Identity -notin $RetiredIdentities } | ForEach-Object Identity)
    $actual = @($Current | ForEach-Object Identity)
    return ($expected -join '|') -ceq ($actual -join '|')
}

function Replace-PlaylistMissingMovieSlots {
    param([object[]]$Queue, [object[]]$MovieOrder, [string[]]$MissingIdentities, [object[]]$Replacements)
    if ($MissingIdentities.Count -ne $Replacements.Count) { throw 'Each removed filler movie needs exactly one replacement.' }
    $updatedQueue = [object[]]::new($Queue.Count)
    [Array]::Copy($Queue, $updatedQueue, $Queue.Count)
    $updatedMovies = [object[]]::new($MovieOrder.Count)
    [Array]::Copy($MovieOrder, $updatedMovies, $MovieOrder.Count)
    $used = @($updatedQueue.Identity | Where-Object { $_ -notin $MissingIdentities })
    for ($n = 0; $n -lt $MissingIdentities.Count; $n++) {
        $identity = $MissingIdentities[$n]
        $oldQueue = @(for ($i = 0; $i -lt $updatedQueue.Count; $i++) { if ($updatedQueue[$i].Identity -eq $identity -and $updatedQueue[$i].Type -eq 'movie') { $i } })
        $oldMovie = @(for ($i = 0; $i -lt $updatedMovies.Count; $i++) { if ($updatedMovies[$i].Identity -eq $identity) { $i } })
        if ($oldQueue.Count -ne 1 -or $oldMovie.Count -ne 1) { throw "Expected one queue and movie-order slot for $identity." }
        $replacement = $Replacements[$n]
        if ($replacement.Type -ne 'movie' -or $replacement.Watched -or $replacement.Identity -in $used) { throw 'Replacement must be a unique, unwatched movie.' }
        $updatedQueue[$oldQueue[0]] = $replacement
        $updatedMovies[$oldMovie[0]] = $replacement
        $used += $replacement.Identity
    }
    if (@($updatedQueue.Identity | Select-Object -Unique).Count -ne $updatedQueue.Count) { throw 'Movie slot replacement created duplicate queue identities.' }
    return [pscustomobject]@{ Queue = $updatedQueue; Movies = $updatedMovies }
}

function Get-PlaylistManualMovieRemovals {
    # Plex also drops a playlist entry when it loses the file or adds it again under a new
    # key. Only a movie still in the library under its saved key was removed by the user.
    param([object[]]$Queue, [object[]]$Current, [string[]]$RetiredIdentities = @(), [object[]]$Library = @())
    $currentIds = @($Current | ForEach-Object Identity)
    $libraryKeys = @{}; foreach ($item in $Library) { if ($item.Type -eq 'movie') { $libraryKeys[[string]$item.Identity] = [string]$item.Key } }
    return @($Queue | Where-Object {
        $_.Type -eq 'movie' -and $_.Identity -notin $currentIds -and $_.Identity -notin $RetiredIdentities -and
        $libraryKeys[[string]$_.Identity] -ceq [string]$_.Key
    } | ForEach-Object Identity)
}

function Get-PlaylistMovieReplacements {
    param([object[]]$Movies, [object[]]$Groups, [object[]]$MovieOrder, [string[]]$MissingIdentities,
        [string[]]$ReservedIdentities = @(), [int]$Seed)
    if (-not $MissingIdentities.Count) { return @() }
    $available = @($Movies | Where-Object {
        -not $_.Watched -and $_.Identity -notin $ReservedIdentities -and
        $_.Identity -notin $MissingIdentities -and (Test-PlaylistMediaPresent $_)
    })
    $prefix = @()
    $replacements = @()
    for ($i = 0; $i -lt $MovieOrder.Count; $i++) {
        $movie = $MovieOrder[$i]
        if ($movie.Identity -notin $MissingIdentities) {
            $prefix += $movie
            continue
        }
        $futureQueuedIds = @($MovieOrder | Select-Object -Skip ($i + 1) |
            Where-Object { $_.Identity -notin $MissingIdentities } | ForEach-Object Identity)
        $plannerMovies = @($available | Where-Object Identity -notin $futureQueuedIds)
        $plan = Get-PlaylistMovies -Movies $plannerMovies -Groups $Groups -Slots ($prefix.Count + 1) `
            -Seed ($Seed + $replacements.Count) -Existing $prefix -ReservedIdentities $ReservedIdentities
        $next = @($plan.Movies | Select-Object -Skip $prefix.Count -First 1)
        if (-not $next.Count) {
            throw "Could not select a replacement for removed movie slot $($movie.Identity): $($plan.Stop)"
        }
        $replacements += $next[0]
        $prefix += $next[0]
    }
    if ($replacements.Count -ne $MissingIdentities.Count) {
        throw 'A removed movie identity is absent from the saved movie order; no replacement plan was produced.'
    }
    return $replacements
}

function Remove-PlaylistMovieSlot {
    param([object[]]$Queue, [object[]]$MovieOrder, [string]$Identity)
    $queueMatches = @($Queue | Where-Object Identity -CEQ $Identity)
    $movieMatches = @($MovieOrder | Where-Object Identity -CEQ $Identity)
    if ($queueMatches.Count -ne 1 -or $queueMatches[0].Type -ne 'movie' -or $movieMatches.Count -ne 1) {
        throw "Expected one matching movie queue slot for $Identity."
    }
    return [pscustomobject]@{
        Queue = @($Queue | Where-Object Identity -CNE $Identity)
        Movies = @($MovieOrder | Where-Object Identity -CNE $Identity)
    }
}

function Get-PlaylistRetirementCandidate {
    param([object[]]$Current, $State, [string]$Show, [int]$Season, [int]$Episode, [bool]$Confirmed)
    if (-not $Confirmed) { throw 'User confirmation of playlist viewing is required.' }
    if (($Current.Identity -join '|') -cne ($State.Queue.Identity -join '|')) { throw 'Queue changed; no retirement allowed.' }
    $matches = @($Current | Where-Object { $_.Type -eq 'episode' -and $_.Show -ceq $Show -and $_.Season -eq $Season -and $_.Episode -eq $Episode })
    if ($matches.Count -ne 1) { throw 'Expected exactly one matching episode.' }
    $item = $matches[0]
    if ($Current[0].Identity -ne $item.Identity -or $item.Identity -notin $State.BaseQueue.Identity) { throw 'Only the imported queue head can be retired.' }
    if (-not $item.Watched) { throw 'Episode is not watched in Plex.' }
    if (@($item.Paths).Count -ne 1) { throw 'Multiple/unknown media parts require review.' }
    return $item
}

function Merge-PlaylistContinuation {
    param([object[]]$BaseQueue, [object[]]$Rounds, [object[]]$Movies, [object[]]$MovieAnchors = @())
    # Preserve existing relative order, but continue the TV sequence BEFORE the
    # movie-only reserve. A full five-episode block consumes its following movie;
    # a partial block resumes before that movie, carrying its episode count.
    $baseMovies = @($BaseQueue | Where-Object Type -eq 'movie')
    if ($Movies.Count -lt $baseMovies.Count -or
        ((@($Movies | Select-Object -First $baseMovies.Count).Identity -join '|') -cne ($baseMovies.Identity -join '|'))) {
        throw 'Continuation must preserve the existing movie order.'
    }
    $newMovies = @($Movies | Select-Object -Skip $baseMovies.Count)
    $context = Get-PlaylistContinuationContext $BaseQueue
    $availableMovies = @($context.Tail) + $newMovies
    $extension = @(Merge-PlaylistQueue -Rounds $Rounds -Movies $availableMovies -EpisodeOffset $context.Offset -MovieAnchors $MovieAnchors)
    # Never re-add items already in the saved prefix: a show may be promoted as
    # a replacement while stale queue/cursor state still references episodes that
    # remain in BaseQueue. Respect the existing managed order.
    $prefixIds = @{}
    foreach ($item in @($context.Prefix)) { $prefixIds[[string]$item.Identity] = $true }
    $extension = @($extension | Where-Object { -not $prefixIds.ContainsKey([string]$_.Identity) })
    $result = @($context.Prefix) + $extension
    if (@($result.Identity | Select-Object -Unique).Count -ne $result.Count) { throw 'Continuation would re-add an already queued item.' }
    return $result
}

function Get-PlaylistContinuationContext {
    param([object[]]$Queue)
    $lastTv = -1
    for ($i=0; $i -lt $Queue.Count; $i++) { if ($Queue[$i].Type -eq 'episode') { $lastTv=$i } }
    if ($lastTv -lt 0) { return [pscustomobject]@{ Prefix=@($Queue); Tail=@(); Offset=0 } }
    $run = 0
    for ($i=$lastTv; $i -ge 0 -and $Queue[$i].Type -eq 'episode'; $i--) { $run++ }
    $end = $lastTv
    $offset = $run % 5
    if ($offset -eq 0 -and $lastTv+1 -lt $Queue.Count -and $Queue[$lastTv+1].Type -eq 'movie') { $end++ }
    return [pscustomobject]@{ Prefix=@($Queue | Select-Object -First ($end+1)); Tail=@($Queue | Select-Object -Skip ($end+1)); Offset=$offset }
}

function Set-PlaylistMovieCadenceOffset {
    param([object[]]$Queue, [int]$EpisodeOffset, [int]$EpisodesPerMovie = 5)
    if ($EpisodeOffset -lt 0 -or $EpisodeOffset -ge $EpisodesPerMovie) { throw 'EpisodeOffset must be within the cadence interval.' }
    $episodes = @($Queue | Where-Object Type -eq 'episode')
    $movies = @($Queue | Where-Object Type -eq 'movie')
    $scheduled = @()
    $movieIndex = 0
    for ($i = 0; $i -lt $episodes.Count; $i++) {
        $scheduled += $episodes[$i]
        $episodeNumber = $i + 1
        $movieEarned = if ($EpisodeOffset -eq 0) { ($episodeNumber % $EpisodesPerMovie) -eq 0 } else {
            ($episodeNumber -eq $EpisodeOffset) -or ($episodeNumber -gt $EpisodeOffset -and (($episodeNumber - $EpisodeOffset) % $EpisodesPerMovie) -eq 0)
        }
        if ($movieEarned -and $movieIndex -lt $movies.Count) { $scheduled += $movies[$movieIndex]; $movieIndex++ }
    }
    if ($movieIndex -lt $movies.Count) { $scheduled += @($movies | Select-Object -Skip $movieIndex) }
    if (@($scheduled.Identity | Select-Object -Unique).Count -ne $scheduled.Count) { throw 'Cadence adjustment created duplicate playlist identities.' }
    return $scheduled
}

function Repair-PlaylistQueueBeforeBlockedShow {
    param([object[]]$Queue, [object[]]$Shows, [string[]]$ActiveIds, [string]$StopShow,
        [string]$RequiredActiveShow = 'Penn & Teller: Fool Us', [int]$CycleSize = 25, [int]$EpisodesPerMovie = 5)
    $blocker = @($Shows | Where-Object Title -CEQ $StopShow)
    if ($blocker.Count -ne 1) { throw "Expected exactly one rotation show named '$StopShow'." }
    $active = @($Shows | Where-Object Identity -in $ActiveIds | Sort-Object SortTitle, Identity)
    if ($active.Count -ne $CycleSize) { throw "Expected $CycleSize active shows; found $($active.Count)." }
    if (@($active | Where-Object Title -CEQ $RequiredActiveShow).Count -ne 1) {
        throw "Required show '$RequiredActiveShow' is not active; refusing to remove it from the queue."
    }
    $blockIndex = -1
    for ($i = 0; $i -lt $Queue.Count; $i++) {
        if ($Queue[$i].Type -eq 'episode' -and $Queue[$i].ShowKey -eq $blocker[0].Key) { $blockIndex = $i }
    }
    if ($blockIndex -lt 0) { throw "No queued episode found for blocked show '$StopShow'." }
    $blockTvOrdinal = @($Queue | Select-Object -First ($blockIndex + 1) | Where-Object Type -eq 'episode').Count
    $cycleNumber = [int][math]::Floor(($blockTvOrdinal - 1) / $CycleSize) + 1
    $cycleFirstOrdinal = (($cycleNumber - 1) * $CycleSize) + 1
    $tvOrdinal = 0; $cycleStartIndex = -1
    for ($i = 0; $i -le $blockIndex; $i++) {
        if ($Queue[$i].Type -eq 'episode') {
            $tvOrdinal++
            if ($tvOrdinal -eq $cycleFirstOrdinal) { $cycleStartIndex = $i; break }
        }
    }
    if ($cycleStartIndex -lt 0) { throw 'Could not locate the blocked show rotation-cycle start.' }
    $blockerPosition = -1
    for ($i = 0; $i -lt $active.Count; $i++) { if ($active[$i].Identity -eq $blocker[0].Identity) { $blockerPosition = $i; break } }
    if ($blockerPosition -lt 0) { throw "Blocked show '$StopShow' is not active." }

    $prefix = @($Queue | Select-Object -First $cycleStartIndex)
    $cycleItems = @($Queue | Select-Object -Skip $cycleStartIndex -First ($blockIndex - $cycleStartIndex + 1))
    $cycleEpisodes = @($cycleItems | Where-Object Type -eq 'episode')
    $cycleMovies = @($cycleItems | Where-Object Type -eq 'movie')
    $rebuiltCycle = @(); $consumed = @(); $movieIndex = 0
    $tvCount = @($prefix | Where-Object Type -eq 'episode').Count
    for ($i = 0; $i -lt $blockerPosition; $i++) {
        $show = $active[$i]
        $available = @($cycleEpisodes | Where-Object ShowKey -eq $show.Key | Sort-Object Season, Episode)
        if (-not $available.Count) { break }
        $episode = $available[0]
        $rebuiltCycle += $episode
        $tvCount++
        $consumed += $show.Identity
        if (($tvCount % $EpisodesPerMovie) -eq 0) {
            if ($movieIndex -ge $cycleMovies.Count) { throw 'The existing movie cadence is incomplete before the blocked show.' }
            $rebuiltCycle += $cycleMovies[$movieIndex]
            $movieIndex++
        }
    }
    if (-not $consumed.Count) { throw 'No preceding shows could be retained before the blocker.' }
    $rebuilt = @($prefix) + @($rebuiltCycle)

    # Keep Penn & Teller in the rotation and repair episode order at its existing
    # positions; never infer that missing released episodes make it replaceable.
    $pennSlots = @(); $pennItems = @()
    for ($i = 0; $i -lt $rebuilt.Count; $i++) {
        if ($rebuilt[$i].Type -eq 'episode' -and $rebuilt[$i].Show -ceq $RequiredActiveShow) {
            $pennSlots += $i; $pennItems += $rebuilt[$i]
        }
    }
    $pennItems = @($pennItems | Sort-Object Season, Episode)
    for ($i = 0; $i -lt $pennSlots.Count; $i++) { $rebuilt[$pennSlots[$i]] = $pennItems[$i] }

    $cursors = @{}
    foreach ($show in $Shows) {
        $last = @($rebuilt | Where-Object { $_.Type -eq 'episode' -and $_.ShowKey -eq $show.Key } | Sort-Object Season, Episode | Select-Object -Last 1)
        if ($last.Count) { $cursors[$show.Identity] = [long]$last[0].Season * 10000 + [long]$last[0].Episode }
    }
    return [pscustomobject]@{ Queue = $rebuilt; CycleConsumed = @($consumed); Cursors = $cursors; NextCycleNumber = $cycleNumber }
}

function Get-PlaylistEpisodeOffset {
    param([object[]]$Queue)
    $count = 0
    for ($i = $Queue.Count - 1; $i -ge 0 -and $Queue[$i].Type -eq 'episode'; $i--) { $count++ }
    return ($count % 5)
}

function Get-PlaylistCadenceGaps {
    param([object[]]$Queue, [int]$EpisodesPerMovie = 5)
    $items = @($Queue)
    $lastEpisode = -1
    for ($i = 0; $i -lt $items.Count; $i++) {
        if ($items[$i].Type -eq 'episode') { $lastEpisode = $i }
    }
    if ($lastEpisode -lt 0) { return @() }
    $gaps = @()
    $previousMovie = $null
    $previousMoviePosition = 0
    $episodesSinceMovie = 0
    for ($i = 0; $i -le $lastEpisode; $i++) {
        if ($items[$i].Type -eq 'episode') { $episodesSinceMovie++; continue }
        if ($items[$i].Type -ne 'movie') { continue }
        if ($null -ne $previousMovie -and $i -lt $lastEpisode -and $episodesSinceMovie -eq ($EpisodesPerMovie - 1)) {
            $gaps += [pscustomobject]@{ PreviousMovie=$previousMovie; PreviousPosition=$previousMoviePosition
                NextMovie=$items[$i]; NextPosition=($i + 1); EpisodeCount=$episodesSinceMovie }
        }
        $previousMovie = $items[$i]
        $previousMoviePosition = $i + 1
        $episodesSinceMovie = 0
    }
    return $gaps
}

function Fill-PlaylistCadenceGaps {
    param([object[]]$Queue, [object[]]$Shows, [object[]]$Episodes, [hashtable]$Cursors = @{},
        [string[]]$ActiveIds = @(), [hashtable]$TvStatus = @{}, [int]$EpisodesPerMovie = 5,
        [int]$RotationSize = 25, [hashtable]$EpisodeCycles = @{}, [int]$OpenCycle = 0)
    $result = @($Queue)
    $cycleOf = @{}; foreach ($k in $EpisodeCycles.Keys) { $cycleOf[$k] = $EpisodeCycles[$k] }
    $usedIds = @{}
    foreach ($item in $result) { $usedIds[[string]$item.Identity] = $true }
    $showByKey = @{}
    foreach ($show in @($Shows)) { $showByKey[[string]$show.Key] = $show }
    $ordered = @(@($Shows) | Where-Object { -not $ActiveIds.Count -or $_.Identity -in $ActiveIds } | Sort-Object SortTitle, Identity)
    if (-not $ordered.Count) { $ordered = @(@($Shows) | Sort-Object SortTitle, Identity) }
    $sortOf = @{}
    foreach ($show in $ordered) { $sortOf[[string]$show.Identity] = if ($show.SortTitle) { [string]$show.SortTitle } else { [string]$show.Title } }

    # Only genuinely available next episodes may fill a hole: downloaded, unwatched,
    # after the saved cursor, not known-missing or future, and not already queued.
    $available = @{}
    foreach ($show in $ordered) {
        $after = if ($Cursors.ContainsKey($show.Identity)) { [long]$Cursors[$show.Identity] } else { 0 }
        $eps = @(@($Episodes) | Where-Object {
            $_.ShowKey -eq $show.Key -and $_.Season -gt 0 -and -not $_.Watched -and
            ([long]$_.Season * 10000 + [long]$_.Episode) -gt $after
        } | Sort-Object Season, Episode, Key | Group-Object Season, Episode | ForEach-Object { $_.Group[0] })
        $st = $TvStatus[$show.Identity]
        if ($st -and (Get-PlaylistProp $st 'Known' $false)) {
            $missing = @(Get-PlaylistProp $st 'Missing' @())
            if ($missing.Count) {
                $firstMissing = [long](($missing | ForEach-Object { [long]$_.Number } | Measure-Object -Minimum).Minimum)
                $eps = @($eps | Where-Object { ([long]$_.Season * 10000 + [long]$_.Episode) -lt $firstMissing })
            }
            $future = @(Get-PlaylistProp $st 'Future' @())
            if ($future.Count) {
                $futureNumbers = @($future | ForEach-Object { [long]$_.Number })
                $eps = @($eps | Where-Object { ([long]$_.Season * 10000 + [long]$_.Episode) -notin $futureNumbers })
            }
        }
        $available[[string]$show.Identity] = @($eps | Where-Object { -not $usedIds.ContainsKey([string]$_.Identity) })
    }

    # A block is the run of TV episodes between two movies. Its ordinal is the
    # number of movies that precede it, so a RotationSize-show cycle spans
    # RotationSize / EpisodesPerMovie consecutive blocks. Keeping the fill inside
    # one cycle prevents a substitute show from appearing twice in the same cycle.
    $buildBlocks = {
        param([object[]]$Items)
        $list = @(); $cur = @(); $start = -1; $ordinal = 0; $prev = $null
        for ($i = 0; $i -lt $Items.Count; $i++) {
            if ($Items[$i].Type -eq 'movie') {
                if ($cur.Count) {
                    $list += [pscustomobject]@{ Ordinal=$ordinal; Start=$start; End=($start + $cur.Count - 1)
                        Eps=@($cur); PrevMovie=$prev; NextMovie=$Items[$i] }
                }
                $cur = @(); $start = -1; $ordinal++; $prev = $Items[$i]
            } elseif ($Items[$i].Type -eq 'episode') {
                if ($start -lt 0) { $start = $i }
                $cur += $Items[$i]
            }
        }
        if ($cur.Count) {
            $list += [pscustomobject]@{ Ordinal=$ordinal; Start=$start; End=($start + $cur.Count - 1)
                Eps=@($cur); PrevMovie=$prev; NextMovie=$null }
        }
        return $list
    }
    $blocksPerCycle = [math]::Max(1, [int][math]::Ceiling($RotationSize / $EpisodesPerMovie))
    $filled = @(); $unfilled = @(); $skip = @{}; $unfilledKeys = @{}
    for ($pass = 0; $pass -lt ([math]::Max(20, ($RotationSize * 2))); $pass++) {
        $blocks = @(& $buildBlocks $result)
        $short = @()
        foreach ($b in $blocks) {
            if (@($b.Eps).Count -eq ($EpisodesPerMovie - 1)) {
                $key = [string]@($b.Eps)[0].Identity
                if (-not $skip.ContainsKey($key)) { $short += $b }
            }
        }
        if (-not $short.Count) { break }
        $block = $short[0]
        $blockKey = [string]@($block.Eps)[0].Identity
        $cycleIndex = [math]::Floor(($block.Ordinal - 1) / $blocksPerCycle)
        $cycleShowIds = @{}
        foreach ($cb in @($blocks | Where-Object { [math]::Floor(($_.Ordinal - 1) / $blocksPerCycle) -eq $cycleIndex -and $null -ne $_.NextMovie })) {
            foreach ($ep in $cb.Eps) {
                $sh = $showByKey[[string]$ep.ShowKey]
                if ($sh) { $cycleShowIds[[string]$sh.Identity] = $true }
            }
        }
        # Recorded cycles replace the movie-count estimate above, which drifts as
        # watched items leave the head. Only a cycle that is really short is filled,
        # never one that already has all its shows or is still being planned.
        $targetCycle = $null; $cycleFull = $false
        if ($cycleOf.Count) {
            $cycleFull = $true
            foreach ($c in @($block.Eps | ForEach-Object { $cycleOf[[string]$_.Identity] } | Where-Object { $null -ne $_ } | Select-Object -Unique)) {
                if ($c -eq $OpenCycle) { continue }
                $cycleEps = @($result | Where-Object { $_.Type -eq 'episode' -and $cycleOf[[string]$_.Identity] -eq $c })
                if ($cycleEps.Count -ge $RotationSize) { continue }
                $targetCycle = $c; $cycleFull = $false
                $cycleShowIds = @{}
                foreach ($ep in $cycleEps) { $sh = $showByKey[[string]$ep.ShowKey]; if ($sh) { $cycleShowIds[[string]$sh.Identity] = $true } }
                break
            }
        }
        $blockShows = @()
        foreach ($ep in $block.Eps) {
            $sh = $showByKey[[string]$ep.ShowKey]
            if ($sh) { $blockShows += [pscustomobject]@{ Show=$sh; Sort=$sortOf[[string]$sh.Identity] } }
        }
        $blockShows = @($blockShows | Sort-Object Sort)
        $lastShow = if ($blockShows.Count) { $blockShows[-1].Show } else { $null }
        $pick = $null; $pickShow = $null
        if ($lastShow -and -not $cycleFull) {
            $lastPos = -1
            for ($i = 0; $i -lt $ordered.Count; $i++) { if ($ordered[$i].Identity -eq $lastShow.Identity) { $lastPos = $i; break } }
            if ($lastPos -lt 0) { $lastPos = $ordered.Count - 1 }
            # Walk the saved alphabetical rotation from the block's last show and take
            # the first eligible show not already used elsewhere in this cycle.
            for ($k = 1; $k -le $ordered.Count; $k++) {
                $sh = $ordered[($lastPos + $k) % $ordered.Count]
                if ($cycleShowIds.ContainsKey([string]$sh.Identity)) { continue }
                $av = @($available[[string]$sh.Identity] | Where-Object { -not $usedIds.ContainsKey([string]$_.Identity) })
                if (-not $av.Count) { continue }
                $candidate = $av[0]
                $candidateNumber = ([long]$candidate.Season * 10000) + [long]$candidate.Episode
                # A show whose earlier episodes are still queued later in the
                # playlist must not be pulled forward: that would make S01E02
                # play before S01E01. Skip it and try the next rotation show.
                $earlierQueuedLater = $false
                for ($n = [int]$block.Start; $n -lt $result.Count; $n++) {
                    $queued = $result[$n]
                    if ($queued.Type -ne 'episode' -or $queued.ShowKey -ne $sh.Key) { continue }
                    $queuedNumber = ([long]$queued.Season * 10000) + [long]$queued.Episode
                    if ($queuedNumber -lt $candidateNumber) { $earlierQueuedLater = $true; break }
                }
                if ($earlierQueuedLater) { continue }
                $pick = $candidate; $pickShow = $sh; break
            }
        }
        if (-not $pick) {
            $skip[$blockKey] = $true
            if (-not $unfilledKeys.ContainsKey($blockKey)) {
                $unfilledKeys[$blockKey] = $true
                $unfilled += [pscustomobject]@{ PreviousMovie=$block.PrevMovie; NextMovie=$block.NextMovie
                    EpisodeCount=@($block.Eps).Count }
            }
            continue
        }
        # Insert at the alphabetically correct point inside the block so its five
        # shows stay in rotation order, without moving any existing item.
        $pickSort = $sortOf[[string]$pickShow.Identity]
        $insertInBlock = 0
        while ($insertInBlock -lt $blockShows.Count -and [string]::Compare($blockShows[$insertInBlock].Sort, $pickSort, $true) -le 0) { $insertInBlock++ }
        $absIndex = [int]$block.Start + $insertInBlock
        $rebuilt = @()
        for ($i = 0; $i -lt $result.Count; $i++) {
            if ($i -eq $absIndex) { $rebuilt += $pick }
            $rebuilt += $result[$i]
        }
        $result = $rebuilt
        $usedIds[[string]$pick.Identity] = $true
        $available[[string]$pickShow.Identity] = @($available[[string]$pickShow.Identity] |
            Where-Object { [string]$_.Identity -ne [string]$pick.Identity })
        if ($null -ne $targetCycle) { $cycleOf[[string]$pick.Identity] = $targetCycle }
        $filled += [pscustomobject]@{ Episode=$pick; Show=$pickShow; Cycle=$targetCycle
            PreviousMovie=$block.PrevMovie; NextMovie=$block.NextMovie }
    }
    foreach ($block in @(& $buildBlocks $result | Where-Object { @($_.Eps).Count -gt 0 -and @($_.Eps).Count -lt $EpisodesPerMovie -and $null -ne $_.NextMovie })) {
        $key = [string]@($block.Eps)[0].Identity
        if ($unfilledKeys.ContainsKey($key)) { continue }
        $unfilledKeys[$key] = $true
        $unfilled += [pscustomobject]@{ PreviousMovie=$block.PrevMovie; NextMovie=$block.NextMovie
            EpisodeCount=@($block.Eps).Count }
    }
    return [pscustomobject]@{ Queue=$result; Filled=@($filled); Unfilled=@($unfilled) }
}

function Sync-PlaylistCursors {
    # A show's position is its last queued episode. A saved cursor can drift from it when
    # an entry is lost or a show changes places in the roster; a cursor that is ahead skips
    # episodes for good, and one that is behind plans a queued episode again. Deferred
    # episodes still hold their slot. Shows with nothing queued keep their saved cursor.
    param([hashtable]$Cursors, [object[]]$Queue, [object[]]$Shows, [object[]]$Missing = @())
    $result = @{}; foreach ($k in $Cursors.Keys) { $result[$k] = [long]$Cursors[$k] }
    $last = @{}
    foreach ($item in @(@($Queue) + @($Missing) | Where-Object { $_ -and $_.Type -eq 'episode' })) {
        $n = [long]$item.Season * 10000 + [long]$item.Episode
        if ($n -gt [long]$last[[string]$item.ShowKey]) { $last[[string]$item.ShowKey] = $n }
    }
    $queuedKeys = @($Queue | Where-Object { $_.Type -eq 'episode' } | ForEach-Object { [string]$_.ShowKey } | Select-Object -Unique)
    foreach ($show in $Shows) { if ([string]$show.Key -in $queuedKeys) { $result[[string]$show.Identity] = $last[[string]$show.Key] } }
    return $result
}

function Get-PlaylistEpisodeCycles {
    # Which rotation cycle every queued episode belongs to. The saved map is
    # authoritative: counting slots or movies drifts whenever a watched, missing
    # or deleted item leaves the queue. Counting back from the tail is used only
    # once, for a state written before cycles were recorded.
    param([object[]]$Queue, $Saved, [object[]]$Shows, [string[]]$CycleConsumed = @(),
        [int]$NextCycleNumber = 1, [int]$RotationSize = 25, [string[]]$KeepIds = @())
    $savedMap = @{}
    if ($Saved -is [System.Collections.IDictionary]) { foreach ($k in $Saved.Keys) { $savedMap[[string]$k] = [int]$Saved[$k] } }
    elseif ($Saved) { foreach ($p in $Saved.PSObject.Properties) { $savedMap[$p.Name] = [int]$p.Value } }
    $episodes = @($Queue | Where-Object { $_.Type -eq 'episode' })
    $map = @{}
    foreach ($id in $KeepIds) { if ($id -and $savedMap.ContainsKey($id)) { $map[$id] = $savedMap[$id] } }
    $known = 0
    foreach ($e in $episodes) {
        if ($savedMap.ContainsKey([string]$e.Identity)) { $map[[string]$e.Identity] = $savedMap[[string]$e.Identity]; $known++ }
    }
    if (-not $episodes.Count) { return $map }
    if ($known) {
        # An untracked episode (added by a repair script) joins its neighbour.
        $previous = $null
        foreach ($e in $episodes) { if ($map.ContainsKey([string]$e.Identity)) { $previous = $map[[string]$e.Identity]; break } }
        foreach ($e in $episodes) {
            if ($map.ContainsKey([string]$e.Identity)) { $previous = $map[[string]$e.Identity] }
            else { $map[[string]$e.Identity] = $previous }
        }
        return $map
    }
    # A freshly imported manual queue has no known cycles: leave it untracked.
    if ($NextCycleNumber -le 1 -and -not $CycleConsumed.Count) { return $map }
    # The unfinished cycle is the last A-Z run of distinct shows. Read it from the
    # queue, not from CycleConsumed: that follows roster changes, so it can name a
    # show with no episode here or omit one that left the roster after queueing.
    $titleByKey = @{}; foreach ($s in $Shows) { $titleByKey[[string]$s.Key] = [string]$s.SortTitle }
    $titles = @($episodes | ForEach-Object { if ($titleByKey[[string]$_.ShowKey]) { $titleByKey[[string]$_.ShowKey] } else { [string]$_.Show } })
    $i = $episodes.Count - 1
    if ($CycleConsumed.Count) {
        do {
            $map[[string]$episodes[$i].Identity] = $NextCycleNumber
            $i--
        } while ($i -ge 0 -and $titles[$i] -lt $titles[$i + 1])
    }
    $cycle = $NextCycleNumber - 1; $size = 0
    $boundaries = @(if ($i -ge 0 -and $i -lt $episodes.Count - 1) { $i })
    for (; $i -ge 0; $i--) {
        if ($size -eq $RotationSize) { $cycle--; $size = 0; $boundaries += $i }
        $map[[string]$episodes[$i].Identity] = $cycle
        $size++
    }
    # Every boundary must be a real Z-to-A restart. Otherwise the count does not
    # fit this queue; sorting by it would shuffle correct cycles into each other.
    foreach ($at in $boundaries) { if ($titles[$at] -le $titles[$at + 1]) { return @{} } }
    return $map
}

function Repair-PlaylistEpisodeOrder {
    # Enforce the TV order on the WHOLE queue, on every run: each show's episodes
    # ascend, each tracked cycle is alphabetical, and no cycle holds a show twice.
    # Only episodes trade places. Movies keep their exact positions, and nothing is
    # added or removed, so the five-episode cadence and the cursors are unaffected.
    param([object[]]$Queue, [object[]]$Shows, [hashtable]$EpisodeCycles = @{}, [int]$OpenCycle = 0)
    $items = @($Queue)
    $slots = @(for ($i = 0; $i -lt $items.Count; $i++) { if ($items[$i].Type -eq 'episode') { $i } })
    $cycles = @{}; foreach ($k in $EpisodeCycles.Keys) { $cycles[$k] = $EpisodeCycles[$k] }
    $showByKey = @{}; foreach ($s in $Shows) { $showByKey[[string]$s.Key] = $s }
    $number = { param($e) [long]$e.Season * 10000 + [long]$e.Episode }
    $sortTitle = { param($key) $s = $showByKey[[string]$key]; if ($s -and $s.SortTitle) { [string]$s.SortTitle } else { [string]$key } }
    $episodesByShow = @{}
    foreach ($i in $slots) {
        $key = [string]$items[$i].ShowKey
        if (-not $episodesByShow.ContainsKey($key)) { $episodesByShow[$key] = @() }
        $episodesByShow[$key] += $items[$i]
    }
    $tracked = @($slots | Where-Object { -not $cycles.ContainsKey([string]$items[$_].Identity) }).Count -eq 0
    $result = [object[]]::new($items.Count); [Array]::Copy($items, $result, $items.Count)
    $duplicates = @()

    if (-not $tracked) {
        # Cycle boundaries unknown: only episode numbers can be corrected safely.
        foreach ($key in $episodesByShow.Keys) {
            $own = @($slots | Where-Object { [string]$items[$_].ShowKey -eq $key })
            $sorted = @($episodesByShow[$key] | Sort-Object Season, Episode)
            for ($n = 0; $n -lt $own.Count; $n++) { $result[$own[$n]] = $sorted[$n] }
        }
    }
    elseif ($slots.Count) {
        $members = @{}   # cycle -> show keys, one entry per queued episode
        foreach ($i in $slots) {
            $c = [int]$cycles[[string]$items[$i].Identity]
            if (-not $members.ContainsKey($c)) { $members[$c] = @() }
            $members[$c] += [string]$items[$i].ShowKey
        }
        # A show listed twice in a cycle trades one place with a show from the
        # nearest cycle that lacks it. The cycle being watched and the cycle still
        # being planned are left alone: their membership is already committed.
        $first = [int](($members.Keys | Measure-Object -Minimum).Minimum)
        $movable = @($members.Keys | Where-Object { $_ -ne $first -and $_ -ne $OpenCycle } | Sort-Object)
        foreach ($c in $movable) {
            foreach ($key in @($members[$c] | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)) {
                while (@($members[$c] | Where-Object { $_ -eq $key }).Count -gt 1) {
                    $swapped = $false
                    foreach ($d in @($movable | Where-Object { $key -notin $members[$_] } | Sort-Object @{Expression={ [math]::Abs($_ - $c) }}, @{Expression={ $_ }})) {
                        # Prefer the show with most queued episodes: they shift by
                        # one cycle each, instead of delaying a single episode.
                        $partner = @($members[$d] | Where-Object { $_ -notin $members[$c] } | Select-Object -Unique |
                            Sort-Object @{Expression={ @($episodesByShow[$_]).Count };Descending=$true}, @{Expression={ & $sortTitle $_ }}, @{Expression={ $_ }} |
                            Select-Object -First 1)
                        if (-not $partner.Count) { continue }
                        $at = [array]::IndexOf([object[]]$members[$c], $key); $members[$c][$at] = $partner[0]
                        $at = [array]::IndexOf([object[]]$members[$d], $partner[0]); $members[$d][$at] = $key
                        $swapped = $true
                        break
                    }
                    if (-not $swapped) { break }
                }
            }
        }
        foreach ($c in $members.Keys) {
            foreach ($g in @($members[$c] | Group-Object | Where-Object Count -gt 1)) {
                $duplicates += [pscustomobject]@{ Cycle = $c; Show = [string]$episodesByShow[$g.Name][0].Show; Count = $g.Count }
            }
        }
        # Earliest episode goes to the show's earliest cycle.
        $ordered = @()
        foreach ($key in $episodesByShow.Keys) {
            $showCycles = @(foreach ($c in $members.Keys) { foreach ($m in $members[$c]) { if ($m -eq $key) { $c } } }) | Sort-Object
            $showCycles = @($showCycles)
            $sorted = @($episodesByShow[$key] | Sort-Object Season, Episode)
            $identity = if ($showByKey.ContainsKey($key)) { [string]$showByKey[$key].Identity } else { $key }
            for ($n = 0; $n -lt $sorted.Count; $n++) {
                $cycles[[string]$sorted[$n].Identity] = [int]$showCycles[$n]
                $ordered += [pscustomobject]@{ Item = $sorted[$n]; Cycle = [int]$showCycles[$n]; SortTitle = (& $sortTitle $key); ShowId = $identity; Number = (& $number $sorted[$n]) }
            }
        }
        # Same comparison as the planner's roster sort.
        $ordered = @($ordered | Sort-Object Cycle, SortTitle, ShowId, Number)
        for ($n = 0; $n -lt $slots.Count; $n++) { $result[$slots[$n]] = $ordered[$n].Item }
    }
    $moved = @(foreach ($i in $slots) { if ($result[$i].Identity -cne $items[$i].Identity) { $result[$i] } })
    $before = (@($items.Identity) | Sort-Object) -join '|'
    if ($before -cne ((@($result.Identity) | Sort-Object) -join '|')) { throw 'Episode ordering changed playlist membership; refusing to continue.' }
    return [pscustomobject]@{ Queue = $result; EpisodeCycles = $cycles; Moved = $moved; Duplicates = $duplicates; Tracked = $tracked }
}

function Set-PlaylistIntendedItems {
    param([object[]]$Desired, [object[]]$Current)
    if (-not $script:PlaylistApply) { throw 'Playlist writes require -Apply.' }
    if (-not $Desired.Count) { throw 'Refusing an empty managed playlist.' }
    if ($script:ManagedPlaylistId -eq $script:SourcePlaylistId) { throw 'Refusing to edit the original playlist.' }
    $ops = @(Get-PlaylistSyncOperations $Desired $Current)
    foreach ($op in @($ops | Where-Object Kind -eq 'remove')) {
        [void](Invoke-PlaylistPlex ("/playlists/{0}/items/{1}" -f $script:ManagedPlaylistId, $op.Item.PlaylistItemId) 'Delete')
    }
    $toAdd = @{}; foreach ($op in @($ops | Where-Object Kind -eq 'add')) { $toAdd[[string]$op.Item.Identity] = $true }
    $actual = @(Read-ManagedItems $script:ManagedPlaylistId)
    if (@($actual.Identity | Select-Object -Unique).Count -ne $actual.Count) { throw 'Duplicate entries after update; durable intent retained.' }
    for ($i = 0; $i -lt $Desired.Count; $i++) {
        # Plex only adds at the end. Each item is moved to its place before the next is added, or
        # a whole new cycle would stand after the last film while the update runs.
        if ($toAdd.ContainsKey([string]$Desired[$i].Identity)) {
            $server = (Invoke-PlaylistPlex '/identity').GetAttribute('machineIdentifier')
            $uri = "server://$server/com.plexapp.plugins.library/library/metadata/$($Desired[$i].Key)"
            [void](Invoke-PlaylistPlex ("/playlists/{0}/items?uri={1}" -f $script:ManagedPlaylistId, [uri]::EscapeDataString($uri)) 'Put')
            $actual = @(Read-ManagedItems $script:ManagedPlaylistId)
            if (@($actual.Identity | Select-Object -Unique).Count -ne $actual.Count) { throw 'Duplicate entries after update; durable intent retained.' }
        }
        $index = -1
        for ($j = $i; $j -lt $actual.Count; $j++) { if ($actual[$j].Identity -eq $Desired[$i].Identity) { $index = $j; break } }
        if ($index -lt 0) { throw 'An intended item is absent after adding; verification failed.' }
        if ($index -eq $i) { continue }
        $path = "/playlists/$($script:ManagedPlaylistId)/items/$($actual[$index].PlaylistItemId)/move"
        if ($i -gt 0) { $path += '?after=' + $actual[$i - 1].PlaylistItemId }
        [void](Invoke-PlaylistPlex $path 'Put')
        # Do not simulate the server's move in memory. Plex can normalize its
        # underlying positions differently after several edits; use its actual
        # returned order to choose every subsequent playlistItemID/after target.
        $actual = @(Read-ManagedItems $script:ManagedPlaylistId)
        if ($actual[$i].Identity -cne $Desired[$i].Identity) {
            # Some existing Plex lists contain conflicting internal positions:
            # /move returns 200 but does not actually move an adjacent item.
            # Rebuild ONLY playlist references, in one ordered URI, keeping the
            # same playlist ID. Durable intent and snapshots precede this call.
            $server = (Invoke-PlaylistPlex '/identity').GetAttribute('machineIdentifier')
            $uri = "server://$server/com.plexapp.plugins.library/library/metadata/" + ($Desired.Key -join ',')
            [void](Invoke-PlaylistPlex "/playlists/$($script:ManagedPlaylistId)/items" 'Delete')
            [void](Invoke-PlaylistPlex ("/playlists/{0}/items?uri={1}" -f $script:ManagedPlaylistId, [uri]::EscapeDataString($uri)) 'Put')
            break
        }
    }
    $verified = @(Read-ManagedItems $script:ManagedPlaylistId)
    if (($verified.Identity -join '|') -cne ($Desired.Identity -join '|')) { throw 'Verification failed: playlist does not match every intended item in order.' }
    return $true
}

function Add-PlaylistAlert {
    param([string]$Id, [string]$Message)
    $script:PlaylistAlerts[$Id] = $Message
}

# ------------------------------------------- files too slow to play from their drive ----
# Shared by playlist-ready.ps1, which moves them, and the page, which says what is missing.
function Get-ReadySettings {
    param($Config)
    $raw = Get-PlaylistProp $Config 'playlistReady'
    $keep = @{}
    $rawKeep = Get-PlaylistProp $raw 'keepFreeGB'
    if ($rawKeep) { foreach ($p in $rawKeep.PSObject.Properties) { $keep[$p.Name.ToUpperInvariant()] = [double]$p.Value } }
    return [pscustomobject]@{
        Enabled = [bool](Get-PlaylistProp $raw 'enabled' $false)
        Sources = @(Get-PlaylistProp $raw 'sources' @('K:') | ForEach-Object { ([string]$_).ToUpperInvariant() })
        Destinations = @(Get-PlaylistProp $raw 'destinations' @('C:', 'H:', 'D:', 'F:', 'G:') | ForEach-Object { ([string]$_).ToUpperInvariant() })
        Positions = [int](Get-PlaylistProp $raw 'positions' 10)
        LookAhead = [int](Get-PlaylistProp $raw 'lookAhead' 40)
        MinDays = [double](Get-PlaylistProp $raw 'minDaysOnDrive' 40)
        KeepFreeGB = $keep
        MaxHours = [double](Get-PlaylistProp $raw 'maxHours' 10)
    }
}

function Get-ReadyDestination {
    # Where the file would go on each drive that has its library, in order of preference.
    # Free is a table of free bytes; a drive that is not connected is simply not in it.
    param([string]$Path, [long]$Size, [object[]]$Libraries, $Settings, [hashtable]$Free)
    $library = $null; $root = ''
    foreach ($candidate in $Libraries) {
        foreach ($folder in $candidate.roots) {
            if ($Path.StartsWith($folder.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $library = $candidate; $root = $folder.TrimEnd('\') }
        }
    }
    if (-not $library) { return $null }
    $short = $null
    foreach ($letter in $Settings.Destinations) {
        if ($letter -in $Settings.Sources -or -not $Free.ContainsKey($letter)) { continue }
        $target = @($library.roots | Where-Object { $_.Substring(0, 2) -eq $letter } | Select-Object -First 1)
        if (-not $target.Count) { continue }
        $keep = if ($Settings.KeepFreeGB.ContainsKey($letter)) { $Settings.KeepFreeGB[$letter] } else { 1 }
        $missing = [long]($Size + $keep * 1GB - $Free[$letter])
        if ($missing -le 0) {
            return [pscustomobject]@{ Fits = $true; Drive = $letter; Path = (Join-Path $target[0] $Path.Substring($root.Length + 1)); Root = $root; Library = $library.name; Missing = 0L }
        }
        # The first drive is the preferred one, so that is where room is asked for.
        if (-not $short) { $short = [pscustomobject]@{ Fits = $false; Drive = $letter; Path = ''; Root = $root; Library = $library.name; Missing = $missing } }
    }
    return $short
}

function Get-ReadyPlan {
    # Copy: near the top and there is room. Notices: coming up, but there is no room yet.
    # FileInfo returns Size and Days (since it was written to its drive), or nothing.
    param([object[]]$Queue, [object[]]$Libraries, $Settings, [hashtable]$Free, [scriptblock]$FileInfo)
    $copy = @(); $notices = @(); $left = @{}
    foreach ($key in $Free.Keys) { $left[$key] = $Free[$key] }
    $count = [math]::Min($Queue.Count, [math]::Max($Settings.Positions, $Settings.LookAhead))
    for ($i = 0; $i -lt $count; $i++) {
        $item = $Queue[$i]
        if ($item.Watched -or @($item.Paths).Count -ne 1) { continue }
        $path = [string]@($item.Paths)[0]
        if ($path.Length -lt 3 -or $path.Substring(0, 2).ToUpperInvariant() -notin $Settings.Sources) { continue }
        $info = & $FileInfo $path
        if (-not $info -or $info.Days -lt $Settings.MinDays) { continue }
        $target = Get-ReadyDestination -Path $path -Size $info.Size -Libraries $Libraries -Settings $Settings -Free $left
        if (-not $target) { continue }
        $name = if ($item.Type -eq 'episode') { '{0} S{1:00}E{2:00}' -f $item.Show, [int]$item.Season, [int]$item.Episode } else { [string]$item.Title }
        if (-not $target.Fits) {
            $notices += "'$name' is number $($i + 1) in the playlist and too slow to play from $($path.Substring(0, 2)). It needs $([math]::Ceiling($target.Missing / 1GB)) GB more free on $($target.Drive) to be moved there."
            continue
        }
        # Only what is close gets its room set aside.
        if ($i -ge $Settings.Positions) { continue }
        $left[$target.Drive] -= $info.Size
        $copy += [pscustomobject]@{ Position = $i + 1; Name = $name; Item = $item; Source = $path; Size = $info.Size; Target = $target }
    }
    return [pscustomobject]@{ Copy = @($copy); Notices = @($notices) }
}

function Get-ReadyFree {
    # Free bytes per connected destination drive.
    param($Settings)
    $free = @{}
    foreach ($letter in $Settings.Destinations) { try { $drive = [IO.DriveInfo]::new($letter); if ($drive.IsReady) { $free[$letter] = [long]$drive.AvailableFreeSpace } } catch { } }
    return $free
}

function Get-ReadyFileInfo {
    param([string]$Path)
    $file = [IO.FileInfo]::new($Path)
    if ($file.Exists) { [pscustomobject]@{ Size = $file.Length; Days = ((Get-Date) - $file.CreationTime).TotalDays } }
}

function Get-ReadyNotices {
    # What the page says, measured now. Saved is ready.json: only its failed moves are
    # repeated, because the room it asked for may be an hour old.
    param([object[]]$Queue, [object[]]$Libraries, $Settings, $Saved, [hashtable]$Free, [scriptblock]$FileInfo = { param($Path) Get-ReadyFileInfo $Path })
    if (-not $Settings.Enabled) { return }
    # A copy takes all its room when it starts, so its own film would seem to need it again.
    $copying = [string](Get-PlaylistProp $Saved 'Copying' '')
    $busy = if ($copying -and [IO.File]::Exists($copying)) { [IO.Path]::GetFileNameWithoutExtension($copying) } else { '' }
    $lookUp = { param($Path) if (-not $busy -or [IO.Path]::GetFileName($Path) -ne $busy) { & $FileInfo $Path } }.GetNewClosure()
    (Get-ReadyPlan -Queue $Queue -Libraries $Libraries -Settings $Settings -Free $Free -FileInfo $lookUp).Notices
    @(Get-PlaylistProp $Saved 'Notices' @()) | Where-Object { $_ -match ' could not be moved off ' }
}
