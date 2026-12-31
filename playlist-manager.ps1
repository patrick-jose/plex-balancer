# Managed playlist maintenance. Preview by default; -Apply edits only the named
# copy. Watched-head file retirement is opt-in via playlist.config.json.
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$DataDirectory,
    [switch]$Apply,
    [switch]$RecoverOnly,
    [Alias('RetireOneWatchedHead','RetireOneWatchedEpisode')][switch]$RetireOneWatchedItem,
    [switch]$RetireWatchedItems,
    [string]$RepairCycleStopBeforeShow,
    [int]$MovieCadenceEpisodeOffset = -1
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'playlist-lib.ps1')
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'playlist.config.json' }
if (-not (Test-Path -LiteralPath $ConfigPath)) { throw 'Create playlist.config.json from playlist.config.example.json first.' }
$script:PlaylistCfg = [IO.File]::ReadAllText($ConfigPath) | ConvertFrom-Json
$script:WatchedRetirementWindow = [int](Get-PlaylistProp $script:PlaylistCfg 'watchedRetirementWindow' 5)
if ($script:WatchedRetirementWindow -lt 1) { throw 'watchedRetirementWindow must be a positive queue-position count.' }
$script:PlaylistBase = ([string]$script:PlaylistCfg.serverUrl).TrimEnd('/')
$serverUri = [uri]$script:PlaylistBase
if ($serverUri.Scheme -notin @('http','https') -or $serverUri.UserInfo -or $serverUri.Query) { throw 'Invalid Plex server URL.' }
if ($script:PlaylistCfg.sourcePlaylist -ceq $script:PlaylistCfg.managedPlaylist) { throw 'Source and managed playlists must be different.' }
if ([int]$script:PlaylistCfg.rotationSize -ne 25 -or [int]$script:PlaylistCfg.episodesPerMovie -ne 5) { throw 'This manager implements 25 shows and five episodes per movie.' }
$token = $env:PLEX_TOKEN
if (-not $token) { $token = (Get-ItemProperty 'HKCU:\Software\Plex, Inc.\Plex Media Server' -ErrorAction SilentlyContinue).PlexOnlineToken }
if (-not $token) { throw 'No Plex token available.' }
$script:PlaylistHeaders = @{ 'X-Plex-Token' = $token; Accept = 'application/xml' }
$script:PlaylistApply = [bool]$Apply
$script:PlaylistAlerts = @{}
$script:PlaylistData = if ($DataDirectory) { [IO.Path]::GetFullPath($DataDirectory) } else { Join-Path $PSScriptRoot 'playlist-data' }
$script:MissingLedgerLabel = [string](Get-PlaylistProp $script:PlaylistCfg 'missingMediaLedgerPath' 'LIBRARY-MISSING-DETAILS.md')
if ($RetireOneWatchedItem -and (-not $Apply -or -not $RecoverOnly)) { throw '-RetireOneWatchedItem requires both -Apply and -RecoverOnly.' }
if ($RetireOneWatchedItem -and -not (Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false)) { throw '-RetireOneWatchedItem requires watchedFileDeletion=true in playlist.config.json.' }
if ($RetireWatchedItems -and (-not $Apply -or -not $RecoverOnly)) { throw '-RetireWatchedItems requires both -Apply and -RecoverOnly.' }
if ($RetireWatchedItems -and -not (Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false)) { throw '-RetireWatchedItems requires watchedFileDeletion=true in playlist.config.json.' }
if ($RetireWatchedItems -and $RetireOneWatchedItem) { throw 'Choose either -RetireWatchedItems or -RetireOneWatchedItem, not both.' }
[void][IO.Directory]::CreateDirectory($script:PlaylistData)
$statePath = Join-Path $script:PlaylistData 'state.json'
$mutex = [Threading.Mutex]::new($false, 'Global\PlexBalancer')
$held = $false
try {
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (-not $held) { throw 'A balancer/reconcile/playlist run is active. Retry after it finishes.' }

    function Read-ManagedLibrary {
        $result = [System.Collections.Generic.List[object]]::new()
        foreach ($section in $script:PlaylistSections) {
            $id = $section.GetAttribute('key'); $type = $section.GetAttribute('type')
            if ($type -notin @('show','movie')) { continue }
            $kind = if ($type -eq 'show') { 4 } else { 1 }
            foreach ($node in @(Get-PlaylistPlexItems "/library/sections/$id/all?type=$kind&includeGuids=1")) {
                $result.Add((Convert-PlaylistMedia $node $id))
            }
        }
        return @($result.ToArray())
    }

    function Read-ManagedShows {
        $result = @()
        foreach ($s in @($script:PlaylistSections | Where-Object { $_.GetAttribute('type') -eq 'show' })) {
            foreach ($node in @(Get-PlaylistPlexItems ("/library/sections/{0}/all?type=2&includeGuids=1" -f $s.GetAttribute('key')) 'Directory')) {
                $result += Convert-PlaylistMedia $node $s.GetAttribute('key')
            }
        }
        return $result
    }

    function Read-ManagedItems {
        param([string]$Id)
        @(Get-PlaylistPlexItems "/playlists/$Id/items?includeGuids=1" | ForEach-Object { Convert-PlaylistMedia $_ })
    }

    function Wait-PlaylistScan {
        # True when Plex is not scanning any library.
        $deadline = (Get-Date).AddSeconds([int]$script:PlaylistCfg.scanTimeoutSeconds)
        while ($true) {
            $busy = @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory') | Where-Object { $_.GetAttribute('refreshing') -in @('1','true') })
            if (-not $busy.Count) { return $true }
            if ((Get-Date) -ge $deadline) { return $false }
            Start-Sleep -Seconds 2
        }
    }

    function Update-PlaylistLibrarySection {
        param([string]$SectionId)
        $sectionsNow = @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory'))
        $section = @($sectionsNow | Where-Object { $_.GetAttribute('key') -eq $SectionId })
        if ($section.Count -ne 1) { return $false }
        # Scanning without one of its drives would make Plex forget everything on that drive.
        foreach ($location in $section[0].SelectNodes('Location')) {
            $root = [IO.Path]::GetPathRoot($location.GetAttribute('path'))
            try { $ready = [IO.DriveInfo]::new($root).IsReady } catch { $ready = $false }
            if (-not $ready) {
                Add-PlaylistAlert "library-drive-$root" "The Plex library was not updated: drive $root is not connected."
                return $false
            }
        }
        if ($section[0].GetAttribute('refreshing') -notin @('1','true')) {
            [void](Invoke-PlaylistPlex ("/library/sections/{0}/refresh" -f $SectionId))
        }
        $deadline = (Get-Date).AddSeconds([int]$script:PlaylistCfg.scanTimeoutSeconds)
        Start-Sleep -Seconds 2
        do {
            $sectionsNow = @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory'))
            $scanning = @($sectionsNow | Where-Object { $_.GetAttribute('key') -eq $SectionId -and $_.GetAttribute('refreshing') -in @('1','true') }).Count -gt 0
            if ($scanning) { Start-Sleep -Seconds 2 }
        } while ($scanning -and (Get-Date) -lt $deadline)
        return (-not $scanning)
    }

    function Invoke-AutomaticRetirement {
        param([object[]]$Desired, $State, [string]$StatePath, [string]$DataDirectory, [int]$WatchedWindow = 5, [switch]$RetryExistingOnly, [switch]$SingleHeadOnly)
        $mainCfg = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'config.json')) | ConvertFrom-Json
        $removed = 0; $playing = @{}
        # Freeze eligibility to the initial bounded window. Removing an item
        # must not pull queue positions beyond the window into this same run.
        $eligibleRetirementIds = @(Get-PlaylistWatchedQueueItems -Queue $Desired -WindowSize $WatchedWindow | ForEach-Object Identity)
        while ($true) {
            if ($Desired.Count -eq 0) { break }
            $head = @($Desired | Where-Object { $_.Identity -in $eligibleRetirementIds -and $_.Type -in @('episode','movie') -and $_.Watched } | Select-Object -First 1)
            if (-not $head.Count) { break }
            $head = $head[0]
            $transactionPath = Join-Path $DataDirectory ('retirement-' + $head.Key + '.json')
            if ($RetryExistingOnly -and -not (Test-Path -LiteralPath $transactionPath)) { break }
            if (@($head.Paths).Count -ne 1) { Write-Warning "Watched item has multiple/unknown paths, skipping retirement"; break }
        $path = [IO.Path]::GetFullPath($head.Paths[0])
        $retirementRoots = @($mainCfg.libraries | ForEach-Object { $_.roots })
            if (-not (Test-PlaylistPathUnderRoots -Path $path -Roots $retirementRoots) -or -not [IO.File]::Exists($path)) { Write-Warning "Watched item file missing or outside managed roots, skipping retirement"; break }
            if (([IO.FileInfo]::new($path).Attributes -band [IO.FileAttributes]::ReparsePoint)) { Write-Warning "Watched item is a reparse point, skipping retirement"; break }
            if ($head.Type -eq 'movie' -and @($State.Movies | Where-Object Identity -CEQ $head.Identity).Count -ne 1) { throw "Watched movie $($head.Identity) is not present exactly once in saved movie order; no media deleted." }
            $bytes = ([IO.FileInfo]::new($path)).Length
            # Verify the managed queue still has the exact intended order before
            # any destructive action; the watched item must still be queued.
            $remaining = @(Read-ManagedItems $script:ManagedPlaylistId)
        if (($remaining.Identity -join '|') -cne ($Desired.Identity -join '|')) { throw 'Managed playlist changed before watched-episode retirement; no media deleted.' }
            # A file being watched is never deleted, nor its playback stopped. What plays now stays out of the
            # whole run: restarting Plex for another file ends its session, but not the viewing.
            foreach ($key in @(Get-PlaylistPlayingKeys (Invoke-PlaylistPlex '/status/sessions'))) { $playing[$key] = $true }
            if (@(@($head.Key) + @($head.Ids) + @($path) | Where-Object { $_ -and $playing.ContainsKey([string]$_) }).Count) {
                Write-Host "Still being watched, not deleted: $path"
                $eligibleRetirementIds = @($eligibleRetirementIds | Where-Object { $_ -cne $head.Identity })
                continue
            }
            # Checked before anything is recorded, so that waiting for a file never blocks the next run.
            $obstacle = Get-PlaylistWatchedFileObstacle $path
            if ($obstacle) { Write-Warning "Watched file not deleted yet, the next run tries again: $obstacle. $path"; $eligibleRetirementIds = @($eligibleRetirementIds | Where-Object { $_ -cne $head.Identity }); continue }

            if (Test-Path -LiteralPath $transactionPath) {
                $transaction = [IO.File]::ReadAllText($transactionPath) | ConvertFrom-Json
                if ($transaction.Status -ne 'Pending' -or $transaction.Deleted -or $transaction.QueueUpdated -or
                    $transaction.Item.Identity -cne $head.Identity -or [IO.Path]::GetFullPath([string]$transaction.Path) -cne $path) {
                    throw "Retirement transaction already exists for $($head.Key) with different or unsafe state; inspect before retrying."
                }
                if (-not $transaction.Bytes) { $transaction.Bytes = $bytes }
            }
            else {
                $transaction = [pscustomobject]@{ At=(Get-Date).ToString('o'); Item=$head; Path=$path; Bytes=$bytes
                    Reason='Automatic retirement: Plex-watched managed-playlist item; no active session; torrent check omitted by user policy'
                    Status='Pending'; Deleted=$false; QueueUpdated=$false }
                Write-PlaylistJson (Get-PlaylistBackupPath $DataDirectory 'playlist-before-latest-retirement.json') $State
                Write-PlaylistJson $transactionPath $transaction
            }
            try {
                [void](Remove-PlaylistWatchedFile -Path $path)
            }
            catch {
                throw ("Watched-item retirement failed for " + $path + ": " + $_.Exception.Message + "; transaction retained for inspection.")
            }
            $transaction.Deleted = $true; $transaction.Status = 'FileDeleted'
            Write-PlaylistJson $transactionPath $transaction
            $itemLabel = if ($head.Type -eq 'movie') { $head.Title } else { "$($head.Show) S$($head.Season)E$($head.Episode) - $($head.Title)" }
            Write-Host "Auto-retired watched item: $itemLabel ($([math]::Round($bytes/1GB,2)) GB)"
            $removed++
            # Persist the tombstone before repairing the playlist so an
            # interrupted update cannot reintroduce media that was deleted.
            if ($head.Type -eq 'movie') {
                $movieRemoval = Remove-PlaylistMovieSlot -Queue $Desired -MovieOrder @($State.Movies) -Identity $head.Identity
                $Desired = @($movieRemoval.Queue)
                $State.Movies = @($movieRemoval.Movies)
            }
            else { $Desired = @($Desired | Where-Object { $_.Identity -cne $head.Identity }) }
            $State.Queue = $Desired
            $State.BaseQueue = @($State.BaseQueue | Where-Object Identity -ne $head.Identity)
            $State | Add-Member -NotePropertyName Retired -NotePropertyValue (@(Get-PlaylistProp $State 'Retired' @()) + $transaction) -Force
            $State.At=(Get-Date).ToString('o'); $State.Applied=$false
            Write-PlaylistJson $StatePath $State
            $remaining = @(Read-ManagedItems $script:ManagedPlaylistId)
            [void](Set-PlaylistIntendedItems -Desired $Desired -Current $remaining)
            $State.Applied=$true
            Write-PlaylistJson $StatePath $State
            $transaction.QueueUpdated=$true; $transaction.Status='Complete'
            Write-PlaylistJson $transactionPath $transaction
            if ($RetryExistingOnly -or $SingleHeadOnly) { break }
        }
        if ($removed -gt 0) { Write-Host "Auto-retired $removed watched item(s)." }
        return $removed
    }

    $playlists = @(Get-PlaylistPlexItems '/playlists' 'Playlist')
    $source = @($playlists | Where-Object { $_.GetAttribute('title') -ceq $script:PlaylistCfg.sourcePlaylist })
    $target = @($playlists | Where-Object { $_.GetAttribute('title') -ceq $script:PlaylistCfg.managedPlaylist })
    if ($source.Count -ne 1 -or $target.Count -ne 1) { throw 'Source and managed copy must each exist exactly once.' }
    if ($target[0].GetAttribute('smart') -notin @('0','false','')) { throw 'Managed playlist must be a regular playlist.' }
    $script:SourcePlaylistId = $source[0].GetAttribute('ratingKey')
    $script:ManagedPlaylistId = $target[0].GetAttribute('ratingKey')
    if ($script:SourcePlaylistId -eq $script:ManagedPlaylistId) { throw 'Refusing to manage the original playlist.' }
    # Never read Plex while it is scanning: the balancer has often just moved files.
    $librarySettled = Wait-PlaylistScan
    $script:PlaylistSections = @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory'))
    $library = @(Read-ManagedLibrary)
    $shows = @(Read-ManagedShows)
    $refreshedSections = @{}
    # What the last run saw, so that anything gone since then is noticed before any decision.
    $seenPath = Join-Path $script:PlaylistData 'library-seen.json'
    $saved = $null; $previouslySeen = @{}
    if (Test-Path -LiteralPath $statePath) { $saved = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json }
    if (Test-Path -LiteralPath $seenPath) {
        foreach ($entry in @([IO.File]::ReadAllText($seenPath) | ConvertFrom-Json | ForEach-Object { $_ })) { $previouslySeen[[string]$entry.Identity] = $entry }
    }
    elseif ($saved) { $previouslySeen = Update-PlaylistLibrarySeen -Seen @{} -Library @($saved.Queue) -Shows $shows -Now (Get-Date) }
    $logDirectory = Join-Path $PSScriptRoot 'logs'
    $seen = Update-PlaylistLibrarySeen -Seen $previouslySeen -Library $library -Shows $shows -Now (Get-Date)
    $unlisted = @(Get-PlaylistUnlistedMoves -LogDirectory $logDirectory -Library $library -Now (Get-Date))
    $absentNow = @($seen.Values | Where-Object { $_.AbsentSince -and -not $_.Watched })
    if ($Apply -and ($unlisted.Count -or $absentNow.Count)) {
        $toRefresh = @($absentNow | ForEach-Object { [string]$_.SectionId })
        foreach ($section in $script:PlaylistSections) {
            foreach ($location in $section.SelectNodes('Location')) {
                $folder = $location.GetAttribute('path').TrimEnd('\', '/') + '\'
                if (@($unlisted | Where-Object { $_.StartsWith($folder, [StringComparison]::OrdinalIgnoreCase) }).Count) { $toRefresh += $section.GetAttribute('key') }
            }
        }
        $toRefresh = @($toRefresh | Where-Object { $_ } | Select-Object -Unique)
        Write-Host "Updating the Plex library first: $($unlisted.Count) moved file(s) not listed yet, $($absentNow.Count) item(s) no longer listed."
        foreach ($sectionId in $toRefresh) {
            $refreshedSections[$sectionId] = Update-PlaylistLibrarySection $sectionId
            if (-not $refreshedSections[$sectionId]) { $librarySettled = $false }
        }
        $library = @(Read-ManagedLibrary)
        $shows = @(Read-ManagedShows)
        $seen = Update-PlaylistLibrarySeen -Seen $previouslySeen -Library $library -Shows $shows -Now (Get-Date)
    }
    $queuedIds = @(); $playlistShowIds = @(); $retiredBefore = @()
    if ($saved) {
        $queuedIds = @(@($saved.Queue) + @(Get-PlaylistProp $saved 'Missing' @()) | Where-Object { $_ } | ForEach-Object { [string]$_.Identity })
        $playlistShowIds = @(@($saved.ActiveIds) + @($seen.Values | Where-Object { $_.Identity -in $queuedIds } | ForEach-Object ShowId) | Where-Object { $_ } | Select-Object -Unique)
        $retiredBefore = @(Get-PlaylistProp $saved 'Retired' @() | ForEach-Object { [string]$_.Item.Identity })
    }
    # A show still being downloaded can have late seasons first. It is not planned before S01E01
    # arrives, and its files coming and going never put the playlist on hold.
    $firstEpisodeSources = @($library) + @(Get-PlaylistProp $script:PlaylistCfg 'manuallyWatchedEpisodes' @())
    if ($saved) { $firstEpisodeSources += @($saved.Queue) + @(Get-PlaylistProp $saved 'Missing' @()) + @(Get-PlaylistProp $saved 'Retired' @() | ForEach-Object { $_.Item }) }
    $waitingShows = @(Get-PlaylistWaitingShows -Shows $shows -Known $firstEpisodeSources -Titles @(Get-PlaylistProp $script:PlaylistCfg 'startAtFirstEpisode' @()))
    $playlistShowIds = @($playlistShowIds | Where-Object { $_ -notin @($waitingShows | ForEach-Object Identity) })
    $absences = Get-PlaylistAbsences -Seen $seen -QueuedIds $queuedIds -ShowIds $playlistShowIds -RetiredIds $retiredBefore -MovedFiles (Get-PlaylistMovedFiles $logDirectory) `
        -Now (Get-Date) -GraceHours ([double](Get-PlaylistProp $script:PlaylistCfg 'temporaryAbsenceHours' 48))
    foreach ($entry in $absences.Gone) { $seen.Remove([string]$entry.Identity) }
    Write-PlaylistJson -Path $seenPath -Value @($seen.Values)
    # On hold the saved order, roster, cycle and movies stay exactly as they are.
    $hold = $absences.Hold.Count -gt 0 -or -not $librarySettled
    if ($hold) {
        $why = if ($absences.Hold.Count) {
            $names = @($absences.Hold | ForEach-Object { "$(if ($_.Entry.Type -eq 'episode') { '{0} S{1:00}E{2:00}' -f $_.Entry.Show, $_.Entry.Season, $_.Entry.Episode } else { $_.Entry.Title }) ($($_.Reason))" } | Sort-Object)
            "$($names.Count) item(s) are temporarily unavailable: $(@($names | Select-Object -First 8) -join '; ')$(if ($names.Count -gt 8) { '; ...' })"
        } else { 'Plex is still scanning' }
        Add-PlaylistAlert 'waiting-for-library' "Waiting for the library: $why. Nothing is planned, replaced or given away until this is settled."
    }
    # Read the playlists only now: a refresh can drop or change their entries.
    $original = @(Read-ManagedItems $script:SourcePlaylistId)
    $current = @(Read-ManagedItems $script:ManagedPlaylistId)
    $originalSignature = ($original.Key -join ',')
    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        $state = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
        if ($state.Version -ne 2 -or $state.TargetId -ne $script:ManagedPlaylistId -or $state.Server -ne $script:PlaylistBase) { throw 'State version/server/playlist mismatch. Old rebuilding state must be explicitly restored/rebased; refusing to rewrite the queue.' }
    }
    elseif (-not $RecoverOnly) {
        $state = New-PlaylistContinuationState -Queue $current -Shows $shows -Replacements @($script:PlaylistCfg.replacements) -Server $script:PlaylistBase -SourceId $script:SourcePlaylistId -TargetId $script:ManagedPlaylistId
    }
    # Preserve the persisted order snapshot for the manual-edit guard. Planner
    # repairs later in this run must not be mistaken for user edits to Plex.
    if ($MovieCadenceEpisodeOffset -ge 0) {
        if (-not $Apply -or -not $state -or -not $state.Applied) { throw 'Correcting movie cadence requires an applied state and -Apply.' }
        $state.Queue = @(Set-PlaylistMovieCadenceOffset -Queue @($state.Queue) -EpisodeOffset $MovieCadenceEpisodeOffset -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie))
        $state.BaseQueue = @(Set-PlaylistMovieCadenceOffset -Queue @($state.BaseQueue) -EpisodeOffset $MovieCadenceEpisodeOffset -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie))
        Add-PlaylistAlert 'movie-cadence-resume-correction' "Restored the existing cadence offset: the first movie follows $MovieCadenceEpisodeOffset queued episodes, then movie slots resume every $([int]$script:PlaylistCfg.episodesPerMovie) episodes."
    }
    if ($RepairCycleStopBeforeShow) {
        if (-not $Apply -or -not $RecoverOnly -or -not $state) { throw 'Cycle-stop repair requires an initialized state and both -RecoverOnly and -Apply.' }
        $repair = Repair-PlaylistQueueBeforeBlockedShow -Queue @($state.BaseQueue) -Shows $shows -ActiveIds @($state.ActiveIds) -StopShow $RepairCycleStopBeforeShow
        $state.BaseQueue = @($repair.Queue)
        $state.Queue = @($repair.Queue)
        $state.Rounds = @()
        $state.CycleConsumed = @($repair.CycleConsumed)
        $state.Cursors = $repair.Cursors
        $state.NextCycleNumber = $repair.NextCycleNumber
        # The repair renumbers cycles, so the recorded ones no longer apply.
        $state | Add-Member -NotePropertyName EpisodeCycles -NotePropertyValue $null -Force
        Write-Host ("Repairing saved managed queue: stop before {0}; retained {1} items; Penn & Teller retained and episode-sorted." -f $RepairCycleStopBeforeShow, $repair.Queue.Count)
    }
    # Explicit watched retirement is a removal decision, not a recoverable gap.
    # A partial transaction is recoverable only when its recorded path is absent
    # on a confirmed-ready managed volume. Never delete a file during recovery.
    $retirements = @()
    $recoveredRetirements = @()
    $retryPendingRetirement = $false
    $retirementConfig = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'config.json')) | ConvertFrom-Json
    $retirementRoots = @($retirementConfig.libraries | ForEach-Object { $_.roots })
    foreach ($file in @(Get-ChildItem -LiteralPath $script:PlaylistData -Filter 'retirement-*.json' -File)) {
        $record = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
        if ($record.Status -eq 'Complete') { $retirements += $record; continue }
        $confirmedMissingRetirement = $false
        $validPendingRetirementPath = $false
        $pendingRetirementFileExists = $false
        $fileDeletedTransaction = $record.Status -eq 'FileDeleted' -and $record.Deleted -and -not $record.QueueUpdated
        $pendingTransaction = $record.Status -eq 'Pending' -and -not $record.Deleted -and -not $record.QueueUpdated
        if (($pendingTransaction -or $fileDeletedTransaction) -and $record.Path) {
            try {
                $retirementPath = [IO.Path]::GetFullPath([string]$record.Path)
                $validPendingRetirementPath = Test-PlaylistPathUnderRoots -Path $retirementPath -Roots $retirementRoots
                if ($validPendingRetirementPath) {
                    $retirementDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($retirementPath))
                    $pendingRetirementFileExists = [IO.File]::Exists($retirementPath)
                    $confirmedMissingRetirement = $retirementDrive.IsReady -and -not $pendingRetirementFileExists
                }
                $script:PlaylistRetirementRecoveryDiagnostic = "managedPath=$validPendingRetirementPath; ready=$($retirementDrive.IsReady); exists=$pendingRetirementFileExists"
            }
            catch { $script:PlaylistRetirementRecoveryDiagnostic = $_.Exception.Message }
        }
        if ([bool]$Apply -and $null -ne $state -and $confirmedMissingRetirement -and ($pendingTransaction -or $fileDeletedTransaction)) {
            $record | Add-Member -NotePropertyName TransactionPath -NotePropertyValue $file.FullName -Force
            $recoveredRetirements += $record
            $recoveredLabel = if ($record.Item.Type -eq 'movie') { $record.Item.Title } else { "$($record.Item.Show) S$($record.Item.Season)E$($record.Item.Episode)" }
            Write-Warning "Recovering watched retirement for ${recoveredLabel}: recorded file is absent on a ready volume; no file deletion will be attempted."
            continue
        }
        if ([bool]$Apply -and $state -and (Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false) -and
            $validPendingRetirementPath -and $pendingRetirementFileExists -and $record.Item.Watched -and
            (Get-PlaylistWatchedQueueItem -Queue @($state.Queue) -WindowSize $script:WatchedRetirementWindow).Identity -ceq $record.Item.Identity -and
            (Get-PlaylistWatchedQueueItem -Queue @($current) -WindowSize $script:WatchedRetirementWindow).Identity -ceq $record.Item.Identity) {
            $retryLabel = if ($record.Item.Type -eq 'movie') { $record.Item.Title } else { "$($record.Item.Show) S$($record.Item.Season)E$($record.Item.Episode)" }
            Write-Warning "Retrying existing watched retirement for $retryLabel; it remains the first watched item in the managed queue."
            $retryPendingRetirement = $true
            continue
        }
        throw "Watched retirement needs inspection: $($file.Name). Queue recovery paused to prevent resurrection. (apply=$([bool]$Apply); stateLoaded=$($null -ne $state); confirmedMissing=$confirmedMissingRetirement; check=$script:PlaylistRetirementRecoveryDiagnostic; status=$($record.Status); deleted=$($record.Deleted); queueUpdated=$($record.QueueUpdated); roots=$($retirementRoots.Count))"
    }
    if ($state -and ($retirements.Count -or $recoveredRetirements.Count)) {
        $retiredIds = @($retirements + $recoveredRetirements | ForEach-Object { $_.Item.Identity })
        $state.Queue = @($state.Queue | Where-Object { $_.Identity -notin $retiredIds })
        $state.BaseQueue = @($state.BaseQueue | Where-Object { $_.Identity -notin $retiredIds })
        $state.Movies = @($state.Movies | Where-Object { $_.Identity -notin $retiredIds })
    }
    if ($state -and $state.Applied) {
        # Retain saved order exactly; never reflow existing movie cycles.
        $state.BaseQueue = @($state.Queue)
        $state.Rounds = @()
        $state.Movies = @($state.Queue | Where-Object Type -eq 'movie')
    }
    elseif ($state -and -not $RecoverOnly -and (Test-Path -LiteralPath $statePath)) {
        throw 'An interrupted update has pending intent. Run -Apply -RecoverOnly before extending it.'
    }
    $manualMovieRemovalIds = @()
    if ($state) {
        $retiredMovieIds = @($retirements + $recoveredRetirements | ForEach-Object { $_.Item.Identity })
        $manualMovieRemovalIds = @(Get-PlaylistManualMovieRemovals -Queue @($state.Queue) -Current $current -RetiredIdentities $retiredMovieIds -Library $library)
        if ($hold) { $manualMovieRemovalIds = @() }
    }
    if ($Apply) {
        $backup = [pscustomobject]@{ At = (Get-Date).ToString('o'); SourceId = $script:SourcePlaylistId; TargetId = $script:ManagedPlaylistId; Source = $original; Target = $current }
        Write-PlaylistJson -Path (Get-PlaylistBackupPath $script:PlaylistData 'playlist-before-latest-apply.json') -Value $backup
    }
    if (-not (Get-PlaylistTmdbCredential).Configured) {
        Add-PlaylistAlert 'tmdb-credential' 'TMDb credential missing. TV ending/missing-release checks and online franchise resolution are unavailable. Manual replacement pairs and conservative title/theme grouping remain usable.'
    }

    # Recover the durable intended queue BEFORE adding more media. Re-keyed items
    # are matched by stable identity and their saved key is rewritten in durable
    # state. An item with no Plex match is deferred with its slot intact and is
    # restored automatically if a future section refresh makes it reappear.
    $unresolved = @()
    $ambiguous = @()
    $recovered = @()
    $rebound = @()
    $deferred = @()
    $restored = @()
    $stateMissing = @()
    $stateMissingHistory = @()
    if ($state) {
        $stateMissing = @(Get-PlaylistProp $state 'Missing' @())
        $stateMissingHistory = @(Get-PlaylistProp $state 'MissingHistory' @())

        # First, look for deferred items that reappeared in Plex. Process them in
        # saved-slot order, so a neighbour that was also missing is back before it is needed.
        $reappeared = @()
        foreach ($entry in @($stateMissing | Where-Object { $_ -and $_.Identity })) {
            $matches = @(Get-PlaylistMediaMatches -Wanted $entry -Library $library)
            if ($matches.Count -gt 1) {
                $ambiguous += $entry
                Add-PlaylistAlert ('ambiguous-missing-' + $entry.Identity) ("Ambiguous library match for deferred item '$($entry.Show) $($entry.Title)'; no automatic restore until the library has one unambiguous identity match.")
                continue
            }
            if ($matches.Count -eq 1) {
                $found = $matches[0]
                $reappeared += [pscustomobject]@{ Entry = $entry; Item = [pscustomobject]@{
                    Identity = $entry.Identity; Ids = @($found.Ids); Key = [string]$found.Key; Type = $found.Type
                    Title = $found.Title; Show = $found.Show; ShowKey = $found.ShowKey; Season = [int]$found.Season
                    Episode = [int]$found.Episode; SectionId = $found.SectionId; Paths = @($found.Paths); Watched = [bool]$found.Watched
                } }
            }
        }
        foreach ($restore in @($reappeared | Sort-Object { [int]$_.Entry.Position })) {
            $entry = $restore.Entry
            $insertAt = Get-PlaylistRestoreIndex -Queue @($state.Queue) -Entry $entry
            foreach ($savedName in @('Queue', 'BaseQueue')) {
                $savedItems = @(Get-PlaylistProp $state $savedName @())
                if (-not $savedItems.Count) { continue }
                if ($savedItems.Identity -contains $entry.Identity) { continue }
                $state | Add-Member -NotePropertyName $savedName -NotePropertyValue (Insert-PlaylistQueueItem -Queue $savedItems -Position (Get-PlaylistRestoreIndex -Queue $savedItems -Entry $entry) -Item $restore.Item) -Force
            }
            $stateMissing = @($stateMissing | Where-Object { $_.Identity -ne $entry.Identity })
            $stateMissingHistory = @($stateMissingHistory) + @([pscustomobject]@{
                Identity = $entry.Identity; Show = $entry.Show; Title = $entry.Title; Season = $entry.Season; Episode = $entry.Episode
                Type = $entry.Type; FirstSeen = $entry.FirstSeen; ResolvedAt = (Get-Date).ToString('o'); How = 'Plex library item reappeared after refresh'
            })
            $restored += $restore.Item
            Add-PlaylistAlert ('restored-missing-' + $entry.Identity) ("Restored '$(if ($entry.Type -eq 'movie') { $entry.Title } else { "$($entry.Show) S$($entry.Season)E$($entry.Episode)" })' to its saved slot #$($insertAt + 1) after it reappeared in Plex.")
        }
        $state.Movies = @(@($state.Queue) | Where-Object Type -eq 'movie')

        # Resolve every active queue item. A single identity match rebinds the
        # saved key; no match defers the item; more than one match is ambiguous.
        $rebinding = @{}
        $activeQueue = @($state.Queue)
        for ($qi = 0; $qi -lt $activeQueue.Count; $qi++) {
            $wanted = $activeQueue[$qi]
            if ($wanted.Identity -in $manualMovieRemovalIds) { continue }
            $matches = @(Get-PlaylistMediaMatches -Wanted $wanted -Library $library)
            # Plex's library record is authoritative. A file path that is not
            # accessible to this process does not make the item missing; the
            # later integrity pass reports it without dropping the queue slot.
            $found = if ($matches.Count -eq 1) { $matches[0] } else { $null }
            if (-not $found -and $Apply) {
                $sectionId = [string]$wanted.SectionId
                if (-not $refreshedSections.ContainsKey($sectionId)) {
                    # Plex section refresh is the recovery mechanism; do not
                    # search local roots for the item's former path.
                    $refreshedSections[$sectionId] = Update-PlaylistLibrarySection $sectionId
                    # The refresh can bring back whole shows, so read both lists again.
                    # An old show list would drop those shows from the roster.
                    if ($refreshedSections[$sectionId]) { $library = @(Read-ManagedLibrary); $shows = @(Read-ManagedShows) }
                    # It can also drop playlist entries; that is not somebody editing the playlist.
                    $current = @(Read-ManagedItems $script:ManagedPlaylistId)
                    $original = @(Read-ManagedItems $script:SourcePlaylistId)
                    $originalSignature = ($original.Key -join ',')
                }
                if ($refreshedSections[$sectionId]) {
                    $matches = @(Get-PlaylistMediaMatches -Wanted $wanted -Library $library)
                    $found = if ($matches.Count -eq 1) { $matches[0] } else { $null }
                }
            }
            if ($found) {
                $recovered += $found
                if ([string]$found.Key -cne [string]$wanted.Key -or (@($found.Paths) -join '|') -cne (@($wanted.Paths) -join '|') -or
                    [string]$found.ShowKey -cne [string]$wanted.ShowKey) {
                    $rebinding[[string]$wanted.Identity] = $found
                }
                if (-not (Test-PlaylistMediaPresent $found) -and $Apply) {
                    Add-PlaylistAlert ('file-unavailable-' + $found.Identity) ("Plex still lists $($found.Show) $($found.Title), so it remains in the managed queue. Its reported path is not accessible to this process: $($found.Paths -join ', ').")
                }
            }
            elseif ($matches.Count -gt 1) {
                $ambiguous += $wanted
                Add-PlaylistAlert ('ambiguous-' + $wanted.Identity) ("Ambiguous library match for '$($wanted.Show) $($wanted.Title)'; playlist edits are paused until one unambiguous identity match remains.")
            }
            else {
                $entry = @($stateMissing | Where-Object { $_.Identity -eq $wanted.Identity } | Select-Object -First 1)[0]
                if (-not $entry) {
                    $entry = New-PlaylistMissingEntry -Item $wanted -Position $qi -Queue $activeQueue
                    $stateMissing = @($stateMissing) + @($entry)
                }
                else { $entry.LastChecked = (Get-Date).ToString('o') }
                $deferred += $entry
                Add-PlaylistAlert ('unresolved-' + $wanted.Identity) ("Deferred missing item: $($wanted.Show) $($wanted.Title). Expected: $($wanted.Paths -join ', '). Saved slot #$([int]$entry.Position + 1) is retained in $script:MissingLedgerLabel and will be restored automatically if Plex lists it again.")
            }
        }
        $rebindingKeys = @($rebinding.Keys)
        if ($rebindingKeys.Count) {
            foreach ($savedName in @('Queue', 'BaseQueue', 'Movies')) {
                $savedItems = @(Get-PlaylistProp $state $savedName @())
                if (-not $savedItems.Count) { continue }
                $updated = @($savedItems | ForEach-Object {
                    $item = $_
                    if ($rebinding.ContainsKey([string]$item.Identity)) {
                        $new = $rebinding[[string]$item.Identity]
                        $item.Key = [string]$new.Key
                        $item.Ids = @($new.Ids)
                        $item.Paths = @($new.Paths)
                        $item.SectionId = $new.SectionId
                        $item | Add-Member -NotePropertyName ShowKey -NotePropertyValue $new.ShowKey -Force
                    }
                    $item
                })
                $state | Add-Member -NotePropertyName $savedName -NotePropertyValue $updated -Force
            }
            $rebound = @($rebindingKeys | ForEach-Object { $rebinding[$_] })
            Add-PlaylistAlert 'rebound-playlist-keys' ("Persisted $($rebindingKeys.Count) re-keyed Plex item(s) by stable identity across Queue, BaseQueue and Movies.")
        }
        $deferredIds = @($deferred | ForEach-Object Identity)
        if ($deferredIds.Count) {
            foreach ($savedName in @('Queue', 'BaseQueue', 'Movies')) {
                $savedItems = @(Get-PlaylistProp $state $savedName @())
                if ($savedItems.Count) { $state | Add-Member -NotePropertyName $savedName -NotePropertyValue @($savedItems | Where-Object { $_.Identity -notin $deferredIds }) -Force }
            }
            $state.Rounds = @()
            Add-PlaylistAlert 'deferred-missing-media' ("Deferred $($deferredIds.Count) missing item(s) from synchronization; their saved slots remain in $script:MissingLedgerLabel for automatic restoration.")
        }
        $state | Add-Member -NotePropertyName 'Missing' -NotePropertyValue @($stateMissing) -Force
        $state | Add-Member -NotePropertyName 'MissingHistory' -NotePropertyValue @($stateMissingHistory) -Force
        $savedCursors = @{}
        if ($state.Cursors -is [hashtable]) { $savedCursors = $state.Cursors }
        elseif ($state.Cursors) { foreach ($p in $state.Cursors.PSObject.Properties) { $savedCursors[$p.Name] = [long]$p.Value } }
        $state.Cursors = [pscustomobject](Sync-PlaylistCursors -Cursors $savedCursors -Queue @($state.BaseQueue) -Shows $shows -Missing $stateMissing)
        if ($Apply) {
            $ledgerSetting = $script:MissingLedgerLabel
            $ledgerPath = if ([IO.Path]::IsPathRooted($ledgerSetting)) { $ledgerSetting } else { Join-Path $PSScriptRoot $ledgerSetting }
            Update-PlaylistMissingLedger -Path $ledgerPath -Missing $stateMissing -History $stateMissingHistory | Out-Null
        }
    }
    $unresolved = @($ambiguous)
    if ($unresolved.Count) {
        throw 'Ambiguous Plex identity matches remain; refusing playlist edits until the library contains one unambiguous match per saved item.'
    }

    $episodes = @($library | Where-Object Type -eq 'episode')
    $movies = @($library | Where-Object Type -eq 'movie')
    $showMovieAnchors = @(Get-PlaylistShowMovieAnchors -Shows $shows -Episodes $episodes -Movies $movies -ShowMovieLinks @($script:PlaylistCfg.showMovieLinks))
    $reservedShowMovieIds = @($showMovieAnchors | ForEach-Object MovieIdentity)
    $groups = @(Get-PlaylistMovieGroups -Movies @($movies | Where-Object Identity -notin $reservedShowMovieIds) -ThematicGroups @($script:PlaylistCfg.thematicGroups))
    if ($manualMovieRemovalIds.Count -and -not $unresolved.Count) {
        $replacements = @(Get-PlaylistMovieReplacements -Movies $movies -Groups $groups -MovieOrder @($state.Movies) -MissingIdentities $manualMovieRemovalIds -ReservedIdentities $reservedShowMovieIds -Seed ([int]$script:PlaylistCfg.randomSeed))
        $queueRepair = Replace-PlaylistMissingMovieSlots -Queue @($state.Queue) -MovieOrder @($state.Movies) -MissingIdentities $manualMovieRemovalIds -Replacements $replacements
        $baseRepair = Replace-PlaylistMissingMovieSlots -Queue @($state.BaseQueue) -MovieOrder @($state.BaseQueue | Where-Object Type -eq 'movie') -MissingIdentities $manualMovieRemovalIds -Replacements $replacements
        $state.Queue = @($queueRepair.Queue)
        $state.BaseQueue = @($baseRepair.Queue)
        $state.Movies = @($queueRepair.Movies)
        Add-PlaylistAlert 'manual-movie-replacements' ("Replaced $($manualMovieRemovalIds.Count) manually removed movie slot(s) with random movies selected using franchise ordering and show-linked movie reservations.")
    }
    if ($state -and $showMovieAnchors.Count) {
        $oldQueueOrder = @($state.Queue | ForEach-Object Identity)
        $state.Queue = @(Set-PlaylistAnchoredMovieQueue -Queue @($state.Queue) -Anchors $showMovieAnchors)
        $state.BaseQueue = @(Set-PlaylistAnchoredMovieQueue -Queue @($state.BaseQueue) -Anchors $showMovieAnchors)
        $state.Movies = @($state.Queue | Where-Object Type -eq 'movie')
        if (($oldQueueOrder -join '|') -cne (@($state.Queue | ForEach-Object Identity) -join '|')) {
            Add-PlaylistAlert 'show-movie-anchor-correction' 'Moved show-associated movies out of random positions; each is reserved for the last show episode released before that movie.'
        }
    }
    $status = @{}
    $downloadItems = @()
    # Watched is not missing: a viewed episode whose file was later retired or
    # deleted must never be offered for download again. TMDb episode ids are the
    # stable identity shared by Plex items, saved queue entries and retired records.
    $watchedSources = @($episodes | Where-Object { $_.Watched })
    if ($state) {
        $watchedSources += @($state.Queue | Where-Object { $_.Watched })
        $watchedSources += @($state.BaseQueue | Where-Object { $_.Watched })
        $watchedSources += @($state.Retired | ForEach-Object { $_.Item } | Where-Object { $_.Watched })
    }
    # justwatch-sync.ps1 -Watched marks these as seen on JustWatch right after this run.
    try {
        Update-PlaylistWatchedEpisodes -Watched $watchedSources -Shows $shows -Path (Join-Path $script:PlaylistData 'watched-episodes.json')
        $markPath = Join-Path $script:PlaylistData 'justwatch-watched.json'
        if (Test-Path -LiteralPath $markPath) {
            $markError = [string](Get-PlaylistProp ([IO.File]::ReadAllText($markPath) | ConvertFrom-Json) 'Error' '')
            if ($markError) { Add-PlaylistAlert 'justwatch-watched' "Watched episodes are not being marked on JustWatch: $markError" }
        }
    }
    catch { Write-Warning "Watched episodes were not saved for JustWatch: $($_.Exception.Message)" }
    # Durable manual overrides for episodes watched outside the current Plex
    # library (e.g. watched on another device before the file was retired).
    # These are private-config entries and are treated exactly like a watch
    # observed in Plex or saved state, so they are never offered for download.
    foreach ($manual in @(Get-PlaylistProp $script:PlaylistCfg 'manuallyWatchedEpisodes' @())) {
        $manualShow = [string](Get-PlaylistProp $manual 'show' '')
        if (-not $manualShow) { continue }
        $manualTmdb = [string](Get-PlaylistProp $manual 'tmdbId' '')
        $watchedSources += [pscustomobject]@{
            Show = $manualShow
            Season = [int](Get-PlaylistProp $manual 'season' 0)
            Episode = [int](Get-PlaylistProp $manual 'episode' 0)
            Watched = $true
            Ids = @($manualTmdb | Where-Object { $_ -like 'tmdb://*' })
        }
    }
    $watchedEpisodeIds = @()
    foreach ($watchedItem in $watchedSources) {
        foreach ($watchedId in @($watchedItem.Ids | Where-Object { $_ -like 'tmdb://*' })) {
            $watchedEpisodeIds += [string]$watchedId
        }
    }
    $watchedEpisodeIds = @($watchedEpisodeIds | Select-Object -Unique)
    # A waiting show forgets any position it had, so that it then starts at S01E01.
    foreach ($waiting in $waitingShows) {
        if ($state -and $state.Cursors -and [string]$waiting.Key -notin @($state.Queue | ForEach-Object { [string]$_.ShowKey })) {
            if ($state.Cursors -is [hashtable]) { $state.Cursors.Remove([string]$waiting.Identity) }
            else { $state.Cursors.PSObject.Properties.Remove([string]$waiting.Identity) }
        }
        Add-PlaylistAlert ('waiting-first-episode-' + $waiting.Identity) "$($waiting.Title) joins the playlist when S01E01 is in the library."
    }
    # No title searches: provider IDs must match exactly. Only the show's remaining
    # timeline (at/after the manual seed) is relevant to missing-episode notices.
    if (-not $RecoverOnly) {
        $relocatedMedia = @(Get-PlaylistRelocatedMedia -LogDirectory (Join-Path $PSScriptRoot 'logs'))
        foreach ($show in $shows) {
            $seed = @($original | Where-Object { $_.ShowKey -eq $show.Key } | Sort-Object Season, Episode | Select-Object -First 1)
            $anchor = if ($seed.Count) { [long]$seed[0].Season * 10000 + $seed[0].Episode } else { 1 }
            if ($state) {
                $savedCursor = Get-PlaylistProp $state.Cursors $show.Identity 0
                if (-not $seed.Count -and -not [long]$savedCursor) {
                    $firstLocal = @($episodes | Where-Object { $_.ShowKey -eq $show.Key -and $_.Season -gt 0 -and -not $_.Watched } | Sort-Object Season, Episode | Select-Object -First 1)
                    if ($firstLocal.Count) { $anchor = [long]$firstLocal[0].Season * 10000 + $firstLocal[0].Episode }
                }
                $anchor = [math]::Max($anchor, [long]$savedCursor + 1)
            }
            elseif (-not $seed.Count) {
                $firstLocal = @($episodes | Where-Object { $_.ShowKey -eq $show.Key -and $_.Season -gt 0 -and -not $_.Watched } | Sort-Object Season, Episode | Select-Object -First 1)
                if ($firstLocal.Count) { $anchor = [long]$firstLocal[0].Season * 10000 + $firstLocal[0].Episode }
            }
            # The download list starts at the show's collection start and never moves
            # with the cursor, so aired episodes already passed in an earlier rotation
            # are still reported when their file goes missing.
            $collectionAnchor = if ($seed.Count) { [long]$seed[0].Season * 10000 + $seed[0].Episode } else { Get-PlaylistCollectionStart -Show $show -Episodes $episodes -Watched $watchedSources }
            $st = Get-PlaylistTvStatus $show $episodes $anchor $collectionAnchor $watchedEpisodeIds
            $status[$show.Identity] = $st
            $toDownload = @(Get-PlaylistProp $st 'DownloadMissing' @($st.Missing))
            # Only the download list changes. $st.Missing keeps the gap, so planning
            # waits for the episode instead of queueing past it.
            $relocation = Split-PlaylistRelocatedEpisodes -Show $show -Missing $toDownload -Relocated $relocatedMedia -Episodes $episodes
            if (@($relocation.Moved).Count) {
                $toDownload = @($relocation.Missing)
                $st | Add-Member -NotePropertyName DownloadMissing -NotePropertyValue $toDownload -Force
                foreach ($movedFile in $relocation.Moved) {
                    Add-PlaylistAlert ("file-moved-$($show.Identity)-$($movedFile.Season)-$($movedFile.Episode)") ("$($show.Title) S$('{0:00}' -f $movedFile.Season)E$('{0:00}' -f $movedFile.Episode) is not missing: the balancer moved it to $($movedFile.Path) and Plex has not listed it there yet.")
                }
            }
            # Away is not missing: never ask to download it again.
            $away = @($absences.Hold | ForEach-Object Entry | Where-Object { $_.ShowId -eq $show.Identity } | ForEach-Object { "$($_.Season)-$($_.Episode)" })
            if ($away.Count) {
                $toDownload = @($toDownload | Where-Object { "$($_.Season)-$($_.Episode)" -notin $away })
                $st | Add-Member -NotePropertyName DownloadMissing -NotePropertyValue $toDownload -Force
            }
            if ($st.Known -and $toDownload.Count) {
                $names = @($toDownload | ForEach-Object { 'S{0:00}E{1:00}' -f $_.Season, $_.Episode }) -join ', '
                $showPoster = ''
                try { $showPoster = [string](Get-PlaylistProp (Get-PlaylistMetadata "tv/$(Get-PlaylistProviderId $show 'tmdb')") 'poster_path' '') } catch { }
                foreach ($missingEpisode in $toDownload) {
                    $downloadItems += [pscustomobject]@{ Show = $show.Title; Season = $missingEpisode.Season; Episode = $missingEpisode.Episode; AirDate = $missingEpisode.AirDate; Poster = $showPoster; ShowImdbId = (Get-PlaylistProviderId $show 'imdb') }
                }
                Add-PlaylistAlert ('tv-missing-' + $show.Identity) ("$($show.Title): aired/released episodes absent locally: $names. Air dates do not guarantee download availability.")
            }
            elseif (-not $st.Known -and (Get-PlaylistTmdbCredential).Configured) { Add-PlaylistAlert ('tv-unknown-' + $show.Identity) ("$($show.Title): TV status unavailable; no automatic retirement.") }
        }
    }

    [object[]]$rounds = @(); if ($state) { $rounds = @($state.Rounds) }
    [object[]]$existingMovies = @(); if ($state) { $existingMovies = @($state.Movies) }
    $cursors = @{}
    if ($state -and $state.Cursors) {
        if ($state.Cursors -is [hashtable]) {
            foreach ($k in $state.Cursors.Keys) { $cursors[$k] = [long]$state.Cursors[$k] }
        }
        else {
            foreach ($p in $state.Cursors.PSObject.Properties) { $cursors[$p.Name] = [long]$p.Value }
        }
    }
    [string[]]$activeIds = @(); if ($state) { $activeIds = @($state.ActiveIds) }
    $cycleConsumed = @(Get-PlaylistProp $state 'CycleConsumed' @())
    $cycleNumber = [int](Get-PlaylistProp $state 'NextCycleNumber' 1)
    $newRounds = [pscustomobject]@{ Rounds = @(); ActiveIds = $activeIds; Cursors = $cursors; Replacements = @(); Stop = @(); CycleConsumed = $cycleConsumed; NextCycleNumber = $cycleNumber }
    $moviePlan = [pscustomobject]@{ Movies = $existingMovies; Stop = '' }
    [object[]]$roundMovieAnchors = @()
    if ($state -and -not $groups.Count) { $groups = @($state.Groups) }
    if (-not $RecoverOnly -and -not $unresolved.Count -and -not $hold) {
        $preserveCursorIds = @()
        if ($state -and $state.BaseQueue) {
            $baseEpisodeShowKeys = @($state.BaseQueue | Where-Object { $_.Type -eq 'episode' -and $_.ShowKey } | ForEach-Object { [string]$_.ShowKey } | Select-Object -Unique)
            if ($baseEpisodeShowKeys.Count) {
                $preserveCursorIds = @($shows | Where-Object { [string]$_.Key -in $baseEpisodeShowKeys } | ForEach-Object Identity | Where-Object { $_ })
            }
        }
        # Shows that already have an episode in the unfinished cycle had their turn.
        $savedCycles = Get-PlaylistProp $state 'EpisodeCycles'
        $cycleShowKeys = @(@($state.BaseQueue) + @($stateMissing) | Where-Object { $_ -and $_.Type -eq 'episode' -and [string](Get-PlaylistProp $savedCycles ([string]$_.Identity) '') -eq [string]$cycleNumber } | ForEach-Object { [string]$_.ShowKey })
        $cycleShowIds = @($shows | Where-Object { [string]$_.Key -in $cycleShowKeys } | ForEach-Object Identity)
        $newRounds = Get-PlaylistRounds -CycleShowIds $cycleShowIds -Shows @($shows | Where-Object { $_.Identity -notin @($waitingShows | ForEach-Object Identity) }) -Episodes $episodes -Original $original -Replacements @($script:PlaylistCfg.replacements) -TvStatus $status -Cursors $cursors -ActiveIds $activeIds -StartRound $cycleNumber -CycleConsumed $cycleConsumed -PreserveCursorIds $preserveCursorIds -QueueHistory @($state.BaseQueue)
        foreach ($reason in $newRounds.Stop) { Add-PlaylistAlert ('round-shortage-' + $reason.Split(':')[0]) $reason }
        foreach ($change in $newRounds.Replacements) {
            if (Get-PlaylistProp $change 'NewSeries' $false) {
                Add-PlaylistAlert ('new-series-' + $change.To) ("Round $($change.Round): new Plex series '$($change.To)' admitted into a vacant rotation slot.")
            }
            elseif ($change.From -eq 'roster vacancy') {
                Add-PlaylistAlert ('returned-series-' + $change.To) ("Round $($change.Round): '$($change.To)' returned to a vacant rotation slot and continues after its queued episodes.")
            }
            else { Add-PlaylistAlert ('replacement-' + $change.From) ("Round $($change.Round): $($change.From) replaced by $($change.To). Manual override: $($change.ManualOverride).") }
        }
        $rounds += @($newRounds.Rounds)
        # Keep the user's existing random movie choices as the initial draw order.
        # They are preferences, NOT permission to append the whole copied tail.
        $baseMovieCount = @($state.BaseQueue | Where-Object Type -eq 'movie').Count
        $context = Get-PlaylistContinuationContext @($state.BaseQueue)
        $plannedEpisodeIds = @($newRounds.Rounds | ForEach-Object { $_.Episodes } | ForEach-Object Identity)
        $roundMovieAnchors = @($showMovieAnchors | Where-Object { $_.EpisodeIdentity -in $plannedEpisodeIds })
        $cadencePlan = Get-PlaylistCadencePlan -Rounds @($newRounds.Rounds) -EpisodeOffset $context.Offset -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie) -Anchors $roundMovieAnchors
        $newMovieSlots = [int][math]::Max(0, $cadencePlan.RegularMovieSlots - @($context.Tail).Count)
        $moviePlan = Get-PlaylistMovies -Movies $movies -Groups $groups -Slots ($baseMovieCount + $newMovieSlots) -Seed ([int]$script:PlaylistCfg.randomSeed) -Existing $existingMovies -ReservedIdentities $reservedShowMovieIds
        foreach ($movieAnchor in $cadencePlan.TriggeredAnchors) {
            if ($movieAnchor.MovieIdentity -notin @($moviePlan.Movies | ForEach-Object Identity)) { $moviePlan.Movies = @($moviePlan.Movies) + @($movieAnchor.Movie) }
        }
        if ($moviePlan.Stop) { Add-PlaylistAlert 'movie-shortage' $moviePlan.Stop }
    }
    Add-PlaylistAlert 'cycle-progress' (Get-PlaylistCycleNotification -CycleNumber $newRounds.NextCycleNumber `
        -ConsumedCount @($newRounds.CycleConsumed).Count -CycleSize ([int]$script:PlaylistCfg.rotationSize))
    Add-PlaylistAlert 'episode-download-summary' (Get-PlaylistEpisodeAvailabilitySummary -TvStatus $status -NotChecked:$RecoverOnly)
    # Items coming up that are too slow to play from where they are. The missing room is measured
    # here: ready.json, written by playlist-ready.ps1, can be an hour old.
    $readyNotices = @()
    $readyPath = Join-Path $script:PlaylistData 'ready.json'
    try {
        $readySaved = if (Test-Path -LiteralPath $readyPath) { [IO.File]::ReadAllText($readyPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } else { $null }
        $readySettings = Get-ReadySettings $script:PlaylistCfg
        $readyLibraries = @(([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'config.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).libraries)
        $readyNotices = @(Get-ReadyNotices -Queue @($state.Queue) -Libraries $readyLibraries -Settings $readySettings -Saved $readySaved -Free (Get-ReadyFree $readySettings))
    }
    catch { Write-Warning "Files too slow to play could not be checked: $($_.Exception.Message)" }
    for ($i = 0; $i -lt $readyNotices.Count; $i++) { Add-PlaylistAlert "playlist-ready-$($i + 1)" $readyNotices[$i] }
    $script:PlaylistAlerts['status-checked-at'] = (Get-Date).ToString('o')

    $alertPath = Join-Path $script:PlaylistData 'notifications.json'
    $previousAlerts = @{}
    if (Test-Path -LiteralPath $alertPath) {
        $oldAlerts = [IO.File]::ReadAllText($alertPath) | ConvertFrom-Json
        foreach ($p in $oldAlerts.PSObject.Properties) { $previousAlerts[$p.Name] = $p.Value }
    }
    foreach ($id in $script:PlaylistAlerts.Keys) {
        if (-not $previousAlerts.ContainsKey($id) -or $previousAlerts[$id] -ne $script:PlaylistAlerts[$id]) { Write-Warning $script:PlaylistAlerts[$id] }
    }
    Write-PlaylistJson -Path $alertPath -Value $script:PlaylistAlerts

    # Keep the short download checklist fresh on every normal run. Recovery-only runs
    # skip the release check, so they must not overwrite it with an empty list.
    if (-not $RecoverOnly) {
        $downloadSetting = [string](Get-PlaylistProp $script:PlaylistCfg 'downloadListPath' 'LIBRARY-MANAGER.html')
        $downloadPath = if ([IO.Path]::IsPathRooted($downloadSetting)) { $downloadSetting } else { Join-Path $PSScriptRoot $downloadSetting }
        # The movie list is a convenience: a failure here must not stop the playlist run.
        $wantedMovies = $null; $movieRound = $null; $driveSpace = @(); $watchedMovieIds = @()
        try { $driveSpace = @(Get-PlaylistDriveSpace (Join-Path $PSScriptRoot 'config.json')) } catch { }
        try {
            $watchedMovieIds = @($watchedSources | Where-Object { (Get-PlaylistProp $_ 'Type' '') -eq 'movie' } | ForEach-Object Ids | Where-Object { $_ -like 'tmdb://*' } | Select-Object -Unique)
            $wantedMovies = Get-PlaylistWantedMovies -ListPath (Join-Path $script:PlaylistData 'filmes.txt') -MatchPath (Join-Path $script:PlaylistData 'filmes-tmdb.json') `
                -Library $library -WatchedIds $watchedMovieIds -MovedFiles (Get-PlaylistMovedFiles (Join-Path $PSScriptRoot 'logs'))
            $movieRound = Update-PlaylistMovieRound -Movies $wantedMovies -StatePath (Join-Path $script:PlaylistData 'movie-round.json') -Library $library -WatchedIds $watchedMovieIds
            if ($wantedMovies.Failed) { Write-Warning "TMDb could not be reached for $($wantedMovies.Failed) wanted movie(s); retrying next run." }
        }
        catch { Write-Warning "Wanted movies were not checked: $($_.Exception.Message)" }
        try {
            $ratedMovies = @(if ($wantedMovies) { $wantedMovies.Missing })
            $ratingFailure = Add-PlaylistRatings -Movies $ratedMovies -Episodes $downloadItems -CachePath (Join-Path $script:PlaylistData 'ratings.json') -ApiKey ([string](Get-PlaylistProp $script:PlaylistCfg 'omdbApiKey' ''))
            if ($ratingFailure) { Write-Warning $ratingFailure }
        }
        catch { Write-Warning "IMDb and Rotten Tomatoes scores were not updated: $($_.Exception.Message)" }
        # What is in the notes needs no suggestion.
        $noteIds = { param([string]$Name) $path = Join-Path $script:PlaylistData $Name; if (Test-Path -LiteralPath $path) { try { [IO.File]::ReadAllText($path) | ConvertFrom-Json | ForEach-Object { $_ } | ForEach-Object { [string]$_.TmdbId } | Where-Object { $_ } } catch { } } }
        # The daily review of the JustWatch list; its picks join the shows to consider below.
        $review = $null
        try { foreach ($line in @(& (Join-Path $PSScriptRoot 'justwatch-import.ps1') -DataDirectory $script:PlaylistData -IfNewer)) { Write-Host $line } }
        catch { Write-Warning "The new JustWatch list was not read: $($_.Exception.Message)" }
        try {
            # One watched episode is enough for a show to count as watched.
            $watchedShowKeys = @($watchedSources | ForEach-Object { [string](Get-PlaylistProp $_ 'ShowKey' '') } | Where-Object { $_ } | Select-Object -Unique)
            $watchedShowIds = @($shows | Where-Object { $_.Watched -or [string]$_.Key -in $watchedShowKeys } | ForEach-Object Ids | Where-Object { $_ -like 'tmdb://*' } | Select-Object -Unique)
            $review = Get-PlaylistReview -ListPath (Join-Path $script:PlaylistData 'justwatch.json') -StatePath (Join-Path $script:PlaylistData 'review.json') -ChangesPath (Join-Path $script:PlaylistData 'page-changes.json') -Shows $shows -WatchedIds $watchedShowIds `
                -PopularPath (Join-Path $script:PlaylistData 'justwatch-popular-shows.json') -BrazilPath (Join-Path $script:PlaylistData 'justwatch-brazil-shows.json') -SkipIds @(& $noteIds 'series-tmdb.json')
            if ($review) {
                if ($review.Failed) { Write-Warning "TMDb could not be reached for $($review.Failed) show(s) of the daily review; retrying next run." }
                if ($review.SeenFailure) { Write-Warning $review.SeenFailure }
                $reviewFailure = Add-PlaylistRatings -Shows $review.Items -CachePath (Join-Path $script:PlaylistData 'ratings.json') -ApiKey ([string](Get-PlaylistProp $script:PlaylistCfg 'omdbApiKey' ''))
                if ($reviewFailure) { Write-Warning $reviewFailure }
            }
        }
        catch { Write-Warning "The daily review was not fully updated: $($_.Exception.Message)" }
        $movieReview = $null
        try {
            $movieReview = Get-PlaylistReview -Kind movies -ListPath (Join-Path $script:PlaylistData 'justwatch-movies.json') -StatePath (Join-Path $script:PlaylistData 'review-movies.json') -ChangesPath (Join-Path $script:PlaylistData 'page-changes.json') `
                -Shows @($library | Where-Object Type -eq 'movie') -WatchedIds $watchedMovieIds `
                -PopularPath (Join-Path $script:PlaylistData 'justwatch-popular-movies.json') -BrazilPath (Join-Path $script:PlaylistData 'justwatch-brazil-movies.json') -SkipIds @(& $noteIds 'filmes-tmdb.json')
            if ($movieReview) {
                if ($movieReview.Failed) { Write-Warning "TMDb could not be reached for $($movieReview.Failed) movie(s) of the daily review; retrying next run." }
                if ($movieReview.SeenFailure) { Write-Warning $movieReview.SeenFailure }
                $movieReviewFailure = Add-PlaylistRatings -Movies $movieReview.Items -CachePath (Join-Path $script:PlaylistData 'ratings.json') -ApiKey ([string](Get-PlaylistProp $script:PlaylistCfg 'omdbApiKey' ''))
                if ($movieReviewFailure) { Write-Warning $movieReviewFailure }
            }
        }
        catch { Write-Warning "The daily review of movies was not fully updated: $($_.Exception.Message)" }
        # Shows the user is only considering: facts, scores and headlines to help choose.
        $wantedShows = $null
        try {
            $wantedShows = Get-PlaylistWantedShows -ListPath (Join-Path $script:PlaylistData 'series.txt') -StatePath (Join-Path $script:PlaylistData 'series-tmdb.json') -Shows $shows -Picks @(if ($review) { $review.Next }) -AddedPath (Join-Path $script:PlaylistData 'series-added.json')
            if ($wantedShows.Failed) { Write-Warning "TMDb could not be reached for $($wantedShows.Failed) show(s) to consider; retrying next run." }
            $showFailure = Add-PlaylistRatings -Shows $wantedShows.Items -CachePath (Join-Path $script:PlaylistData 'ratings.json') -ApiKey ([string](Get-PlaylistProp $script:PlaylistCfg 'omdbApiKey' ''))
            if ($showFailure) { Write-Warning $showFailure }
            $progressFailure = Add-PlaylistShowProgress -Items $wantedShows.Items -CachePath (Join-Path $script:PlaylistData 'series-watched.json')
            if ($progressFailure) { Write-Warning $progressFailure }
            $newsFailure = Add-PlaylistShowNews -Items $wantedShows.Items -CachePath (Join-Path $script:PlaylistData 'series-news.json')
            if ($newsFailure) { Write-Warning $newsFailure }
        }
        catch { Write-Warning "Shows to consider were not fully updated: $($_.Exception.Message)" }
        # What fills the drives, for the dashboard at the top.
        $storage = $null
        try { $storage = Get-PlaylistStorage -HistoryDirectory (Join-Path $PSScriptRoot 'storage-history') -ConfigPath (Join-Path $PSScriptRoot 'config.json') -Library $library }
        catch { Write-Warning "The storage dashboard was not updated: $($_.Exception.Message)" }
        # When watching on frees enough for the next round. Only true while watched files are deleted by this run.
        try {
            if ($storage -and $state -and $driveSpace.Count -and (Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false)) {
                $forecast = Get-PlaylistForecast -Queue @($state.Queue) -Library $library -Retirements @($retirements + $recoveredRetirements) -Sizes $storage.Sizes `
                    -Free ([double]($driveSpace | Measure-Object Free -Sum).Sum) -StartGB ([int](Get-PlaylistProp $script:PlaylistCfg 'movieRoundMinFreeGB' 250))
                foreach ($step in $forecast.Next) {
                    # Without a poster the page shows the first letter.
                    try {
                        $isEpisode = $step.Item.Type -eq 'episode'
                        $owner = if ($isEpisode) { $shows | Where-Object { $_.Key -eq $step.Item.ShowKey } | Select-Object -First 1 } else { $step.Item }
                        $id = if ($owner) { Get-PlaylistProviderId $owner 'tmdb' }
                        if ($id) { $step.Poster = [string](Get-PlaylistProp (Get-PlaylistMetadata "$(if ($isEpisode) { 'tv' } else { 'movie' })/$id") 'poster_path' '') }
                    }
                    catch { }
                }
                $storage | Add-Member -NotePropertyName Forecast -NotePropertyValue $forecast -Force
            }
        }
        catch { Write-Warning "The green light forecast was not updated: $($_.Exception.Message)" }
        # Star Wars in story order: where the user is, what is next and what is coming.
        $starWars = $null
        try {
            $starWars = Get-PlaylistStarWars -OrderPath (Join-Path $PSScriptRoot 'star-wars-order.json') -StatePath (Join-Path $script:PlaylistData 'star-wars.json') -TimelinePath (Join-Path $script:PlaylistData 'star-wars-timeline.json') `
                -ViewsPath (Join-Path $script:PlaylistData 'star-wars-watched.json') -ChangesPath (Join-Path $script:PlaylistData 'page-changes.json') -Library $library -Shows $shows -WatchedIds $watchedMovieIds
            if ($starWars) {
                foreach ($warning in $starWars.Warnings) { Write-Warning $warning }
                $cachePath = Join-Path $script:PlaylistData 'ratings.json'; $omdbKey = [string](Get-PlaylistProp $script:PlaylistCfg 'omdbApiKey' '')
                $open = @($starWars.Items | Where-Object { $_.Released -and -not $_.Done })
                $sagaFailure = Add-PlaylistRatings -Movies @($open | Where-Object Type -eq 'movie') -Shows @($open | Where-Object Type -eq 'tv') -CachePath $cachePath -ApiKey $omdbKey
                if ($sagaFailure) { Write-Warning $sagaFailure }
            }
        }
        catch { Write-Warning "The Star Wars section was not fully updated: $($_.Exception.Message)" }
        # Say so on the page when the Keep sync stops working, or it would go unnoticed.
        $movieNote = ''; $syncedChange = ''
        try {
            $keepStatusPath = Join-Path $script:PlaylistData 'keep-sync.json'
            if (Test-Path -LiteralPath $keepStatusPath) {
                $keepStatus = [IO.File]::ReadAllText($keepStatusPath) | ConvertFrom-Json
                $syncedChange = [string](Get-PlaylistProp $keepStatus 'SyncedChange' '')
                $lastSync = ([string](Get-PlaylistProp $keepStatus 'LastSuccess' 'never')) -replace 'T(\d\d:\d\d).*', ' $1'
                $movieNote = "Synced with Google Keep: $lastSync."
                if (Get-PlaylistProp $keepStatus 'Error' '') { $movieNote = "Google Keep sync is failing. Last success: $lastSync. Reason: $($keepStatus.Error)" }
                elseif (Get-PlaylistProp $keepStatus 'ShowsError' '') { $movieNote += " The shows note could not be read: $($keepStatus.ShowsError)" }
            }
        }
        catch { }
        # The page's Remove and Add buttons write here, and keep_sync.py applies it.
        $changesPath = Join-Path $script:PlaylistData 'page-changes.json'
        if (-not (Test-Path -LiteralPath $changesPath)) { [IO.File]::WriteAllText($changesPath, "{`"app`": `"plex-balancer`", `"changes`": []}`n") }
        $page = @{
            Path = $downloadPath; DownloadItems = @($downloadItems); Notices = @($readyNotices); SearchUrl = [string](Get-PlaylistProp $script:PlaylistCfg 'downloadSearchUrl' '')
            Movies = $wantedMovies; MovieNote = $movieNote; Round = $movieRound; Drives = @($driveSpace); MovieStartGB = [int](Get-PlaylistProp $script:PlaylistCfg 'movieRoundMinFreeGB' 250)
            SyncedChange = $syncedChange; Shows = $wantedShows; Review = $review; MovieReview = $movieReview; StarWars = $starWars; Storage = $storage; CheckedAt = Get-Date
            Cycle = [pscustomobject]@{ Number = $newRounds.NextCycleNumber; Filled = @($newRounds.CycleConsumed).Count; Size = [int]$script:PlaylistCfg.rotationSize; Needed = [int](Get-PlaylistProp $newRounds 'NeededShows' 0) }
        }
        Invoke-PlaylistPageLock {
            Write-PlaylistDownloadList @page
            Save-PlaylistPageInput -Path (Join-Path $script:PlaylistData 'page-input.xml') -Page $page -Library $library
        }
    }

    if ($RecoverOnly -and -not $state) { throw 'Recovery requires an initialized intended queue. Run a preview/initial apply first.' }
    $desired = @()
    if ($RecoverOnly -or $unresolved.Count -or $hold) { if ($state) { $desired = @($state.Queue) } }
    else { $desired = @(Merge-PlaylistContinuation -BaseQueue @($state.BaseQueue) -Rounds $rounds -Movies @($moviePlan.Movies) -MovieAnchors @($roundMovieAnchors)) }
    # Resolve old round/movie records through stable IDs after any Plex section refresh.
    $resolvedDesired = @()
    foreach ($wanted in $desired) {
        $found = Resolve-PlaylistMedia $wanted $library
        if ($found -and -not (Test-PlaylistMediaPresent $found) -and $Apply -and -not $refreshedSections.ContainsKey([string]$found.SectionId)) {
            $sectionId = [string]$found.SectionId
            $refreshedSections[$sectionId] = Update-PlaylistLibrarySection $sectionId
            if ($refreshedSections[$sectionId]) {
                $library = @(Read-ManagedLibrary)
                $found = Resolve-PlaylistMedia $wanted $library
            }
        }
        if ($found) {
            $resolvedDesired += $found
            if (-not (Test-PlaylistMediaPresent $found)) {
                Add-PlaylistAlert ('file-unavailable-' + $found.Identity) ("Plex still lists $($found.Title), so it remains in the managed queue. Its reported file path is not accessible to this process: $($found.Paths -join ', '). File probing is skipped; playlist membership follows Plex's library record.")
            }
        }
        else { if ($wanted.Identity -notin $unresolved.Identity) { $unresolved += $wanted }; $resolvedDesired += $wanted }
    }
    $desired = $resolvedDesired
    if ($state) {
        [void](Assert-PlaylistBaseQueuePreserved -BaseQueue @($state.BaseQueue) -Desired $desired)
    }
    # Record each episode's cycle: saved entries first, then newly planned rounds.
    $keepCycleIds = @($stateMissing | Where-Object { $_ } | ForEach-Object { [string]$_.Identity })
    $rotationSize = [int](Get-PlaylistProp $script:PlaylistCfg 'rotationSize' 25)
    $episodeCycles = Get-PlaylistEpisodeCycles -Queue @(Get-PlaylistProp $state 'BaseQueue' @()) -Saved (Get-PlaylistProp $state 'EpisodeCycles') -Shows $shows `
        -CycleConsumed $cycleConsumed -NextCycleNumber $cycleNumber -RotationSize $rotationSize -KeepIds $keepCycleIds
    foreach ($round in @($newRounds.Rounds)) {
        foreach ($episode in @($round.Episodes)) {
            if (-not $episodeCycles.ContainsKey([string]$episode.Identity)) { $episodeCycles[[string]$episode.Identity] = [int]$round.Number }
        }
    }
    # Historical 4-episode blocks are normally reported only. With backfill on,
    # an available downloaded next episode is inserted at each hole so a deleted
    # show does not permanently leave the managed cadence short. Insertion never
    # reorders existing entries, and the filled queue becomes the new protected
    # base so a later run cannot remove the inserted items as "unwanted".
    $cadenceFills = [pscustomobject]@{ Queue = $desired; Filled = @(); Unfilled = @() }
    if ((Get-PlaylistProp $script:PlaylistCfg 'cadenceBackfill' $true) -and $state -and -not $RecoverOnly -and -not $unresolved.Count -and -not $hold) {
        $cadenceFills = Fill-PlaylistCadenceGaps -Queue $desired -Shows $shows -Episodes $episodes `
            -Cursors $cursors -ActiveIds @($newRounds.ActiveIds) -TvStatus $status `
            -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie) `
            -RotationSize $rotationSize -EpisodeCycles $episodeCycles -OpenCycle ([int]$newRounds.NextCycleNumber)
        if (@($cadenceFills.Filled).Count) {
            $desired = @($cadenceFills.Queue)
            foreach ($fill in @($cadenceFills.Filled)) {
                $ep = $fill.Episode
                $number = [long]$ep.Season * 10000 + [long]$ep.Episode
                $cursors[[string]$fill.Show.Identity] = $number
                $newRounds.Cursors[[string]$fill.Show.Identity] = $number
                if ($null -ne $fill.Cycle) { $episodeCycles[[string]$ep.Identity] = [int]$fill.Cycle }
                Add-PlaylistAlert ('cadence-backfill-' + $ep.Identity) ("Filled a short TV block between '{0}' and '{1}' with {2} S{3:00}E{4:00} '{5}'." -f $fill.PreviousMovie.Title, $fill.NextMovie.Title, $fill.Show.Title, $ep.Season, $ep.Episode, $ep.Title)
            }
        }
    }
    # Last ordering step, after every source of new or restored entries. The saved
    # queue is protected from losing items, NOT from having its order corrected:
    # preserving a wrong order would bring the same mistake back on every run.
    $orderRepaired = $false
    if (-not $RecoverOnly -and -not $unresolved.Count -and -not $hold) {
        $orderRepair = Repair-PlaylistEpisodeOrder -Queue $desired -Shows $shows -EpisodeCycles $episodeCycles -OpenCycle ([int]$newRounds.NextCycleNumber)
        $episodeCycles = $orderRepair.EpisodeCycles
        if (@($orderRepair.Moved).Count) {
            $orderRepaired = $true
            $desired = @($orderRepair.Queue)
            if ($showMovieAnchors.Count) { $desired = @(Set-PlaylistAnchoredMovieQueue -Queue $desired -Anchors $showMovieAnchors) }
            Add-PlaylistAlert 'episode-order-repair' ("Corrected the order of $(@($orderRepair.Moved).Count) queued episode(s): $(@($orderRepair.Moved | ForEach-Object Show | Select-Object -Unique | Sort-Object) -join ', '). Movies kept their positions.")
        }
        foreach ($duplicate in $orderRepair.Duplicates) {
            Add-PlaylistAlert ("cycle-duplicate-$($duplicate.Cycle)-$($duplicate.Show)") ("Cycle $($duplicate.Cycle) has $($duplicate.Count) episodes of $($duplicate.Show); no other cycle can take the extra one. Episode order is still correct.")
        }
    }
    foreach ($gap in @(if (-not $hold) { Get-PlaylistCadenceGaps -Queue $current -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie) })) {
        $key = 'cadence-gap-live-' + $gap.PreviousMovie.Identity + '-' + $gap.NextMovie.Identity
        Add-PlaylistAlert $key ("Managed live playlist cadence gap: {0} TV episodes between movie #{1} '{2}' and movie #{3} '{4}' (expected {5}). Review the managed order; no source-playlist or media changes were made." -f $gap.EpisodeCount,$gap.PreviousPosition,$gap.PreviousMovie.Title,$gap.NextPosition,$gap.NextMovie.Title,[int]$script:PlaylistCfg.episodesPerMovie)
    }
    foreach ($gap in @(if (-not $hold) { Get-PlaylistCadenceGaps -Queue $desired -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie) })) {
        $key = 'cadence-gap-intended-' + $gap.PreviousMovie.Identity + '-' + $gap.NextMovie.Identity
        Add-PlaylistAlert $key ("Managed intended playlist cadence gap: {0} TV episodes between movie #{1} '{2}' and movie #{3} '{4}' (expected {5}). Review the proposed order before applying." -f $gap.EpisodeCount,$gap.PreviousPosition,$gap.PreviousMovie.Title,$gap.NextPosition,$gap.NextMovie.Title,[int]$script:PlaylistCfg.episodesPerMovie)
    }
    $mediaIntegrityProbeCount = 0
    $mediaIntegrityFailureCount = 0
    if (Get-PlaylistProp $script:PlaylistCfg 'mediaIntegrityCheckEnabled' $false) {
        $mediaInfoPath = [string](Get-PlaylistProp $script:PlaylistCfg 'mediaInfoPath' '')
        if (-not $mediaInfoPath) {
            $mediaInfoCommand = Get-Command MediaInfo.exe -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($mediaInfoCommand) { $mediaInfoPath = $mediaInfoCommand.Source }
        }
        elseif (-not (Test-Path -LiteralPath $mediaInfoPath -PathType Leaf)) {
            $mediaInfoCommand = Get-Command $mediaInfoPath -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($mediaInfoCommand) { $mediaInfoPath = $mediaInfoCommand.Source }
        }
        if (-not $mediaInfoPath -or -not (Test-Path -LiteralPath $mediaInfoPath -PathType Leaf)) {
            Add-PlaylistAlert 'media-integrity-tool' 'Media integrity check skipped: configure mediaInfoPath or install MediaInfo.exe.'
        }
        else {
            $probeCache = @{}
            $probeCachePath = Join-Path $script:PlaylistData 'media-integrity-cache.json'
            if (Test-Path -LiteralPath $probeCachePath) {
                try {
                    $savedProbeCache = Get-Content -LiteralPath $probeCachePath -Raw | ConvertFrom-Json
                    foreach ($entry in $savedProbeCache.PSObject.Properties) { $probeCache[$entry.Name] = $entry.Value }
                } catch { $probeCache = @{} }
            }
            $probeCacheDirty = $false
            $countedProbePaths = @{}
            foreach ($item in $desired) {
                $partFailures = @()
                foreach ($path in @($item.Paths)) {
                    if (-not $path) { continue }
                    if (-not [IO.File]::Exists($path)) { continue } # Missing files are reported by the recovery guard above.
                    $fileInfo = [IO.FileInfo]::new($path)
                    $cacheKey = $path.ToLowerInvariant()
                    $cached = $probeCache[$cacheKey]
                    if (-not $cached -or [long]$cached.Length -ne $fileInfo.Length -or [long]$cached.LastWriteTimeUtcTicks -ne $fileInfo.LastWriteTimeUtc.Ticks) {
                        $probeCache[$cacheKey] = [pscustomobject]@{ Length=$fileInfo.Length; LastWriteTimeUtcTicks=$fileInfo.LastWriteTimeUtc.Ticks
                            Result=(Test-PlaylistMediaPartIntegrity -Path $path -MediaInfoPath $mediaInfoPath) }
                        $probeCacheDirty = $true
                        $cached = $probeCache[$cacheKey]
                    }
                    $probe = $cached.Result
                    if (-not $countedProbePaths.ContainsKey($cacheKey)) {
                        $countedProbePaths[$cacheKey] = $true
                        if ($probe.Available) {
                            $mediaIntegrityProbeCount++
                            if (-not $probe.Healthy) { $mediaIntegrityFailureCount++ }
                        }
                    }
                    if ($probe.Available -and -not $probe.Healthy) { $partFailures += ("{0}: {1}" -f [IO.Path]::GetFileName($path),$probe.Reason) }
                }
                if ($partFailures.Count) {
                    Add-PlaylistAlert ('media-integrity-' + $item.Identity) ("Possible damaged media for '$($item.Title)': $($partFailures -join '; '). Review or re-download the file; the manager will not modify it.")
                }
            }
            if ($probeCacheDirty) { Write-PlaylistJson -Path $probeCachePath -Value $probeCache }
        }
    }
    $duplicateIds = @($desired | Group-Object Identity | Where-Object Count -gt 1)
    if ($duplicateIds.Count) {
        throw "Refusing to write a playlist with duplicate identities: $($duplicateIds.Name -join ', ')"
    }
    $savedBase = @($state.BaseQueue)
    if (@($cadenceFills.Filled).Count -or $orderRepaired) { $savedBase = @($desired) }
    $candidate = [pscustomobject]@{ Version = 2; At = (Get-Date).ToString('o'); Server = $script:PlaylistBase
        SourceId = $script:SourcePlaylistId; TargetId = $script:ManagedPlaylistId; Queue = $desired
        BaseQueue = $savedBase
        Missing = @($stateMissing); MissingHistory = @($stateMissingHistory)
        Retired = @($retirements + $recoveredRetirements)
        Rounds = $rounds; Movies = @($moviePlan.Movies); Groups = $groups
        Cursors = $newRounds.Cursors; ActiveIds = $newRounds.ActiveIds
        CycleConsumed = @($newRounds.CycleConsumed); NextCycleNumber = $newRounds.NextCycleNumber
        EpisodeCycles = $episodeCycles
        DeletionEnabled = $false; Applied = $false }
    $ops = @(Get-PlaylistSyncOperations -Desired $desired -Current $current)
    $result = [pscustomobject]@{ At = (Get-Date).ToString('o'); Apply = [bool]$Apply; CurrentCount = $current.Count; DesiredCount = $desired.Count
        Rounds = $rounds.Count; AddedRounds = @($newRounds.Rounds).Count; AddedEpisodes = @($newRounds.Rounds | ForEach-Object { $_.Episodes } | ForEach-Object { $_ }).Count; Movies = @($moviePlan.Movies).Count
        Adds = @($ops | Where-Object Kind -eq 'add').Count; RemovesFromCopy = @($ops | Where-Object Kind -eq 'remove').Count
        Unresolved = $unresolved.Count; MediaProbeFiles = $mediaIntegrityProbeCount; MediaProbeFailures = $mediaIntegrityFailureCount
        DeferredMissing = @($deferred).Count; RestoredMissing = @($restored).Count; ReboundKeys = @($rebound).Count
        CadenceFills = @($cadenceFills.Filled).Count; UnfilledGaps = @($cadenceFills.Unfilled).Count
        CycleStopReasons = @($newRounds.Stop)
        Replacements = $newRounds.Replacements; Alerts = $script:PlaylistAlerts; Verified = $false }
    Write-PlaylistJson -Path (Join-Path $script:PlaylistData 'proposed-state.json') -Value $candidate
    Write-PlaylistJson -Path (Join-Path $script:PlaylistData 'last-result.json') -Value $result

    if ($Apply) {
        if ($unresolved.Count) {
            # Unresolved saved-queue items block full synchronization, but watched
            # retirement operates on the live managed head and must still run.
            $retiredCount = 0
            if ((Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false) -and (-not $RecoverOnly -or $retryPendingRetirement -or $RetireOneWatchedItem -or $RetireWatchedItems)) {
                $fresh = @(Read-ManagedItems $script:ManagedPlaylistId)
                if (($fresh.Key -join ',') -cne ($current.Key -join ',')) { throw 'Managed playlist changed during planning; retry without overwriting concurrent edits.' }
                $retiredCount = Invoke-AutomaticRetirement -Desired $fresh -State $candidate -StatePath $statePath -DataDirectory $script:PlaylistData -WatchedWindow $script:WatchedRetirementWindow -RetryExistingOnly:($RecoverOnly -and $retryPendingRetirement) -SingleHeadOnly:$RetireOneWatchedItem
                $desired = @($candidate.Queue)
                $result = Update-PlaylistResultAfterRetirement -Result $result -RetiredCount $retiredCount -DesiredCount $desired.Count -MovieCount @($candidate.Movies).Count
                Write-PlaylistJson -Path (Join-Path $script:PlaylistData 'last-result.json') -Value $result
            }
            $msg = 'Unresolved media remains. Notifications saved; existing playlist and intended state retained.'
            if ($retiredCount -gt 0) { $msg += " Watched retirement removed $retiredCount item(s) from the live head before this check." }
            throw $msg
        }
        if ($moviePlan.Stop) { throw 'Movie shortage prevents a valid complete queue; playlist unchanged.' }
        if (-not $desired.Count) { throw 'Refusing to clear a playlist with an empty proposal.' }
        # Optimistic concurrency check before the first mutation.
        $fresh = @(Read-ManagedItems $script:ManagedPlaylistId)
        if (($fresh.Key -join ',') -cne ($current.Key -join ',')) { throw 'Managed playlist changed during planning; retry without overwriting concurrent edits.' }
        # Durable intent BEFORE writes: interrupted updates can be retried safely.
        Write-PlaylistJson $statePath $candidate
        [void](Set-PlaylistIntendedItems -Desired $desired -Current $current)
        $sourceNow = @(Read-ManagedItems $script:SourcePlaylistId)
        if (($sourceNow.Key -join ',') -cne $originalSignature) {
            $completedRetirementIds = @($retirements + $recoveredRetirements | ForEach-Object { $_.Item.Identity })
            if (Test-PlaylistSourceMatchesAfterRetirements -Original $original -Current $sourceNow -RetiredIdentities $completedRetirementIds) {
                Write-Warning 'Plex removed only completed watched-retirement items from the source playlist after their media deletion; no source-playlist write was made.'
            }
            else { throw 'Original playlist changed concurrently beyond Plex pruning completed retirements; inspect before proceeding. This manager never writes to it.' }
        }
        # Set-PlaylistIntendedItems has verified the final managed order. Refresh
        # cadence notices from that verified queue so resolved gaps do not linger
        # in the status screen as if they were still live.
        foreach ($alertId in @($script:PlaylistAlerts.Keys | Where-Object { $_ -like 'cadence-gap-live-*' -or $_ -like 'cadence-gap-intended-*' })) {
            $script:PlaylistAlerts.Remove($alertId)
        }
        foreach ($gap in @(if (-not $hold) { Get-PlaylistCadenceGaps -Queue $desired -EpisodesPerMovie ([int]$script:PlaylistCfg.episodesPerMovie) })) {
            $key = 'cadence-gap-live-' + $gap.PreviousMovie.Identity + '-' + $gap.NextMovie.Identity
            Add-PlaylistAlert $key ("Managed live playlist cadence gap: {0} TV episodes between movie #{1} '{2}' and movie #{3} '{4}' (expected {5}). Review the managed order; no source-playlist or media changes were made." -f $gap.EpisodeCount,$gap.PreviousPosition,$gap.PreviousMovie.Title,$gap.NextPosition,$gap.NextMovie.Title,[int]$script:PlaylistCfg.episodesPerMovie)
        }
        $result.Alerts = $script:PlaylistAlerts
        Write-PlaylistJson -Path $alertPath -Value $script:PlaylistAlerts
        $candidate.Applied = $true; $result.Verified = $true
        Write-PlaylistJson $statePath $candidate
        foreach ($transaction in $recoveredRetirements) {
            $transaction.QueueUpdated = $true
            $transaction.Status = 'Complete'
            $transaction.PSObject.Properties.Remove('TransactionPath')
            Write-PlaylistJson (Join-Path $script:PlaylistData ('retirement-' + $transaction.Item.Key + '.json')) $transaction
        }
        Write-PlaylistJson -Path (Join-Path $script:PlaylistData 'last-result.json') -Value $result
    }
    $retiredCount = 0
    if ($Apply -and (Get-PlaylistProp $script:PlaylistCfg 'watchedFileDeletion' $false) -and (-not $RecoverOnly -or $retryPendingRetirement -or $RetireOneWatchedItem -or $RetireWatchedItems)) {
        $retiredCount = Invoke-AutomaticRetirement -Desired $desired -State $candidate -StatePath $statePath -DataDirectory $script:PlaylistData -WatchedWindow $script:WatchedRetirementWindow -RetryExistingOnly:($RecoverOnly -and $retryPendingRetirement) -SingleHeadOnly:$RetireOneWatchedItem
    }
    # The page was made before the deletions above.
    if ($retiredCount -gt 0 -and -not $RecoverOnly) {
        try { [void](Update-PlaylistPage -Root $PSScriptRoot -DataDirectory $script:PlaylistData) }
        catch { Write-Warning "The page does not show the last deletions yet: $($_.Exception.Message)" }
    }
    $desired = @($candidate.Queue)
    $result = Update-PlaylistResultAfterRetirement -Result $result -RetiredCount $retiredCount -DesiredCount $desired.Count -MovieCount @($candidate.Movies).Count
    Write-PlaylistJson -Path (Join-Path $script:PlaylistData 'last-result.json') -Value $result

    $lines = @('# Managed playlist proposal', '', "Generated: $($result.At)", "Apply: $Apply; verified: $($result.Verified)",
        "Current: $($current.Count); intended: $($desired.Count); newly planned cycle segments: $($rounds.Count); movies: $($result.Movies)", '', '## Notifications')
    foreach ($id in $script:PlaylistAlerts.Keys) { $lines += '- ' + $script:PlaylistAlerts[$id] }
    $lines += @('', '## Intended order')
    for ($i = 0; $i -lt $desired.Count; $i++) {
        $e = $desired[$i]
        $label = if ($e.Type -eq 'episode') { '{0} S{1:00}E{2:00} - {3}' -f $e.Show, $e.Season, $e.Episode, $e.Title } else { $e.Title }
        $lines += ('{0}. {1}' -f ($i + 1), $label)
    }
    [IO.File]::WriteAllText((Join-Path $script:PlaylistData 'queue.md'), ($lines -join "`r`n"), [Text.UTF8Encoding]::new($false))
    "Managed copy: $($script:PlaylistCfg.managedPlaylist); apply=$Apply; verified=$($result.Verified)"
    "New episodes=$($result.AddedEpisodes), movies=$($result.Movies), intended=$($desired.Count), add=$($result.Adds), remove from copy=$($result.RemovesFromCopy)"
    "Reports and durable intent: $script:PlaylistData"
}
finally {
    if ($held) { try { $mutex.ReleaseMutex() } catch { } }
    $mutex.Dispose()
}
