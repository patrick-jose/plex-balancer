# Removes the shows and movies marked in the daily review from JustWatch and copies its lists to
# playlist-data\justwatch.json and justwatch-movies.json (see justwatch_sync.py).
#
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Setup             once, opens a browser window to sign in
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Force -Preview    show what would be removed
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Force             sync now
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Watched -Preview  show which watched episodes would be marked
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Watched           mark the episodes watched on Plex as seen
#
# watch.ps1 calls it every cycle; it acts when titles wait to be removed, or else about once a day.
# After the playlist run it calls it again with -Watched, which asks JustWatch only about new episodes.
# The sign-in stays in Windows Credential Manager. To undo the setup, delete
# "plex-balancer-justwatch" there; signing out of JustWatch everywhere also ends it.
[CmdletBinding()]
param([switch]$Setup, [switch]$Force, [switch]$Preview, [switch]$Watched)
$ErrorActionPreference = 'Stop'
$data = Join-Path $PSScriptRoot 'playlist-data'
$python = Join-Path $data 'keep-venv\Scripts\python.exe'
$script = Join-Path $PSScriptRoot 'justwatch_sync.py'
if (-not $Setup) {
    # Without a setup there is nothing to do, and the page offers the manual cleanup.
    if (-not (Test-Path -LiteralPath $python) -or -not (Test-Path -LiteralPath (Join-Path $data 'justwatch-sync.json'))) { exit 0 }
    $arguments = @($script, '--data', $data)
    if ($Force) { $arguments += '--force' }
    if ($Preview) { $arguments += '--preview' }
    if ($Watched) { $arguments += '--watched' }
    & $python -B @arguments
    exit $LASTEXITCODE
}

if (-not (Test-Path -LiteralPath $python)) { & python -m venv (Join-Path $data 'keep-venv') }
& $python -m pip install --quiet --disable-pip-version-check keyring==25.7.0 playwright==1.66.1
if ($LASTEXITCODE -ne 0) { throw 'Installing the Python packages failed.' }
& $python -B $script --data $data --setup
exit $LASTEXITCODE
