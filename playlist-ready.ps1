<#
.SYNOPSIS
    Moves playlist items that are about to be watched off a drive that reads old
    files too slowly to play them.

.DESCRIPTION
    K: reads files at full speed for about six weeks after they are written and at
    a few MB/s after that (measured on 2026-12-28). This looks at the first items
    of the managed playlist and moves the old ones on such a drive to a fast one.

    The original stays playable all along. The copy is written under a name Plex
    ignores, checked against the original by SHA256, then renamed. The original is
    deleted only after Plex lists the copy on the SAME library item. Anything else
    undoes the rename and leaves the original as it was.

    The switch happens under the balancer's lock. reconcile.ps1 removes one of any
    two equal files, and the watched-file cleanup skips items with two paths, so
    neither may ever see both copies. The long copy does not hold that lock: it
    keeps the original open, which the balancer takes as "in use".

    Settings are in "playlistReady" in playlist.config.json. Nothing is copied
    without -Apply, nor while "enabled" is false.

.PARAMETER OnlyFile
    Handle just this file, whatever its age or position, even while "enabled" is
    false. The balancer may move it again afterwards. Meant for trying this out.

.EXAMPLE
    .\playlist-ready.ps1            # show what would be copied
    .\playlist-ready.ps1 -Apply
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$Apply, [string]$OnlyFile)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'playlist-lib.ps1')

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

function Get-ReadyProtected {
    # Files put on a fast drive stay there until watched, unless the item left the
    # part of the playlist this looks at. The balancer reads this list.
    param([object[]]$Protected, [object[]]$Queue, [int]$LookAhead)
    $near = @($Queue | Select-Object -First $LookAhead | ForEach-Object { [string]$_.Identity })
    return @($Protected | Where-Object { $_ -and [IO.File]::Exists([string]$_.Path) -and [string]$_.Identity -in $near })
}

function Copy-ReadyFile {
    # Copies and checks. Wait is called every few seconds and returns only when it is
    # fine to keep reading; it throws to give up. The unfinished copy never survives a failure.
    param([string]$Source, [string]$Temp, [scriptblock]$Wait)
    $in = $null; $out = $null; $done = $false
    $hasher = [Security.Cryptography.SHA256]::Create(); $checker = [Security.Cryptography.SHA256]::Create()
    try {
        # Others may read the original meanwhile, but nobody may change or remove it.
        $in = [IO.FileStream]::new($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, [IO.FileOptions]::SequentialScan)
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Temp))
        $out = [IO.FileStream]::new($Temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        # Take the room now, so that nothing else can fill the drive halfway.
        $out.SetLength($in.Length)
        $buffer = [byte[]]::new(4MB); $clock = [Diagnostics.Stopwatch]::StartNew(); $total = 0L
        while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $out.Write($buffer, 0, $read); [void]$hasher.TransformBlock($buffer, 0, $read, $null, 0); $total += $read
            if ($clock.Elapsed.TotalSeconds -ge 10) { & $Wait; $clock.Restart() }
        }
        [void]$hasher.TransformFinalBlock($buffer, 0, 0)
        if ($total -ne $in.Length) { throw 'The original could not be read to its end.' }
        $out.Flush($true); $out.Position = 0
        $copied = [BitConverter]::ToString($checker.ComputeHash($out))
        if ($copied -cne [BitConverter]::ToString($hasher.Hash)) { throw 'The copy does not match the original.' }
        $out.Dispose(); $out = $null
        [IO.File]::SetLastWriteTimeUtc($Temp, [IO.File]::GetLastWriteTimeUtc($Source))
        $done = $true
    }
    finally {
        if ($out) { $out.Dispose() }
        if ($in) { $in.Dispose() }
        $hasher.Dispose(); $checker.Dispose()
        if (-not $done -and [IO.File]::Exists($Temp)) { [IO.File]::Delete($Temp) }
    }
}

function Get-ReadyItem {
    # The library item as Plex has it now, or nothing when Plex does not know the key.
    param([string]$Key)
    try { $answer = Invoke-PlaylistPlex "/library/metadata/$Key`?includeGuids=1" }
    catch {
        if ($_.Exception -is [Net.WebException] -and $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return $null }
        throw
    }
    $node = $answer.SelectSingleNode('Video')
    if ($node) { return Convert-PlaylistMedia $node $answer.GetAttribute('librarySectionID') }
}

