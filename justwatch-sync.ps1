# Removes the shows and movies marked in the daily review from JustWatch and copies its lists to
# playlist-data\justwatch.json and justwatch-movies.json (see justwatch_sync.py).
#
#   powershell -ExecutionPolicy Bypass -File .\justwatch-sync.ps1 -Setup             once, saves the JustWatch sign-in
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
param([switch]$Setup, [switch]$Force, [switch]$Preview, [switch]$Watched, [int]$WaitSeconds = 480)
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

if (-not (Test-Path -LiteralPath $python)) {
    & python -m venv (Join-Path $data 'keep-venv')
    & $python -m pip install --quiet --disable-pip-version-check keyring==25.7.0
    if ($LASTEXITCODE -ne 0) { throw 'Installing keyring failed.' }
}
Set-Clipboard -Value ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'justwatch-signin.js')))
Write-Host "A small script is on the clipboard. Paste it in the console (F12) of your signed-in justwatch.com page. Waiting up to $([int]($WaitSeconds / 60)) minutes..."
$end = (Get-Date).AddSeconds($WaitSeconds); $given = ''
while (-not $given -and (Get-Date) -lt $end) {
    Start-Sleep -Milliseconds 700
    # Another program may hold the clipboard for a moment.
    try { $text = [string](Get-Clipboard -Raw) } catch { $text = '' }
    if ($text.StartsWith('{"app":"plex-balancer-justwatch-signin"')) { $given = $text }
}
if (-not $given) { Write-Host 'Setup failed: no sign-in was copied in time. Nothing was saved.'; exit 1 }
Set-Clipboard -Value ' '
$given | & $python -B $script --data $data --setup
exit $LASTEXITCODE
