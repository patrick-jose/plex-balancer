# playlist-ready.ps1: which files are moved off a slow drive before they are watched,
# and that the original survives everything that can go wrong on the way.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
. (Lift-Functions -Script 'playlist-ready.ps1' -Names @('Get-ReadyProtected', 'Copy-ReadyFile', 'Wait-ReadyItem', 'Switch-ReadyFile', 'Remove-ReadyEmptyFolders'))

# ---- 1. settings ------------------------------------------------------------
$settings = Get-ReadySettings ([pscustomobject]@{})
Assert-False 'off unless switched on' $settings.Enabled
Assert-Equal 'only K: by default' ($settings.Sources -join ',') 'K:'
Assert-Equal 'C: first, then H: D: F: G:' ($settings.Destinations -join ',') 'C:,H:,D:,F:,G:'
$settings.KeepFreeGB['C:'] = 5

# ---- 2. what is moved, and where to -----------------------------------------
$libraries = @([pscustomobject]@{ name = 'Films'; unit = 'file'; roots = @('C:\Dl\Films', 'H:\Films', 'K:\Films') }, [pscustomobject]@{ name = 'TV'; unit = 'show'; roots = @('C:\Dl\TV', 'H:\TV', 'K:\TV') })
$script:files = @{}
function New-Item2($Name, $Path, $GB, $Days, $Type = 'movie') {
    $script:files[$Path] = [pscustomobject]@{ Size = [long]($GB * 1GB); Days = $Days }
    [pscustomobject]@{ Identity = $Name; Key = '1'; Type = $Type; Title = $Name; Show = $Name; Season = 1; Episode = 2; Watched = $false; Paths = @($Path) }
}
$fileInfo = { param($Path) $script:files[$Path] }
$queue = @(
    New-Item2 'Old' 'K:\Films\old.mkv' 10 90
    New-Item2 'Fresh' 'K:\Films\fresh.mkv' 10 5
    New-Item2 'Elsewhere' 'F:\Films\f.mkv' 10 400
    New-Item2 'Series' 'K:\TV\Series\Season 1\e2.mkv' 8 90 'episode'
)
$plan = Get-ReadyPlan -Queue $queue -Libraries $libraries -Settings $settings -Free @{ 'C:' = 16GB; 'H:' = 50GB } -FileInfo $fileInfo
Assert-Equal 'only the old files on K: are moved' (@($plan.Copy | ForEach-Object Name) -join ',') 'Old,Series S01E02'
Assert-Equal 'C: is taken while it has room' $plan.Copy[0].Target.Path 'C:\Dl\Films\old.mkv'
Assert-Equal 'room already promised is not promised twice; folders are kept' $plan.Copy[1].Target.Path 'H:\TV\Series\Season 1\e2.mkv'
$plan = Get-ReadyPlan -Queue $queue -Libraries $libraries -Settings $settings -Free @{ 'C:' = 14GB } -FileInfo $fileInfo
Assert-Equal 'the room kept free on C: is respected' (@($plan.Copy | ForEach-Object Name) -join ',') 'Series S01E02'
Assert-True 'and the missing room is asked for' ($plan.Notices[0] -match "'Old' is number 1 .* needs 1 GB more free on C:")
$queue[0].Watched = $true
Assert-Equal 'a watched item is left alone' (@((Get-ReadyPlan -Queue $queue -Libraries $libraries -Settings $settings -Free @{ 'C:' = 90GB } -FileInfo $fileInfo).Copy).Count) 1
$filler = @(1..10 | ForEach-Object { New-Item2 "x$_" "F:\Films\x$_.mkv" 1 1 })
$late = @($filler) + @(New-Item2 'Late' 'K:\Films\late.mkv' 30 90)
$plan = Get-ReadyPlan -Queue $late -Libraries $libraries -Settings $settings -Free @{ 'C:' = 90GB } -FileInfo $fileInfo
Assert-Equal 'number 11 waits its turn' ($plan.Copy.Count + $plan.Notices.Count) 0
$plan = Get-ReadyPlan -Queue $late -Libraries $libraries -Settings $settings -Free @{ 'C:' = 9GB } -FileInfo $fileInfo
Assert-Equal 'but a lack of room is announced early' $plan.Notices.Count 1

# What the page says is measured when it is built, not copied from the last run.
$slow = @(New-Item2 'Slow' 'K:\Films\slow.mkv' 30 90)
$saved = [pscustomobject]@{ Copying = ''; Notices = @("'Slow' is number 1 in the playlist and too slow to play from K:. It needs 14 GB more free on C: to be moved there.", "'Bad' could not be moved off K:: error It will be tried again.") }
$ask = { param($FreeC) @(Get-ReadyNotices -Queue $slow -Libraries $libraries -Settings $settings -Saved $saved -Free @{ 'C:' = $FreeC } -FileInfo $fileInfo) }
Assert-Equal 'nothing is announced while moving is off' (& $ask 1GB).Count 0
$settings.Enabled = $true
$said = @(& $ask 33GB)
Assert-True 'the page asks for the room missing now' ($said.Count -eq 2 -and $said[0] -match 'needs 2 GB more')
Assert-True 'and repeats a failed move' ($said[1] -match "'Bad' could not be moved")
Assert-Equal 'enough room: the old request is gone' @(& $ask 40GB).Count 1
$saved.Copying = Join-Path ([IO.Path]::GetTempPath()) 'slow.mkv.plexready'
[IO.File]::WriteAllText($saved.Copying, 'x')
try { Assert-Equal 'a film being copied does not ask for its room again' @(& $ask 5GB).Count 1 } finally { [IO.File]::Delete($saved.Copying) }