function Get-ReadyPlaying {
    # Every file being played, paused ones included. Sessions do not always name the
    # file, so it comes from the library item.
    foreach ($video in @((Invoke-PlaylistPlex '/status/sessions').SelectNodes('Video'))) {
        $key = $video.GetAttribute('ratingKey')
        if ($key -match '^\d+$') { $item = Get-ReadyItem $key; if ($item) { $item.Paths } }
        foreach ($part in $video.SelectNodes('Media/Part')) { if ($part.GetAttribute('file')) { $part.GetAttribute('file') } }
    }
}

function Update-ReadyFolder {
    param([string]$SectionId, [string]$File)
    $folder = [IO.Path]::GetDirectoryName($File)
    [void](Invoke-PlaylistPlex ("/library/sections/{0}/refresh?path={1}" -f $SectionId, [uri]::EscapeDataString($folder)))
}

function Wait-ReadyItem {
    # Waits until Plex lists the item the way Test wants it.
    param([string]$Key, [scriptblock]$Test, [int]$Seconds)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        $item = Get-ReadyItem $Key
        if ($item -and (& $Test $item)) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds 2
    }
}

function Switch-ReadyFile {
    # Call only while holding the balancer's lock. Returns 'done', 'playing' (try later,
    # nothing changed) or throws with the original still in place.
    param([string]$Key, [string]$Source, [string]$Temp, [string]$Dest, [long]$Size, [datetime]$Written, [int]$Seconds = 180, [scriptblock]$BeforeDelete)
    $item = Get-ReadyItem $Key
    if (-not $item -or @($item.Paths).Count -ne 1 -or $item.Paths[0] -ne $Source) { throw 'Plex no longer lists the original the way it did.' }
    if ($item.Watched) { throw 'It was watched in the meantime.' }
    $now = [IO.FileInfo]::new($Source)
    if (-not $now.Exists -or $now.Length -ne $Size -or $now.LastWriteTimeUtc -ne $Written) { throw 'The original changed in the meantime.' }
    if ([IO.File]::Exists($Dest)) { throw "There is already a file at $Dest." }
    if ($Source -in @(Get-ReadyPlaying)) { return 'playing' }

    [IO.File]::Move($Temp, $Dest)
    $deleted = $false
    try {
        Update-ReadyFolder $item.SectionId $Dest
        if (-not (Wait-ReadyItem $Key { param($Now) $Dest -in @($Now.Paths) } $Seconds)) { throw 'Plex did not add the copy to the same library item.' }
        if ([IO.FileInfo]::new($Dest).Length -ne $Size) { throw 'The copy changed size.' }
        if ($Source -in @(Get-ReadyPlaying)) { throw 'Playing started during the switch.' }
        if ($BeforeDelete) { & $BeforeDelete }
        # Fails, instead of deleting, while any program has the original open.
        for ($try = 1; -not $deleted; $try++) {
            try { [void](Remove-PlaylistRetirementFile -Path $Source); $deleted = $true }
            catch {
                if (-not [IO.File]::Exists($Source)) { $deleted = $true }
                elseif ($try -ge 10) { throw }
                else { Start-Sleep -Seconds 1 }
            }
        }
    }
    finally {
        # Never leave both: the repair script would remove either of them.
        if (-not $deleted -and [IO.File]::Exists($Source)) {
            [IO.File]::Delete($Dest)
            try { Update-ReadyFolder $item.SectionId $Dest } catch { Write-Warning 'Plex could not be told that the copy was undone.' }
        }
    }
    # The copy is in place whatever happens from here on; the playlist manager also refreshes.
    try {
        Update-ReadyFolder $item.SectionId $Source
        if (-not (Wait-ReadyItem $Key { param($Now) @($Now.Paths).Count -eq 1 -and $Now.Paths[0] -eq $Dest } $Seconds)) { Write-Warning 'Plex still lists the old place; the playlist manager will refresh it.' }
    }
    catch { Write-Warning "Plex was not refreshed after the switch: $($_.Exception.Message)" }
    return 'done'
}

