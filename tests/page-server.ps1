$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
if (-not (Get-Command python -ErrorAction SilentlyContinue)) { Write-Host 'Python is not installed - skipping'; exit 3 }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('page-server-' + [guid]::NewGuid().ToString('N'))
$icons = Join-Path $tmp 'playlist-data\icons'
[void](New-Item -ItemType Directory -Path $icons)
$server = $null
try {
    [IO.File]::WriteAllText((Join-Path $tmp 'LIBRARY-MANAGER.html'), '<p>page</p>')
    [IO.File]::WriteAllText((Join-Path $icons 'critics-fresh.svg'), '<svg/>')
    foreach ($private in 'config.json', 'playlist.config.json', 'playlist-data\state.json') { [IO.File]::WriteAllText((Join-Path $tmp $private), 'secret') }
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $server = Start-Process python -PassThru -WindowStyle Hidden -ArgumentList "-B `"$(Join-Path $script:TestRoot 'page_server.py')`" --root `"$tmp`" --bind 127.0.0.1 --port $port"
    # A raw request, because the web cmdlets tidy up paths such as /../ before sending them.
    $ask = {
        param([string]$Path, [string]$Method = 'GET', [string[]]$Headers = @(), [string]$Body = '')
        $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $port)
        try {
            $stream = $client.GetStream()
            $bytes = [Text.Encoding]::ASCII.GetBytes((@("$Method $Path HTTP/1.0") + $Headers + @("Content-Length: $($Body.Length)", '', $Body)) -join "`r`n")
            $stream.Write($bytes, 0, $bytes.Length)
            [IO.StreamReader]::new($stream).ReadToEnd()
        }
        finally { $client.Dispose() }
    }
    $page = ''
    foreach ($i in 1..50) { try { $page = & $ask '/'; break } catch { Start-Sleep -Milliseconds 200 } }
    Assert-True 'the address alone opens the page' ($page -match ' 200 ' -and $page -match '<p>page</p>')
    Assert-True 'an open page can see when it changed, without loading it' ((& $ask '/' 'HEAD') -match 'Last-Modified: \w{3}, \d\d \w{3} \d{4} [\d:]{8} GMT')
    Assert-True 'the page opens by name' ((& $ask '/LIBRARY-MANAGER.html') -match '<p>page</p>')
    Assert-True 'the score icons are served' ((& $ask '/playlist-data/icons/critics-fresh.svg') -match 'image/svg\+xml')
    foreach ($path in '/config.json', '/playlist.config.json', '/playlist-data/state.json', '/playlist-data/', '/playlist-data/icons/', '/playlist-data/icons/../state.json', '/playlist-data/icons/..%5C..%5Cconfig.json', '/../config.json', '//config.json') {
        $answer = & $ask $path
        Assert-True "private: $path" ($answer -match ' 404 ' -and $answer -notmatch 'secret')
    }
    Assert-True 'nothing else can be written' ((& $ask '/' 'POST') -match ' 404 ' -and (& $ask '/config.json' 'POST') -match ' 404 ' -and (& $ask '/' 'PUT') -match ' 501 ')

    $url = '/playlist-data/page-changes.json'; $file = Join-Path $tmp 'playlist-data\page-changes.json'
    $version = { [regex]::Match((& $ask $url), 'ETag: (\S+)').Groups[1].Value }
    $json = { param([string]$Changes) '{"app":"plex-balancer","changes":[' + $Changes + '],"shows":[],"movies":[],"starwars":[]}' }
    $save = { param([string]$Body, [string]$Match = (& $version), [string[]]$More = @('Content-Type: application/json')) & $ask $url 'POST' (@("If-Match: $Match") + $More) $Body }
    $good = & $json '{"at":"2026-01-01T10:00:00.000Z","action":"remove","text":"Film 2001"}'
    $first = & $version
    Assert-True 'a change is saved, even without a file yet' ((& $save $good) -match ' 204 ' -and [IO.File]::ReadAllText($file) -ceq $good)
    Assert-True 'a page with an older copy must merge first' ((& $save (& $json '') $first) -match ' 412 ')
    Assert-True 'a save without a version is refused' ((& $ask $url 'POST' @('Content-Type: application/json') $good) -match ' 428 ')
    Assert-True 'a form on another website is refused' ((& $save $good (& $version) @('Content-Type: text/plain')) -match ' 415 ')
    Assert-True 'a script on another website is refused' ((& $save $good (& $version) @('Content-Type: application/json', 'Host: 192.168.1.5:8090', 'Origin: http://example.com')) -match ' 403 ')
    Assert-True 'a foreign name for this computer is refused' ((& $ask '/' 'GET' @('Host: example.com:8090')) -match ' 403 ')
    Assert-True 'the address and the computer name are accepted' ((& $ask '/' 'GET' @('Host: 192.168.1.5:8090')) -match ' 200 ' -and (& $ask '/' 'GET' @('Host: my-pc:8090')) -match ' 200 ' -and (& $ask '/' 'GET' @('Host: my-pc.local:8090')) -match ' 200 ')
    $bad = @('{broken', '[]', '{"app":"other"}', (& $json '{"at":"2026-01-01T10:00:00.000Z","action":"format","text":"x"}'), (& $json '{"at":"2999-01-01T10:00:00.000Z","action":"add","text":"x"}'),
        (& $json '{"at":"2026-01-01T10:00:00.000Z","action":"add","text":"x\ny"}'), (& $json '{"at":"2026-01-01T10:00:00.000Z","action":"add","text":"x","more":1}'), (& $json '{"at":"2026-01-01T10:00:00.000Z","action":[],"text":"x"}'))
    foreach ($i in 0..($bad.Count - 1)) { Assert-True "invalid content $i is refused" ((& $save $bad[$i]) -match ' 400 ') }
    Assert-True 'refused saves leave the file alone' ([IO.File]::ReadAllText($file) -ceq $good -and @(Get-ChildItem (Join-Path $tmp 'playlist-data') -Filter '*.tmp').Count -eq 0)
}
finally {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force; [void]$server.WaitForExit(5000) }
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
Write-TestResult 'page-server'
