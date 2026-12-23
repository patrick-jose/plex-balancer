# Daily review of the JustWatch shows not started yet (playlist-data\justwatch.json) and of the
# movies on its watchlist (justwatch-movies.json). Loaded by playlist-lib.ps1. The page shows a few
# random ones a day to keep or remove; the answers arrive in page-changes.json and are kept for good
# in review.json and review-movies.json. justwatch_sync.py removes from JustWatch what was marked.

function ConvertTo-PlaylistMovieFacts {
    param($Detail)
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $date = [string](Get-PlaylistProp $Detail 'release_date' '')
    $video = @(Get-PlaylistProp (Get-PlaylistProp $Detail 'videos') 'results' @() | Where-Object { $_ -and $_.site -eq 'YouTube' -and $_.type -eq 'Trailer' -and $_.key -match '^[\w-]+$' } | Sort-Object { [string]$_.published_at } | Select-Object -Last 1)
    $credits = Get-PlaylistProp $Detail 'credits'
    $directors = @(Get-PlaylistProp $credits 'crew' @() | Where-Object { $_ -and $_.job -eq 'Director' } | Select-Object -First 2 | ForEach-Object name) -join ' and '
    $cast = @(Get-PlaylistProp $credits 'cast' @() | Where-Object { $_ } | Select-Object -First 3 | ForEach-Object name) -join ', '
    $title = [string]$Detail.title
    $original = if ((Get-PlaylistProp $Detail 'original_language' 'en') -ne 'en') { [string](Get-PlaylistProp $Detail 'original_title' '') } else { '' }
    return [pscustomobject]@{
        Title = $title; Original = $(if ($original -cne $title) { $original } else { '' }); ReleaseDate = $date; Runtime = [int](Get-PlaylistProp $Detail 'runtime' 0)
        Phase = $(if ($date -and $date -le $today) { 'out' } else { 'soon' }); Say = $(if (-not $date) { 'Not out yet, no date' } elseif ($date -gt $today) { "Out $date" } else { '' })
        Genres = (@(Get-PlaylistProp $Detail 'genres' @() | Select-Object -First 3 | ForEach-Object name) -join ', ')
        People = (@($(if ($directors) { "Directed by $directors" }; if ($cast) { "with $cast" }) | Where-Object { $_ }) -join ', ')
        Overview = [string](Get-PlaylistProp $Detail 'overview' ''); Poster = [string](Get-PlaylistProp $Detail 'poster_path' '')
        ImdbId = [string](Get-PlaylistProp $Detail 'imdb_id' ''); Trailer = $(if ($video.Count) { [string]$video[0].key } else { '' })
    }
}

