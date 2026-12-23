# Syncs the Google Keep "Filmes" note with playlist-data\filmes.txt and copies the shows
# note to playlist-data\series.txt, removing shows already in Plex (see keep_sync.py).
#
#   powershell -ExecutionPolicy Bypass -File .\keep-sync.ps1 -Setup             once, asks for the Google token
#   powershell -ExecutionPolicy Bypass -File .\keep-sync.ps1 -Force -Preview    show what a sync would do
#   powershell -ExecutionPolicy Bypass -File .\keep-sync.ps1 -Force             sync now
#
# watch.ps1 calls it every cycle; it acts about once a day, or
# on the next run after a change made on the page. Exit code 1 means failed,
# and then the previous list is kept.
[CmdletBinding()]
param([switch]$Setup, [switch]$Force, [switch]$Preview)
$ErrorActionPreference = 'Stop'
$data = Join-Path $PSScriptRoot 'playlist-data'
$python = Join-Path $data 'keep-venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) {
    if (-not $Setup) { Write-Host 'Keep sync is not set up: run keep-sync.ps1 -Setup once.'; exit 0 }
    & python -m venv (Join-Path $data 'keep-venv')
    & $python -m pip install --quiet --disable-pip-version-check gkeepapi==0.17.1 keyring==25.7.0
    if ($LASTEXITCODE -ne 0) { throw 'Installing gkeepapi failed.' }
}
$arguments = @((Join-Path $PSScriptRoot 'keep_sync.py'), '--data', $data)
if ($Setup) { $arguments += '--setup' }
if ($Force) { $arguments += '--force' }
if ($Preview) { $arguments += '--preview' }
& $python @arguments
exit $LASTEXITCODE
