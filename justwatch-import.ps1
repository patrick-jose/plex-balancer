# Copies the list saved by justwatch-export.js into playlist-data\justwatch.json.
#
#   powershell -ExecutionPolicy Bypass -File .\justwatch-import.ps1            newest justwatch-list*.json in Downloads
#   powershell -ExecutionPolicy Bypass -File .\justwatch-import.ps1 -Force     accept a list that shrank by more than half
#
# The hourly run calls it with -IfNewer, which does nothing without a new download.
# Nothing is sent to JustWatch.
[CmdletBinding()]
param([string]$Path, [string]$DataDirectory, [switch]$Force, [switch]$IfNewer)
$ErrorActionPreference = 'Stop'
if (-not $DataDirectory) { $DataDirectory = Join-Path $PSScriptRoot 'playlist-data' }
$target = Join-Path $DataDirectory 'justwatch.json'
if (-not $Path) {
    # The browser numbers repeated downloads: justwatch-list (1).json.
    $downloads = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
    $newest = Get-ChildItem -LiteralPath $downloads -Filter 'justwatch-list*.json' -File | Sort-Object LastWriteTime | Select-Object -Last 1
    if ($IfNewer -and (-not $newest -or ((Test-Path -LiteralPath $target) -and $newest.LastWriteTime -le (Get-Item -LiteralPath $target).LastWriteTime))) { return }
    if (-not $newest) { throw "No justwatch-list.json in $downloads. Run justwatch-export.js in the browser first." }
    $Path = $newest.FullName
}
$list = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json
if (-not $list.PSObject.Properties['app'] -or $list.app -ne 'plex-balancer-justwatch') { throw "$Path was not saved by justwatch-export.js." }
$shows = @($list.shows | Where-Object { $_ })
if (-not $shows.Count) { throw 'The exported list is empty; nothing was changed.' }
if (@($shows | Where-Object { $_.id -notmatch '^ts\d+$' -or -not $_.title -or $_.tmdbId -notmatch '^\d*$' }).Count) { throw 'The exported list has entries that are not shows; nothing was changed.' }

$old = @(); $marked = @()
if (Test-Path -LiteralPath $target) { $old = @(([IO.File]::ReadAllText($target, [Text.Encoding]::UTF8) | ConvertFrom-Json).shows) }
# Shows the user marked for removal are expected to go.
$review = Join-Path $DataDirectory 'review.json'
if (Test-Path -LiteralPath $review) { $marked = @(([IO.File]::ReadAllText($review) | ConvertFrom-Json).Choices | Where-Object { $_.Choice -eq 'remove' } | ForEach-Object Id) }
if ($shows.Count * 2 -lt @($old | Where-Object { $_.id -notin $marked }).Count -and -not $Force) { throw "The export has only $($shows.Count) shows and the saved list $($old.Count); nothing was changed. Use -Force if that is right." }

[void][IO.Directory]::CreateDirectory($DataDirectory)
$tmp = "$target.$([guid]::NewGuid().ToString('N')).tmp"
try {
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $list -Depth 5), [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($target)) { [IO.File]::Replace($tmp, $target, [NullString]::Value) } else { [IO.File]::Move($tmp, $target) }
}
finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }

$oldIds = @($old | ForEach-Object id); $ids = @($shows | ForEach-Object id)
"JustWatch list saved: $($shows.Count) shows (JustWatch counts $($list.total)), $(@($ids | Where-Object { $_ -notin $oldIds }).Count) new, $(@($oldIds | Where-Object { $_ -notin $ids }).Count) gone."
$unmatched = @($shows | Where-Object { -not $_.tmdbId }).Count
if ($unmatched) { "$unmatched have no TMDb id and will be looked up by title and year." }