function Get-PlaylistReview {
    # A small random pool is prepared here, so the page needs facts for a few shows only.
    # Shows are the library's shows, or its movies when Kind is movies: TMDb numbers them separately.
    param([string]$ListPath, [string]$StatePath, [string]$ChangesPath, [object[]]$Shows = @(), [int]$PoolSize = 90, [int]$PerRun = 30, [ValidateSet('shows', 'movies')][string]$Kind = 'shows', [string[]]$WatchedIds = @())
    $ofMovies = $Kind -eq 'movies'
    if (-not (Test-Path -LiteralPath $ListPath)) { return $null }
    $list = [IO.File]::ReadAllText($ListPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $listed = @{}; foreach ($show in @($list.$Kind)) { $listed[[string]$show.id] = $show }
    $applied = ''; $choices = @{}; $pool = @(); $before = ''
    if (Test-Path -LiteralPath $StatePath) {
        $before = [IO.File]::ReadAllText($StatePath)
        $saved = $before | ConvertFrom-Json
        $applied = [string]$saved.Applied
        foreach ($choice in @($saved.Choices | Where-Object { $_ })) { $choices[[string]$choice.Id] = $choice }
        $pool = @($saved.Pool | Where-Object { $_ })
    }

    # A damaged file must not lose the review; the page writes it again.
    $events = @()
    if (Test-Path -LiteralPath $ChangesPath) {
        try { $events = @(Get-PlaylistProp ([IO.File]::ReadAllText($ChangesPath, [Text.Encoding]::UTF8) | ConvertFrom-Json) $Kind @() | Where-Object { $_ }) } catch { }
    }
    $events = @($events | Where-Object { [string]$_.at -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$' -and [string]::CompareOrdinal([string]$_.at, $applied) -gt 0 } | Sort-Object { [string]$_.at })
    foreach ($event in $events) {
        $applied = [string]$event.at
        $id = [string]$event.id
        $show = $listed[$id]; $old = $choices[$id]
        if (-not $show -and -not $old) { continue }
        if ($event.choice -eq 'clear') { $choices.Remove($id); continue }
        if ($event.choice -notin 'keep', 'remove', 'later') { continue }
        $known = @($pool | Where-Object { $_.Id -eq $id } | Select-Object -First 1)
        $tmdb = if ($show -and $show.tmdbId) { [string]$show.tmdbId } elseif ($known.Count -and $known[0].TmdbId) { [string]$known[0].TmdbId } elseif ($old) { [string]$old.TmdbId } else { '' }
        $choices[$id] = [pscustomobject]@{
            Id = $id; Title = $(if ($show) { [string]$show.title } else { [string]$old.Title }); Year = $(if ($show) { [int]$show.year } else { [int]$old.Year })
            TmdbId = $tmdb; Choice = [string]$event.choice; Next = [bool]($event.choice -eq 'keep' -and (Get-PlaylistProp $event 'next' $false)); At = $applied
        }
        if ($event.choice -eq 'later') { $pool = @($pool | Where-Object { $_.Id -ne $id }) }
    }
    # Gone from JustWatch, so that removal is finished. A kept show stays kept: it may just have been started.
    foreach ($id in @($choices.Keys)) { if ($choices[$id].Choice -ne 'keep' -and -not $listed.ContainsKey($id)) { $choices.Remove($id) } }

    $decided = { param($Id) $choices.ContainsKey($Id) -and $choices[$Id].Choice -ne 'later' }
    $pool = @($pool | Where-Object { $listed.ContainsKey([string]$_.Id) -and -not (& $decided ([string]$_.Id)) })
    $inPool = @{}; foreach ($entry in $pool) { $inPool[[string]$entry.Id] = $true }
    $want = [math]::Min($PerRun, $PoolSize - $pool.Count)
    $new = @()
    if ($want -gt 0) {
        $open = @($listed.Keys | Where-Object { -not $inPool[$_] -and -not $choices.ContainsKey($_) })
        if ($open.Count) { $new = @($open | Get-Random -Count ([math]::Min($want, $open.Count))) }
        # "Not sure" comes back only after everything else, and never on the same day.
        if ($new.Count -lt $want) {
            $limit = (Get-Date).ToUniversalTime().AddDays(-1).ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
            $new += @($choices.Values | Where-Object { $_.Choice -eq 'later' -and -not $inPool[$_.Id] -and [string]::CompareOrdinal($_.At, $limit) -lt 0 } | Sort-Object At | Select-Object -First ($want - $new.Count) | ForEach-Object Id)
        }
    }
    $stale = @($pool | Where-Object { [datetime]$_.At -lt (Get-Date).AddDays(-7) } | Select-Object -First $PerRun | ForEach-Object Id)
    $failed = 0; $worked = 0
    foreach ($id in @($new) + @($stale)) {
        # Without TMDb there is no point in asking for every show.
        if ($failed -ge 3 -and -not $worked) { break }
        $show = $listed[$id]
        $entry = [pscustomobject]@{ Id = $id; TmdbId = [string]$show.tmdbId; Guess = $false; Facts = $null; At = (Get-Date).ToString('o') }
        try {
            if (-not $entry.TmdbId) {
                $text = "$($show.title) $(if ($show.year) { $show.year })".Trim()
                $entry.TmdbId = [string]$(if ($ofMovies) { Find-PlaylistWantedMovie $text } else { (Find-PlaylistWantedShow $text).Id }); $entry.Guess = [bool]$entry.TmdbId
            }
            if ($entry.TmdbId -and $ofMovies) { $entry.Facts = ConvertTo-PlaylistMovieFacts (Get-PlaylistMetadata "movie/$($entry.TmdbId)?append_to_response=credits,videos") }
            elseif ($entry.TmdbId) { $entry.Facts = ConvertTo-PlaylistShowFacts (Get-PlaylistMetadata "tv/$($entry.TmdbId)?append_to_response=external_ids,videos") }
            $worked++
        }
        catch { $failed++; if (-not $worked -or $inPool[$id]) { continue } }
        if ($inPool[$id]) { $pool = @($pool | ForEach-Object { if ($_.Id -eq $id) { $entry } else { $_ } }) } else { $pool += $entry }
    }

    $state = [ordered]@{ Applied = $applied; Choices = @($choices.Values | Sort-Object Id); Pool = $pool }
    if ((ConvertTo-Json -InputObject $state -Depth 30).Trim() -cne $before.Trim()) { Write-PlaylistJson -Path $StatePath -Value $state }

    $ownedIds = @($Shows | ForEach-Object Ids)
    $items = @(foreach ($entry in $pool) {
        $show = $listed[[string]$entry.Id]
        $item = if ($entry.Facts) { $entry.Facts.PSObject.Copy() } else { [pscustomobject]@{ Title = [string]$show.title; ImdbId = ''; LastAir = ''; ReleaseDate = '' } }
        if (-not $item.ImdbId) { $item.ImdbId = [string]$show.imdbId }
        $extra = @{ Id = [string]$entry.Id; TmdbId = [string]$entry.TmdbId; Guess = [bool]$entry.Guess; Year = [int]$show.year; Path = [string]$show.path; ReleaseDate = $(if ($ofMovies) { $item.ReleaseDate } else { $item.LastAir }); Watched = [bool]($entry.TmdbId -and "tmdb://$($entry.TmdbId)" -in $WatchedIds); InPlex = [bool]($entry.TmdbId -and "tmdb://$($entry.TmdbId)" -in $ownedIds) }
        foreach ($name in $extra.Keys) { $item | Add-Member -NotePropertyName $name -NotePropertyValue $extra[$name] -Force }
        $item
    })
    $kept = @($choices.Values | Where-Object Choice -eq 'keep' | Sort-Object Title)
    $removed = @($choices.Values | Where-Object Choice -eq 'remove' | Sort-Object Title)
    # Written by justwatch_sync.py, once it is set up.
    $sync = $null; $syncPath = Join-Path (Split-Path -Parent $ListPath) $(if ($ofMovies) { 'justwatch-movies-sync.json' } else { 'justwatch-sync.json' })
    if (Test-Path -LiteralPath $syncPath) { try { $sync = [IO.File]::ReadAllText($syncPath) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{
        Kind = $Kind; Sync = $sync; Applied = $applied; Total = $listed.Count; Left = $listed.Count - @($listed.Keys | Where-Object { & $decided $_ }).Count
        Items = $items; Kept = $kept; Removed = $removed; Failed = $failed
        Next = @($kept | Where-Object Next | ForEach-Object { [pscustomobject]@{ Text = "$($_.Title) $(if ($_.Year) { $_.Year })".Trim(); TmdbId = $_.TmdbId; Added = ([string]$_.At).Substring(0, 10) } })
    }
}

function Get-PlaylistReviewSection {
    # The helpers are the page's own script blocks. playlist-review.js shows one card at a time.
    param($Review, [string[]]$ConsideredIds = @(), [scriptblock]$Encode, [scriptblock]$Poster, [scriptblock]$Scores)
    $dot = ' ' + [char]0xB7 + ' '
    $brief = { param($Choices) @($Choices | ForEach-Object { [ordered]@{ id = $_.Id; title = $_.Title; year = $_.Year; next = [bool]$_.Next } }) }
    $ofMovies = $Review.Kind -eq 'movies'
    $id = if ($ofMovies) { 'movie-review' } else { 'review' }
    $data = [ordered]@{ applied = $Review.Applied; left = $Review.Left; kept = @(& $brief $Review.Kept); removed = @(& $brief $Review.Removed) }
    if (-not $ofMovies) { $data.script = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'justwatch-export.js'), [Text.Encoding]::UTF8) }
    $json = (ConvertTo-Json -InputObject $data -Depth 5 -Compress).Replace('<', '\u003c')
    # justwatch_sync.py waits 4 hours after an error. A refused sign-in needs the user instead.
    $problem = [string](Get-PlaylistProp $Review.Sync 'Error' ''); $tried = ''; $retry = 'It tries again about 4 hours after the error.'
    if ($problem) {
        $attempt = Get-PlaylistProp $Review.Sync 'LastAttempt' ''
        $stamp = { param($Time) $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
        if ($attempt) { try { $tried = & $stamp ([datetime]$attempt); $retry = "It tries again on the first hourly run after $(& $stamp ([datetime]$attempt).AddHours(4))." } catch { } }
        if ($problem.Contains('-Setup')) { $retry = 'Trying again cannot fix this: run justwatch-sync.ps1 -Setup, then the next hourly run syncs again.' }
    }
    $warning = if ($problem) { "<p class=`"sync-warning`" role=`"alert`">JustWatch sync is failing. $(& $Encode $retry)</p>" } else { '' }
    $html = @("<section id=`"$id`" class=`"review-box`" data-kind=`"$($Review.Kind)`" hidden><div class=`"head`"><p id=`"$id-count`" role=`"status`"></p><progress id=`"$id-day`" class=`"review-day`" " + 'max="15" value="0" aria-label="Reviewed today"></progress>' + $warning + '</div>')
    $html += '<ul class="review">'
    foreach ($item in $Review.Items) {
        $facts = ''; $length = ''; $state = ''; $people = ''
        $year = if ($ofMovies -and $item.ReleaseDate) { $item.ReleaseDate.Substring(0, 4) } elseif ($item.Year) { [string]$item.Year } else { '' }
        if ($ofMovies) {
            $facts = @(@($year, (Get-PlaylistProp $item 'Genres' '')) | Where-Object { $_ }) -join $dot
            $minutes = [int](Get-PlaylistProp $item 'Runtime' 0)
            if ($minutes) { $length = '{0}h{1:00}' -f [math]::Floor($minutes / 60), ($minutes % 60) }
            $people = [string](Get-PlaylistProp $item 'People' '')
            if ($people) { $people = "<p class=`"facts`">$(& $Encode $people)</p>" }
            if (Get-PlaylistProp $item 'Say' '') { $state = "<span class=`"phase`" data-phase=`"soon`">$(& $Encode $item.Say)</span>" }
        }
        elseif (Get-PlaylistProp $item 'Phase' '') {
            $years = $item.FirstYear
            if ($item.Phase -in 'finished', 'canceled' -and $item.LastAir -and $item.LastAir.Substring(0, 4) -ne $years) { $years += [char]0x2013 + $item.LastAir.Substring(0, 4) }
            $facts = @(@($years, $item.Genres, $item.Network) | Where-Object { $_ }) -join $dot
            $hours = if ($item.Minutes -and $item.Episodes) { [math]::Max(1, [math]::Round($item.Minutes * $item.Episodes / 60)) } else { 0 }
            $length = @($(if ($item.Seasons) { "$($item.Seasons) season$(if ($item.Seasons -ne 1) { 's' })"; "$($item.Episodes) episode$(if ($item.Episodes -ne 1) { 's' })" }; if ($hours) { "about $hours h" }) | Where-Object { $_ }) -join $dot
            $state = "<span class=`"phase`" data-phase=`"$($item.Phase)`">$(& $Encode $(if ($item.Phase -eq 'open') { 'Not ended, no new season yet' } else { $item.Say }))</span>"
        }
        else { $facts = $year }
        $known = if ($item.InPlex) { 'Already in your Plex library' } elseif ($item.Watched) { 'You watched it on Plex' } elseif ($item.TmdbId -and $item.TmdbId -in $ConsideredIds) { if ($ofMovies) { 'Already in your download list' } else { 'Already in Shows to consider' } } else { '' }
        $image = [string](Get-PlaylistProp $item 'Poster' '')
        $glow = if ($image -match '^/[\w.-]+$') { " style=`"--poster:url('https://image.tmdb.org/t/p/w92$image')`"" } else { '' }
        $html += "<li class=`"cand`" data-review=`"$(& $Encode $item.Id)`" tabindex=`"-1`" hidden data-year=`"$year`"$(if ($ofMovies -and $known) { ' data-known' })$glow><div class=`"thumb`">$(& $Poster $image $item.Title 'w342')</div><div class=`"what`"><h3 class=`"title`">$(& $Encode $item.Title)</h3>"
        if (Get-PlaylistProp $item 'Original' '') { $html += "<span class=`"original`" dir=`"auto`">$(& $Encode $item.Original)</span>" }
        $html += "<p class=`"facts`">$(& $Encode $facts)</p><p class=`"facts`">$(& $Encode $length)</p>$people<div class=`"line`">$(& $Scores (Get-PlaylistProp $item 'Rating') $item.Title)$state</div>"
        if ($known) { $html += "<p class=`"known`">$known</p>" }
        if ($item.Guess) { $html += '<p class="facts">JustWatch gives no exact match, so these details were found by title.</p>' }
        $plot = [string](Get-PlaylistProp $item 'Overview' '')
        $html += "<p class=`"plot`" title=`"$(& $Encode $plot)`">$(& $Encode $(if ($plot) { $plot } else { 'No description available.' }))</p>"
        $links = ''
        if (Get-PlaylistProp $item 'Trailer' '') { $links += "<a href=`"https://www.youtube.com/watch?v=$(& $Encode $item.Trailer)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"go`">Trailer</a>" }
        if ($item.Path -match '^/[\w/%.-]+$') { $links += "<a href=`"https://www.justwatch.com$($item.Path)`" target=`"_blank`" rel=`"noopener noreferrer`" class=`"go`">JustWatch</a>" }
        $html += "<div class=`"acts choose`"></div><div class=`"acts links`">$links</div></div></li>"
    }
    $html += "</ul><div id=`"$id-done`" class=`"review-done`" tabindex=`"-1`" hidden>" + '<strong></strong><p></p><button type="button">Continue reviewing</button></div>'
    $html += "<p class=`"review-keys`"><button type=`"button`" class=`"drop`" id=`"$id-undo`" hidden>Undo</button><span class=`"date`">Keys: K keep, $(if ($ofMovies) { 'D add to downloads' } else { 'C consider next' }), R remove, N not sure, U undo</span></p>"
    $html += "<div class=`"review-lists`"><details id=`"$id-kept`">" + '<summary><strong>Kept</strong><span class="date"></span></summary><ul class="rows"></ul></details>'
    $byHand = 'Copy the cleanup, open your signed-in JustWatch list, press F12, paste it in the Console and press Enter. It asks how many to remove, then saves a fresh list that the next hourly run reads.'
    $about = if ($problem) {
        "Automatic removal failed$(if ($tried) { " on $tried" }): $($problem.TrimEnd('.')). $retry Your answers are saved." + $(if (-not $ofMovies) { " Meanwhile, by hand: $byHand" })
    }
    elseif ($Review.Sync) {
        $last = ([string](Get-PlaylistProp $Review.Sync 'LastSuccess' '')) -replace 'T(\d\d:\d\d).*', ' $1'
        'They are removed from JustWatch by themselves, on the next hourly run after your answer. Until then you can change your mind here. If JustWatch returns an error, it tries again about 4 hours later. ' + $(if ($last) { "Last synced: $last." } else { 'The first sync has not run yet.' })
    }
    elseif ($ofMovies) { 'They are removed from JustWatch by themselves once justwatch-sync.ps1 -Setup has saved your sign-in.' }
    else { "These are still on JustWatch. $byHand" }
    $manual = if ($Review.Sync -and -not $problem) { ' hidden' } else { '' }
    $html += "<details id=`"$id-removed`"><summary><strong>Waiting to leave JustWatch</strong><span class=`"date`"></span></summary><p class=`"facts`">$(& $Encode $about)</p>"
    # The script to paste by hand only knows the shows.
    if (-not $ofMovies) { $html[-1] += "<p$manual>" + '<button type="button" class="drop" id="review-copy">Copy JustWatch cleanup</button> <span class="date" role="status"></span></p>' }
    $html += '<ul class="rows"></ul></details></div>'
    return ($html -join "`n") + "<script type=`"application/json`" id=`"$id-data`">$json</script></section>"
}

$script:PlaylistReviewStyle = @'

.review-tabs { display: flex; gap: 10px; margin-bottom: 20px; }
.review-tabs button { min-height: 44px; padding: 8px 24px; border-color: color-mix(in srgb, var(--tint) 45%, var(--bg)); border-radius: 22px; color: var(--muted); font: inherit; font-weight: 600; cursor: pointer; }
.review-tabs button:hover { color: var(--text); border-color: var(--tint); }
.review-tabs [aria-pressed=true] { background: color-mix(in srgb, var(--tint) 40%, var(--bg)); border-color: var(--tint); color: var(--text); }
.review-tabs span { margin-left: 10px; font-weight: 400; }
.review-tabs ~ .review-box > .head { margin-top: 0; }
.head .sync-warning { flex-basis: 100%; color: var(--accent); font-weight: 600; }
.review-day { width: 200px; height: 12px; margin-left: auto; accent-color: var(--fill); }
.review { max-width: 900px; margin: 0 auto; }
.review .cand { min-height: 420px; }
.review .cand:focus, .review-done:focus { outline: none; }
.review .plot { -webkit-line-clamp: 5; }
.known { margin-top: 12px !important; color: #ffcf66; font-weight: 600; }
.review .choose button { margin-left: 0; padding: 8px 20px; border-color: var(--line); border-radius: 20px; background: rgb(255 255 255 / .14); color: var(--text); font-weight: 600; }
.review .choose button:hover { background: rgb(255 255 255 / .26); }
.review .choose button[data-choice=keep] { background: #ffcf66; color: #1a1300; }
.review .choose button[data-choice=keep]:hover { background: #ffdf99; }
.review .choose button[data-choice=remove]:hover { background: #b3362f; }
.review .links { margin-top: 0; padding-top: 12px; }
.review .links .go { background: none; padding: 0 12px 0 0; font-weight: 400; text-decoration: underline; }
.review-done { max-width: 900px; margin: 0 auto; padding: 40px 24px; background: var(--card); border: 1px solid var(--line); border-radius: 16px; text-align: center; }
.review-done strong { font: 600 25px/1.2 Bahnschrift, "Segoe UI", system-ui, sans-serif; }
.review-done p { margin: 8px 0 16px; color: var(--muted); }
.review-done button { min-height: 52px; padding: 10px 32px; border: 0; border-radius: 26px; background: var(--fill); color: var(--on); font: inherit; font-size: 18px; font-weight: 600; cursor: pointer; }
.review-keys { display: flex; align-items: center; justify-content: space-between; gap: 16px; max-width: 900px; min-height: 36px; margin: 12px auto 24px; }
.review-keys .date { margin-left: auto; }
.review-box .rows { max-height: 480px; overflow-y: auto; }
.review-box .rows li { grid-template-columns: minmax(0, 1fr) auto; }
.review-box .rows .acts { margin: 0; padding: 0; justify-content: flex-end; }
/* Wide screen: a large card, with both lists beside it instead of below. */
@media (min-width: 1700px) {
  .review-box:not([hidden]) { display: grid; grid-template-columns: minmax(0, 3fr) minmax(0, 2fr); grid-template-rows: auto auto auto 1fr; column-gap: 48px; }
  .review-box > .head { grid-column: 1 / -1; }
  .review-day { width: 480px; height: 16px; }
  .review, .review-done, .review-keys { grid-column: 1; width: 100%; max-width: none; margin-left: 0; margin-right: 0; }
  .review .cand { grid-template-columns: 400px minmax(0, 1fr); gap: 48px; min-height: 672px; padding: 36px; }
  .review .cand h3 { font-size: 40px; }
  .review .facts, .review .phase { font-size: 18px; }
  .review .scores { font-size: 22px; }
  .review .scores img { width: 24px; height: 24px; }
  .review .scores i { font-size: 14px; }
  .review .cand .plot { margin-top: 24px; font-size: 20px; -webkit-line-clamp: 8; }
  .review .choose button { min-height: 52px; padding: 10px 32px; border-radius: 26px; font-size: 18px; }
  .review .links .go { font-size: 16px; }
  .review-done { display: grid; align-content: center; justify-items: center; min-height: 672px; }
  .review-lists { grid-column: 2; grid-row: 2 / span 3; }
  .review-lists details:first-child { border-top: 0; }
  .review-lists details:first-child summary { padding-top: 0; }
  .review-box .rows { max-height: 300px; scrollbar-width: thin; }
}
@media (max-width: 620px) { .review .cand { grid-template-columns: 96px minmax(0, 1fr); gap: 16px; padding: 16px; } .review-keys .date { display: none; } }
'@
