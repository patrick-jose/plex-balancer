$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')
$head=[pscustomobject]@{Identity='head';Type='episode';Show='Spider-Noir';Season=1;Episode=4;Watched=$true;Paths=@('D:\TV\one.mkv')}
$next=[pscustomobject]@{Identity='next';Type='episode';Show='Clone Wars';Season=2;Episode=6;Watched=$false;Paths=@('D:\TV\two.mkv')}
$state=[pscustomobject]@{Queue=@($head,$next);BaseQueue=@($head,$next)}
$automaticItem=Get-PlaylistWatchedQueueItem @($head,$next)
Assert-Equal 'automatic retirement selects a watched episode' $automaticItem.Identity 'head'
$automaticItem=Get-PlaylistWatchedQueueItem @($next,$head)
Assert-Equal 'automatic retirement finds watched episodes after unwatched entries' $automaticItem.Identity 'head'
$movie=[pscustomobject]@{Identity='movie';Type='movie';Watched=$false}
Assert-Equal 'automatic retirement skips an unwatched movie and selects a watched episode after it' (Get-PlaylistWatchedQueueItem @($movie,$head)).Identity 'head'
$movie.Watched=$true
Assert-Equal 'automatic retirement selects a watched movie without replacing its slot' (Get-PlaylistWatchedQueueItem @($movie,$head)).Identity 'movie'
Assert-Equal 'automatic retirement does nothing when no watched episode exists' (Get-PlaylistWatchedQueueItem @($next)) $null
$outsideWindow=@(1..5|ForEach-Object{$x=[pscustomobject]@{Identity="unwatched-$_";Type='episode';Watched=$false};$x})+@($head)
Assert-Equal 'watched items beyond the first five positions wait for a later run' @(Get-PlaylistWatchedQueueItems -Queue $outsideWindow -WindowSize 5).Count 0
Assert-Equal 'a watched item becomes eligible when it enters the configured window' (Get-PlaylistWatchedQueueItem -Queue $outsideWindow -WindowSize 6).Identity 'head'
$candidate=Get-PlaylistRetirementCandidate @($head,$next) $state 'Spider-Noir' 1 4 $true
Assert-Equal 'only the explicitly confirmed watched head is selected' $candidate.Identity 'head'
$bad=$false;try{Get-PlaylistRetirementCandidate @($head,$next) $state 'Spider-Noir' 1 4 $false}catch{$bad=$true}
Assert-True 'library watched flag alone is not permission to delete' $bad
$head.Watched=$false
$bad=$false;try{Get-PlaylistRetirementCandidate @($head,$next) $state 'Spider-Noir' 1 4 $true}catch{$bad=$true}
Assert-True 'confirmation cannot bypass Plex watched check' $bad
$head.Watched=$true
$bad=$false;try{Get-PlaylistRetirementCandidate @($head,$next) $state 'Clone Wars' 2 6 $true}catch{$bad=$true}
Assert-True 'currently watched next item is not selected for retirement' $bad
$bad=$false;try{Get-PlaylistRetirementCandidate @($next,$head) $state 'Spider-Noir' 1 4 $true}catch{$bad=$true}
Assert-True 'concurrent queue changes block deletion' $bad
$head.Paths=@('one','two')
$bad=$false;try{Get-PlaylistRetirementCandidate @($head,$next) $state 'Spider-Noir' 1 4 $true}catch{$bad=$true}
Assert-True 'multiple versions or parts require explicit review' $bad
$head.Paths=@('one')
$bad=$false;try{Get-PlaylistRetirementCandidate @($head,$next) $state 'Spider-Noir' 1 5 $true}catch{$bad=$true}
Assert-True 'a different episode number is never substituted' $bad
Assert-False 'safety validation never marks current playback watched' $next.Watched