function Remove-ReadyEmptyFolders {
    # Season and show folders left empty. Deleting without recursion fails on anything else.
    param([string]$File, [string]$Root)
    $folder = [IO.Path]::GetDirectoryName($File)
    while ($folder -and $folder.StartsWith($Root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        try { [IO.Directory]::Delete($folder, $false) } catch { return }
        $folder = [IO.Path]::GetDirectoryName($folder)
    }
}

# ------------------------------------------------------------------- run ----
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'playlist.config.json' }
$script:PlaylistCfg = [IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$mainConfig = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'config.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
$settings = Get-ReadySettings $script:PlaylistCfg
$script:PlaylistBase = ([string]$script:PlaylistCfg.serverUrl).TrimEnd('/')
$token = $env:PLEX_TOKEN
if (-not $token) { $token = (Get-ItemProperty 'HKCU:\Software\Plex, Inc.\Plex Media Server' -ErrorAction SilentlyContinue).PlexOnlineToken }
if (-not $token) { throw 'No Plex token available.' }
$script:PlaylistHeaders = @{ 'X-Plex-Token' = $token; Accept = 'application/xml' }
$data = Join-Path $PSScriptRoot 'playlist-data'
$readyPath = Join-Path $data 'ready.json'
$suffix = '.plexready'

$own = [Threading.Mutex]::new($false, 'Global\PlexPlaylistReady'); $ownHeld = $false
try {
    try { $ownHeld = $own.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownHeld = $true }
    if (-not $ownHeld) { 'Another copy is still running - nothing to do.'; return }

    $saved = if ([IO.File]::Exists($readyPath)) { [IO.File]::ReadAllText($readyPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } else { $null }
    $protected = @(Get-PlaylistProp $saved 'Protected' @())
    # A copy cut short by a shutdown. The suffix is ours alone.
    $stale = [string](Get-PlaylistProp $saved 'Copying' '')
    if ($Apply -and $stale.EndsWith($suffix) -and [IO.File]::Exists($stale)) { [IO.File]::Delete($stale); "Removed an unfinished copy: $stale" }

    $queue = @(([IO.File]::ReadAllText((Join-Path $data 'state.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).Queue)
    $free = @{}
    foreach ($letter in $settings.Destinations) { try { $drive = [IO.DriveInfo]::new($letter); if ($drive.IsReady) { $free[$letter] = [long]$drive.AvailableFreeSpace } } catch { } }
    $fileInfo = { param($Path) $f = [IO.FileInfo]::new($Path); if ($f.Exists) { [pscustomobject]@{ Size = $f.Length; Days = ((Get-Date) - $f.CreationTime).TotalDays } } }

    if ($OnlyFile) {
        $OnlyFile = [IO.Path]::GetFullPath($OnlyFile); $found = $null
        foreach ($section in @((Invoke-PlaylistPlex '/library/sections').SelectNodes('Directory') | Where-Object { $_.GetAttribute('type') -in @('movie', 'show') })) {
            $id = $section.GetAttribute('key'); $kind = if ($section.GetAttribute('type') -eq 'show') { 4 } else { 1 }
            $node = @(Get-PlaylistPlexItems "/library/sections/$id/all?type=$kind&includeGuids=1" | Where-Object { @($_.SelectNodes('Media/Part') | Where-Object { $_.GetAttribute('file') -eq $OnlyFile }).Count } | Select-Object -First 1)
            if ($node.Count) { $found = Convert-PlaylistMedia $node[0] $id }
        }
        if (-not $found) { throw "Plex does not list $OnlyFile." }
        $settings.MinDays = 0; $settings.Sources = @($OnlyFile.Substring(0, 2).ToUpperInvariant())
        $plan = Get-ReadyPlan -Queue @($found) -Libraries @($mainConfig.libraries) -Settings $settings -Free $free -FileInfo $fileInfo
    }
    else {
        $protected = @(Get-ReadyProtected -Protected $protected -Queue $queue -LookAhead $settings.LookAhead)
        $plan = Get-ReadyPlan -Queue $queue -Libraries @($mainConfig.libraries) -Settings $settings -Free $free -FileInfo $fileInfo
    }

    foreach ($job in $plan.Copy) { "Number $($job.Position): $($job.Name) ($([math]::Round($job.Size / 1GB, 1)) GB) $($job.Source.Substring(0, 2)) -> $($job.Target.Path)" }
    foreach ($notice in $plan.Notices) { $notice }
    if (-not $plan.Copy.Count -and -not $plan.Notices.Count) { 'Nothing near the top of the playlist needs to be moved.' }
    if (-not $Apply) { 'Preview only: nothing was copied. -Apply does it.'; return }
    if (-not $settings.Enabled -and -not $OnlyFile) { 'Copying is off: set playlistReady.enabled to true in playlist.config.json.'; return }

    $save = {
        param([string]$Copying = '')
        Write-PlaylistJson $readyPath ([pscustomobject]@{ At = (Get-Date).ToString('o'); Copying = $Copying; Protected = @($protected); Notices = @($notices) })
    }
    # A one-file try must not replace what the last real run had to say.
    $notices = @(if ($OnlyFile) { Get-PlaylistProp $saved 'Notices' @() } else { $plan.Notices })
    & $save
    $deadline = (Get-Date).AddHours($settings.MaxHours); $failed = 0
    $waitWhilePlaying = {
        # Reading a slow drive twice at once would spoil what is being watched from it.
        while (@(Get-ReadyPlaying | Where-Object { $_.Substring(0, 2) -eq $job.Source.Substring(0, 2) }).Count) {
            if ((Get-Date) -ge $deadline) { throw 'Something was playing from the same drive for too long.' }
            Start-Sleep -Seconds 30
        }
        if ((Get-Date) -ge $deadline) { throw 'It took too long.' }
    }
    foreach ($job in $plan.Copy) {
        $temp = $job.Target.Path + $suffix; $dest = $job.Target.Path
        try {
            $live = Get-ReadyItem $job.Item.Key
            if (-not $live -or @($live.Paths).Count -ne 1 -or $live.Paths[0] -ne $job.Source) { throw 'Plex lists it differently now.' }
            if ([IO.File]::Exists($dest)) { throw "There is already a file at $dest." }
            $before = [IO.FileInfo]::new($job.Source); $written = $before.LastWriteTimeUtc
            & $save $temp
            & $waitWhilePlaying
            $clock = [Diagnostics.Stopwatch]::StartNew()
            Copy-ReadyFile -Source $job.Source -Temp $temp -Wait $waitWhilePlaying
            "Copied and checked $($job.Name) in $([math]::Round($clock.Elapsed.TotalMinutes, 1)) min."

            $result = ''
            while ($result -ne 'done') {
                & $waitWhilePlaying
                $main = [Threading.Mutex]::new($false, 'Global\PlexBalancer'); $mainHeld = $false
                try {
                    try { $mainHeld = $main.WaitOne([timespan]::FromMinutes(5)) } catch [Threading.AbandonedMutexException] { $mainHeld = $true }
                    if ($mainHeld) {
                        $protect = {
                            if (-not $OnlyFile) { $script:readyEntry = [pscustomobject]@{ Path = $dest; Identity = [string]$job.Item.Identity; At = (Get-Date).ToString('o') } }
                        }
                        $script:readyEntry = $null
                        $result = Switch-ReadyFile -Key $job.Item.Key -Source $job.Source -Temp $temp -Dest $dest -Size $job.Size -Written $written -BeforeDelete $protect
                        if ($result -eq 'done') {
                            # Saved before the lock is released, so the balancer never sees it unprotected.
                            if ($script:readyEntry) { $protected = @($protected) + $script:readyEntry }
                            & $save
                            $entry = [ordered]@{ at = (Get-Date).ToString('o'); event = 'moved'; apply = $true; library = $job.Target.Library
                                kind = $(if ($job.Item.Type -eq 'episode') { 'episode' } else { 'file' }); source = $job.Source; dest = $dest; sizeGB = [math]::Round($job.Size / 1GB, 2); by = 'playlist-ready' }
                            $logs = Join-Path $PSScriptRoot 'logs'; [void][IO.Directory]::CreateDirectory($logs)
                            Add-Content -LiteralPath (Join-Path $logs "moves-$(Get-Date -Format 'yyyyMMdd').jsonl") -Value ($entry | ConvertTo-Json -Compress) -Encoding UTF8
                            Remove-ReadyEmptyFolders -File $job.Source -Root $job.Target.Root
                        }
                    }
                }
                finally { if ($mainHeld) { try { $main.ReleaseMutex() } catch { } }; $main.Dispose() }
                if ($result -ne 'done') { if ((Get-Date) -ge $deadline) { throw 'The switch could not be made in time.' }; Start-Sleep -Seconds 15 }
            }
            "Ready: $($job.Name) now plays from $($job.Target.Drive)"
        }
        catch {
            $failed++
            if ([IO.File]::Exists($temp)) { try { [IO.File]::Delete($temp) } catch { } }
            Write-Warning "$($job.Name) was not moved: $($_.Exception.Message)"
            if (-not $OnlyFile) { $notices = @($notices) + "'$($job.Name)' could not be moved off $($job.Source.Substring(0, 2)): $($_.Exception.Message) It will be tried again." }
            & $save
        }
    }
    if ($failed) { exit 1 }
}
finally {
    if ($ownHeld) { try { $own.ReleaseMutex() } catch { } }
    $own.Dispose()
}
