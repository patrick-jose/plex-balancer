# Makes LIBRARY-MANAGER.html again in seconds, from what the last playlist run saved.
#
#   powershell -ExecutionPolicy Bypass -File .\page-refresh.ps1            after a change to how the page looks
#   powershell -ExecutionPolicy Bypass -File .\page-refresh.ps1 -Live      also scan the drives and ask Plex
#   powershell -ExecutionPolicy Bypass -File .\page-refresh.ps1 -Setup     do -Live every 5 minutes from now on
#   powershell -ExecutionPolicy Bypass -File .\page-refresh.ps1 -Remove    undo the setup
#
# It uses the code as it is now and renews the space on the drives, the files, the deletions and the state of
# the JustWatch sync. With -Live it also renews the latest changes, what was watched, what is up next and what
# has arrived. It never touches the playlist or any media. watch.ps1 calls it at the end of every cycle too.
[CmdletBinding()]
param([string]$DataDirectory, [switch]$Live, [switch]$Setup, [switch]$Remove, [ValidateRange(1, 60)][int]$Minutes = 5)
$ErrorActionPreference = 'Stop'
$name = 'PlexLibraryPageRefresh'
if ($Setup -or $Remove) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $name -Confirm:$false }
    if ($Remove) { Write-Host 'Removed: the page is renewed by the hourly run only.'; exit 0 }
    # Through conhost, so that no window flashes every few minutes.
    $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" -Argument "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Live" -WorkingDirectory $PSScriptRoot
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
    [void](Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings)
    Write-Host "Set up: the page is renewed every $Minutes minutes."
    exit 0
}

. (Join-Path $PSScriptRoot 'playlist-lib.ps1')
if (-not $DataDirectory) { $DataDirectory = Join-Path $PSScriptRoot 'playlist-data' }
$now = $null
if ($Live) {
    # Files on their way between drives would look removed and added. The lock is only looked at, never kept:
    # an hourly run that finds it taken skips its whole cycle.
    $running = $false; $mutex = $null
    if ([Threading.Mutex]::TryOpenExisting('Global\PlexBalancer', [ref]$mutex)) {
        try { if ($mutex.WaitOne(0)) { $mutex.ReleaseMutex() } else { $running = $true } }
        catch [Threading.AbandonedMutexException] { $mutex.ReleaseMutex() }
        finally { $mutex.Dispose() }
    }
    if (-not $running) {
        try { & (Join-Path $PSScriptRoot 'storage-history.ps1') -MinIntervalMinutes 1 | Where-Object { $_ -like 'storage history*' } }
        catch { Write-Warning "The drives were not scanned: $($_.Exception.Message)" }
    }
    try {
        $script:PlaylistCfg = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'playlist.config.json')) | ConvertFrom-Json
        $script:PlaylistData = $DataDirectory
        $script:PlaylistBase = ([string]$script:PlaylistCfg.serverUrl).TrimEnd('/')
        $token = $env:PLEX_TOKEN
        if (-not $token) { $token = (Get-ItemProperty 'HKCU:\Software\Plex, Inc.\Plex Media Server' -ErrorAction SilentlyContinue).PlexOnlineToken }
        $script:PlaylistHeaders = @{ 'X-Plex-Token' = $token; Accept = 'application/xml' }
        $now = Read-PlaylistPlexNow
    }
    catch { Write-Warning "Plex did not answer, so its last answers stay: $($_.Exception.Message)" }
}
if (Update-PlaylistPage -Root $PSScriptRoot -DataDirectory $DataDirectory -Now $now) { Write-Host 'The page was renewed.' }
else { Write-Host 'Nothing to renew yet: the next playlist run makes the page.' }