# A watched file that is still open.
Assert-Equal 'only Plex has it open: restart, whatever else is playing' (Get-PlaylistRestartObstacle -Users @('Plex Transcoder') -ServerPath 'C:\p.exe') ''
Assert-True 'restarting Plex cannot free a file another program has open' ((Get-PlaylistRestartObstacle -Users @('Plex Transcoder','vlc') -ServerPath 'C:\p.exe') -match '^vlc ')
Assert-True 'an unknown program is no reason to restart Plex' ((Get-PlaylistRestartObstacle -Users @() -ServerPath 'C:\p.exe') -match 'unknown')
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('retire-'+[guid]::NewGuid().ToString('N')+'.mkv')
$script:Calls=@(); $script:Hold=$null
# None of these may reach the real server.
function Get-PlaylistPlexServerPath { 'C:\fake\Plex Media Server.exe' }
function Stop-PlaylistPlexServer { $script:Calls+='stop'; if ($script:Frees) { $script:Hold.Dispose() } }
function Start-PlaylistPlexServer { param($ServerPath) $script:Calls+='start' }
function Invoke-PlaylistPlex { param($Path) ([xml]'<MediaContainer/>').DocumentElement }
try {
    [IO.File]::WriteAllText($tmp,'x')
    Assert-False 'a closed file is not in use' (Test-PlaylistFileInUse $tmp)
    $script:Hold=[IO.File]::Open($tmp,'Open','Read','Read')
    Assert-True 'an open file is in use' (Test-PlaylistFileInUse $tmp)
    Assert-True 'Windows names the program that has it open' ((Get-Process -Id $PID).ProcessName -in @(Get-PlaylistFileUsers $tmp))
    $bad=$false;try{[void](Remove-PlaylistWatchedFile $tmp)}catch{$bad=$true}
    Assert-True 'a file open elsewhere is kept and Plex is left alone' ($bad -and [IO.File]::Exists($tmp) -and -not $script:Calls.Count)
    function Get-PlaylistFileUsers { 'Plex Transcoder' }
    $script:Frees=$false
    $bad=$false;try{[void](Remove-PlaylistWatchedFile $tmp)}catch{$bad=$true}
    Assert-True 'Plex starts again even when the deletion fails' ($bad -and ($script:Calls -join '|') -eq 'stop|start')
    $script:Calls=@(); $script:Frees=$true
    [void](Remove-PlaylistWatchedFile $tmp)
    Assert-True 'Plex is stopped, the file deleted and Plex started again' (-not [IO.File]::Exists($tmp) -and ($script:Calls -join '|') -eq 'stop|start')
    [IO.File]::WriteAllText($tmp,'x'); $script:Calls=@()
    [void](Remove-PlaylistWatchedFile $tmp)
    Assert-True 'a closed file is deleted without touching Plex' (-not [IO.File]::Exists($tmp) -and -not $script:Calls.Count)
}
finally { if ($script:Hold) { $script:Hold.Dispose() }; if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }

# The deletion itself, taken from the manager. Only 'done' may go: 'seen now' is still playing, and 'elsewhere' is not in the playlist.
$dir=Join-Path ([IO.Path]::GetTempPath()) ('retire-'+[guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($dir)
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $script:TestRoot 'playlist-manager.ps1'),[ref]$null,[ref]$null)
$code=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-AutomaticRetirement'},$true).Extent.Text
. ([scriptblock]::Create($code.Replace('$PSScriptRoot','$dir')))
try {
    [IO.File]::WriteAllText((Join-Path $dir 'config.json'),(ConvertTo-Json @{libraries=@(@{roots=@($dir)})} -Depth 5))
    $make={ param($Name,$Watched) $file=Join-Path $dir "$Name.mkv"; [IO.File]::WriteAllText($file,'x'); [pscustomobject]@{Identity="plex://episode/$Name";Ids=@("plex://episode/$Name");Key=$Name;Type='episode';Show='S';Season=1;Episode=1;Title=$Name;Watched=$Watched;Paths=@($file)} }
    $done=& $make 'done' $true; $now=& $make 'now' $true; $new=& $make 'new' $false; $elsewhere=& $make 'elsewhere' $true
    $script:Queue=@($now,$done,$new); $script:Calls=@(); $script:Frees=$true
    $script:Playing="<MediaContainer><Video ratingKey='now' guid='plex://episode/now'><Media><Part file='$($now.Paths[0])'/></Media></Video></MediaContainer>"
    $script:Hold=[IO.File]::Open($done.Paths[0],'Open','Read','Read')
    function Invoke-PlaylistPlex { param($Path,$Method='Get') if ($Method -ne 'Get') { throw 'playback must not be stopped' }; ([xml]$script:Playing).DocumentElement }
    # Stopping Plex ends every session, as the real one does.
    function Stop-PlaylistPlexServer { $script:Calls+='stop'; $script:Hold.Dispose(); $script:Playing='<MediaContainer/>' }
    function Read-ManagedItems { $script:Queue }
    function Set-PlaylistIntendedItems { param($Desired,$Current) $script:Queue=@($Desired) }
    $state=[pscustomobject]@{Queue=$script:Queue;BaseQueue=$script:Queue;Movies=@();At='';Applied=$true}
    $count=Invoke-AutomaticRetirement -Desired $script:Queue -State $state -StatePath (Join-Path $dir 'state.json') -DataDirectory $dir -WatchedWindow 5
    Assert-Equal 'only the finished file is deleted' "$count $([IO.File]::Exists($done.Paths[0]))" '1 False'
    Assert-Equal 'Plex is restarted for it although something else plays' ($script:Calls -join '|') 'stop|start'
    Assert-True 'what was playing stays, even after the restart ended its session' ([IO.File]::Exists($now.Paths[0]) -and -not [IO.File]::Exists((Join-Path $dir 'retirement-now.json')))
    Assert-True 'a watched file outside the playlist stays' ([IO.File]::Exists($elsewhere.Paths[0]))
    Assert-Equal 'the playlist keeps the rest in order' ($script:Queue.Key -join '|') 'now|new'
}
finally { if ($script:Hold) { $script:Hold.Dispose() }; [IO.Directory]::Delete($dir,$true) }
Write-TestResult -Suite 'playlist-retirement'