$dir = Join-Path ([IO.Path]::GetTempPath()) ('ready-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory("$dir\slow\Show\S1"); [void][IO.Directory]::CreateDirectory("$dir\fast")
try {
    $source = "$dir\slow\Show\S1\a.mkv"; $dest = "$dir\fast\a.mkv"; $temp = "$dest.plexready"
    $bytes = [byte[]]::new(9MB + 123); [Random]::new(1).NextBytes($bytes)
    $reset = {
        foreach ($f in $dest, $temp) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($source)); [IO.File]::WriteAllBytes($source, $bytes)
        $script:written = [IO.FileInfo]::new($source).LastWriteTimeUtc
        $script:watched = $false; $script:playing = @(); $script:merge = $true; $script:refreshed = 0
        Copy-ReadyFile -Source $source -Temp $temp -Wait { }
    }

    # ---- 3. the copy --------------------------------------------------------
    & $reset
    Assert-Equal 'the copy is identical' (Get-FileHash $temp).Hash (Get-FileHash $source).Hash
    Assert-Equal 'and keeps its date' ([IO.File]::GetLastWriteTimeUtc($temp)) $script:written
    [IO.File]::Delete($temp); $failed = $false
    try { Copy-ReadyFile -Source "$dir\none.mkv" -Temp $temp -Wait { } } catch { $failed = $true }
    Assert-True 'an unreadable original fails' ($failed -and -not [IO.File]::Exists($temp))

    # ---- 4. the switch, against a pretend Plex ------------------------------
    function Get-ReadyItem { param([string]$Key)
        $paths = @(@($source, $dest) | Where-Object { [IO.File]::Exists($_) -and ($_ -ne $dest -or $script:merge) })
        [pscustomobject]@{ Key = $Key; SectionId = '1'; Watched = $script:watched; Paths = $paths } }
    function Get-ReadyPlaying { $script:playing }
    function Update-ReadyFolder { param($SectionId, $File) $script:refreshed++ }
    $switch = { Switch-ReadyFile -Key '1' -Source $source -Temp $temp -Dest $dest -Size $bytes.Length -Written $script:written -Seconds 1 }
    $where = { "$(if ([IO.File]::Exists($source)) { 'original' })$(if ([IO.File]::Exists($dest)) { 'copy' })" }

    & $reset
    Assert-Equal 'the switch succeeds' (& $switch) 'done'
    Assert-Equal 'and leaves only the copy' (& $where) 'copy'
    Remove-ReadyEmptyFolders -File $source -Root "$dir\slow"
    Assert-True 'empty show folders go, the library folder stays' (-not [IO.Directory]::Exists("$dir\slow\Show") -and [IO.Directory]::Exists("$dir\slow"))

    & $reset; $script:playing = @($source)
    Assert-Equal 'nothing is switched while it plays' "$(& $switch) $(& $where)" 'playing original'
    Assert-True 'and the finished copy is kept for later' ([IO.File]::Exists($temp))

    $attempt = { try { [void](& $switch); 'no error' } catch { & $where } }
    & $reset; $script:merge = $false
    Assert-Equal 'a separate item in Plex undoes the copy' (& $attempt) 'original'
    & $reset; $script:watched = $true
    Assert-Equal 'watched meanwhile: original left for the cleanup' (& $attempt) 'original'
    & $reset; [IO.File]::AppendAllText($source, 'x')
    Assert-Equal 'a changed original is kept' (& $attempt) 'original'
    & $reset; $hold = [IO.File]::Open($source, 'Open', 'Read', 'Read')
    try { Assert-Equal 'an original in use is kept, the copy undone' (& $attempt) 'original' } finally { $hold.Dispose() }
    & $reset; [IO.File]::WriteAllText($dest, 'other'); [void](& $attempt)
    Assert-Equal 'an existing file is never replaced' ([IO.File]::ReadAllText($dest)) 'other'

    # ---- 5. protection from the balancer --------------------------------------
    [IO.File]::WriteAllText($dest, 'x')
    $entry = [pscustomobject]@{ Path = $dest; Identity = 'Late' }
    Assert-Equal 'kept while its item is near' @(Get-ReadyProtected -Protected @($entry) -Queue $late -LookAhead 40).Count 1
    Assert-Equal 'released once it is far or gone' @(Get-ReadyProtected -Protected @($entry) -Queue $late -LookAhead 5).Count 0
    . (Lift-Functions -Script 'balance.ps1' -Names @('Get-Prop', 'Get-ProtectedPaths'))
    Write-PlaylistJson "$dir\ready.json" ([pscustomobject]@{ Protected = @($entry) })
    Assert-True 'the balancer reads the list' (Get-ProtectedPaths "$dir\ready.json").ContainsKey($dest.ToLowerInvariant())
    Assert-Equal 'no list protects nothing' (Get-ProtectedPaths "$dir\none.json").Count 0
    Assert-True 'and it skips what is on it' ((Get-SourceBetween -Script 'balance.ps1' -Start '$protectedPaths = ' -End '$sizeKey =') -match 'protectedPaths\.ContainsKey\(\$u\.Path')
}
finally { [IO.Directory]::Delete($dir, $true) }
Write-TestResult -Suite 'playlist-ready'