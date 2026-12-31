$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_helpers.ps1')
. (Join-Path $script:TestRoot 'playlist-lib.ps1')

$cycleNotice = Get-PlaylistCycleNotification -CycleNumber 8 -ConsumedCount 11
Assert-Equal 'cycle notification shows scheduled and remaining slots to the cycle end' $cycleNotice 'Cycle 8: 11/25 show slots scheduled; 14 remain until cycle end.'
Assert-Equal 'fully scheduled cycle notification names the next cycle' (Get-PlaylistCycleNotification -CycleNumber 8 -ConsumedCount 25) 'Cycle 8 is scheduled (25/25 show slots); the next cycle is 9.'
$noMissingAvailability = @{}
$noMissingAvailability['show-a'] = [pscustomobject]@{ Known=$true; Missing=@() }
$noMissingAvailability['show-b'] = [pscustomobject]@{ Known=$true; Missing=@() }
Assert-Equal 'download summary explicitly reports when no aired episodes are missing' `
    (Get-PlaylistEpisodeAvailabilitySummary -TvStatus $noMissingAvailability) `
    'Download check: no known aired/released episodes are missing locally across 2 checked shows.'
$missingAvailability = @{ 'show-a' = [pscustomobject]@{ Known=$true; Missing=@([pscustomobject]@{Season=1;Episode=2},[pscustomobject]@{Season=1;Episode=3}) } }
Assert-Equal 'download summary counts potentially downloadable missing episodes' `
    (Get-PlaylistEpisodeAvailabilitySummary -TvStatus $missingAvailability) `
    'Download check: 2 aired/released episodes are missing locally across 1 show; they may be available to download.'
$partialAvailability = @{ 'show-a' = [pscustomobject]@{ Known=$true; Missing=@() }; 'show-b' = [pscustomobject]@{ Known=$false; Missing=@() } }
Assert-Equal 'download summary does not claim completeness when provider status is unknown' `
    (Get-PlaylistEpisodeAvailabilitySummary -TvStatus $partialAvailability) `
    'Download check incomplete: no known aired/released episodes are missing locally across 1 checked show; status is unavailable for 1 show.'
Assert-Equal 'recovery-only run explicitly says episode availability was not checked' `
    (Get-PlaylistEpisodeAvailabilitySummary -TvStatus @{} -NotChecked) `
    'Download check not run during recovery-only maintenance.'

$managerSource = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'playlist-manager.ps1'))
Assert-False 'manual managed-playlist edits do not block manager applies' ($managerSource -match 'Manual playlist edits detected|AcceptManualOrder')
Assert-True 'every proposal is checked against saved managed items before synchronization' ($managerSource -match 'Assert-PlaylistBaseQueuePreserved -BaseQueue')
Assert-True 'cycle and download status are persisted before continuation can fail' `
    ($managerSource.IndexOf("Add-PlaylistAlert 'episode-download-summary'", [StringComparison]::Ordinal) -lt $managerSource.IndexOf('Merge-PlaylistContinuation -BaseQueue', [StringComparison]::Ordinal))
$missingMediaBlock = Get-SourceBetween -Script 'playlist-manager.ps1' -Start 'if ($found) { $recovered += $found }' -End '$episodes = @($library | Where-Object Type -eq ''episode'')'
Assert-False 'missing library media cannot silently delete its saved movie slot' ($missingMediaBlock -match 'Remove-PlaylistMovieSlot|deleted-managed-movie-')
$initialResult = [pscustomobject]@{ DesiredCount=244; RemovesFromCopy=3; Movies=75 }
$finalResult = Update-PlaylistResultAfterRetirement -Result $initialResult -RetiredCount 2 -DesiredCount 242 -MovieCount 74
Assert-Equal 'final apply result counts watched items removed from the managed copy' $finalResult.RemovesFromCopy 5
Assert-Equal 'final apply result count matches the post-retirement queue' $finalResult.DesiredCount 242
Assert-Equal 'final apply result records how many watched items were retired' $finalResult.RetiredWatchedItems 2
Assert-Equal 'final apply result movie count reflects the remaining movie order' $finalResult.Movies 74

function Media {
    param([string]$Id, [string]$Type = 'movie', [int]$Episode = 0, [string]$ShowKey = '')
    [pscustomobject]@{ Identity = $Id; Ids = @('plex://' + $Id); Key = $Id; Type = $Type; Title = $Id
        Watched = $false; Season = 1; Episode = $Episode; ShowKey = $ShowKey; SortTitle = $Id
        Show = $ShowKey; ReleaseDate = ('2000-01-{0:00}' -f ([math]::Max(1,$Episode))); AddedAt = 0; Paths = @(); Collections = @(); PlaylistItemId = 'p-' + $Id }
}
$sourceBeforeRetirement = @((Media 'source-retired'),(Media 'source-keep-1'),(Media 'source-keep-2'))
$sourceAfterRetirement = @($sourceBeforeRetirement | Where-Object Identity -ne 'source-retired')
Assert-Equal 'source guard accepts only Plex pruning a completed retirement' (Test-PlaylistSourceMatchesAfterRetirements $sourceBeforeRetirement $sourceAfterRetirement @('source-retired')) $true
Assert-Equal 'source guard rejects an unrelated removal' (Test-PlaylistSourceMatchesAfterRetirements $sourceBeforeRetirement @($sourceAfterRetirement | Select-Object -Skip 1) @('source-retired')) $false
Assert-Equal 'source guard rejects a reorder during retirement' (Test-PlaylistSourceMatchesAfterRetirements $sourceBeforeRetirement @($sourceAfterRetirement[1],$sourceAfterRetirement[0]) @('source-retired')) $false
$missingRetirementPath = Join-Path ([IO.Path]::GetTempPath()) ('retirement-recovery-test-' + [guid]::NewGuid().ToString('N') + '.mkv')
$pendingRetirement = [pscustomobject]@{ Status='Pending'; Deleted=$false; QueueUpdated=$false; Path=$missingRetirementPath }
Assert-Equal 'pending retirement is recoverable only for an absent file on a ready managed volume' (Test-PlaylistPendingRetirementFileMissing $pendingRetirement @([IO.Path]::GetTempPath())) $true
Assert-Equal 'pending retirement outside configured roots is not auto-recovered' (Test-PlaylistPendingRetirementFileMissing $pendingRetirement @($env:SystemRoot)) $false
 $accentedSeriesRoot = 'H:\S' + [char]0x00e9 + 'ries'
 $accentedSeriesPath = $accentedSeriesRoot + '\Show\episode.mkv'
 Assert-Equal 'Unicode media paths match their UTF-8 configured root' (Test-PlaylistPathUnderRoots $accentedSeriesPath @($accentedSeriesRoot)) $true
 Assert-Equal 'Unicode media paths do not match a similarly named unconfigured root' (Test-PlaylistPathUnderRoots $accentedSeriesPath @('H:\Series')) $false
[IO.File]::WriteAllText($missingRetirementPath, 'test')
try {
    Assert-Equal 'existing pending-retirement file is never treated as deleted' (Test-PlaylistPendingRetirementFileMissing $pendingRetirement @([IO.Path]::GetTempPath())) $false
    [IO.File]::SetAttributes($missingRetirementPath, ([IO.File]::GetAttributes($missingRetirementPath) -bor [IO.FileAttributes]::ReadOnly))
    $retirementRemoval = Remove-PlaylistRetirementFile -Path $missingRetirementPath
    Assert-Equal 'authorized retirement clears ReadOnly only to delete the file' $retirementRemoval.ReadOnlyCleared $true
    Assert-Equal 'retirement helper removes a ReadOnly file' ([IO.File]::Exists($missingRetirementPath)) $false
}
finally { [IO.File]::Delete($missingRetirementPath) }
$savedToken=$env:TMDB_READ_TOKEN; $savedKey=$env:TMDB_API_KEY
try {
    $env:TMDB_READ_TOKEN='stale-environment-token'; $env:TMDB_API_KEY='stale-environment-key'
    $auth=Get-PlaylistTmdbCredential ([pscustomobject]@{tmdbReadToken='  Bearer local-test-token  ';tmdbApiKey=''})
    Assert-Equal 'local token overrides stale environment and removes Bearer prefix' $auth.Token 'local-test-token'
    $auth=Get-PlaylistTmdbCredential ([pscustomobject]@{tmdbReadToken='';tmdbApiKey='local-test-key'})
    Assert-Equal 'local API key overrides stale environment token' $auth.ApiKey 'local-test-key'
    Assert-Equal 'local key prevents fallback to invalid environment token' $auth.Token ''
    $auth=Get-PlaylistTmdbCredential ([pscustomobject]@{})
    Assert-Equal 'environment remains a fallback when local fields are empty' $auth.Token 'stale-environment-token'
}
finally { $env:TMDB_READ_TOKEN=$savedToken; $env:TMDB_API_KEY=$savedKey }
$shows = @(1..25 | ForEach-Object { $s = Media ('show{0:00}' -f $_) 'show'; $s })
$simpsons = Media 'simpsons-show' 'show'; $simpsons.Title='The Simpsons'; $simpsons.Key='simpsons-key'; $simpsons.Identity='plex://show/simpsons'; $simpsons.Ids=@('tmdb://456')
$simpsonsMovie = Media 'simpsons-movie'; $simpsonsMovie.Title='The Simpsons Movie'; $simpsonsMovie.ReleaseDate='2007-07-25'; $simpsonsMovie.Ids=@('tmdb://35')
$simpsonsEpisodes = @(foreach($e in @(@(21,'2007-05-13'),@(22,'2007-05-20'),@(23,'2007-08-01'))){$x=Media ("simpsons-s18e$($e[0])") 'episode' $e[0] $simpsons.Key;$x.Season=18;$x.ReleaseDate=$e[1];$x})
$simpsonsLinks = @([pscustomobject]@{showTmdbId='456';movieTmdbIds=@('35')})
$simpsonsAnchors = @(Get-PlaylistShowMovieAnchors -Shows @($simpsons) -Episodes $simpsonsEpisodes -Movies @($simpsonsMovie) -ShowMovieLinks $simpsonsLinks)
Assert-Equal 'show movie anchors to the latest episode released before the film' $simpsonsAnchors[0].EpisodeIdentity 'simpsons-s18e22'
$simpsonsMovie.Watched=$true
Assert-Equal 'a watched show-associated movie cannot be reintroduced by a later anchor plan' @(Get-PlaylistShowMovieAnchors -Shows @($simpsons) -Episodes $simpsonsEpisodes -Movies @($simpsonsMovie) -ShowMovieLinks $simpsonsLinks).Count 0
$simpsonsMovie.Watched=$false
$unlinkedTitleMatch = @(Get-PlaylistShowMovieAnchors -Shows @($simpsons) -Episodes $simpsonsEpisodes -Movies @($simpsonsMovie))
Assert-Equal 'show/movie title similarity alone does not create an association' $unlinkedTitleMatch.Count 0
$simpsonsRounds = @([pscustomobject]@{Episodes=$simpsonsEpisodes})
$simpsonsCadence = Get-PlaylistCadencePlan -Rounds $simpsonsRounds -EpisodeOffset 2 -EpisodesPerMovie 5 -Anchors $simpsonsAnchors
Assert-Equal 'anchored film replaces a random cadence slot and resets the offset' $simpsonsCadence.RegularMovieSlots 0
$randomForAnchor = Media 'random-film'; $anchoredPlan = Get-PlaylistMovies -Movies @($randomForAnchor,$simpsonsMovie) -Groups @() -Slots 1 -Seed 4 -ReservedIdentities @($simpsonsMovie.Identity)
Assert-Equal 'show-associated movie is excluded from random selection' $anchoredPlan.Movies[0].Identity 'random-film'
$anchoredQueue = @(Merge-PlaylistQueue -Rounds $simpsonsRounds -Movies @($randomForAnchor,$simpsonsMovie) -EpisodeOffset 2 -MovieAnchors $simpsonsAnchors)
Assert-Equal 'show movie is queued immediately after the triggering episode' $anchoredQueue[2].Identity $simpsonsMovie.Identity
$southPark = Media 'south-park-show' 'show'; $southPark.Title='South Park'; $southPark.Key='south-park-key'; $southPark.Identity='plex://show/south-park'; $southPark.Ids=@('tmdb://2190')
$southParkMovie = Media 'south-park-post-covid'; $southParkMovie.Title='South Park: Post Covid'; $southParkMovie.ReleaseDate='2021-11-25'; $southParkMovie.Ids=@('tmdb://874299')
$southParkEpisodes = @((Media 'south-park-s24e02' 'episode' 2 $southPark.Key),(Media 'south-park-s25e01' 'episode' 1 $southPark.Key))
$southParkEpisodes[0].Season=24; $southParkEpisodes[0].ReleaseDate='2021-03-10'
$southParkEpisodes[1].Season=25; $southParkEpisodes[1].ReleaseDate='2022-02-02'
$southParkAnchor = @(Get-PlaylistShowMovieAnchors -Shows @($southPark) -Episodes $southParkEpisodes -Movies @($southParkMovie) -ShowMovieLinks @([pscustomobject]@{showTmdbId='2190';movieTmdbIds=@('874299')}))
Assert-Equal 'colon-title movie is anchored to the last prior South Park episode' $southParkAnchor[0].EpisodeIdentity 'south-park-s24e02'
$parks = Media 'parks-show' 'show'; $parks.Title='Parks and Recreation'; $parks.Key='parks-key'; $parks.Identity='plex://show/parks'; $parks.Ids=@('tmdb://8592')
$parksMovie = Media 'parks-special'; $parksMovie.Title='A Parks and Recreation Special'; $parksMovie.ReleaseDate='2020-04-30'; $parksMovie.Ids=@('tmdb://696507')
$parksEpisodes = @((Media 'parks-s7e12' 'episode' 12 $parks.Key),(Media 'parks-s7e13' 'episode' 13 $parks.Key))
foreach($e in $parksEpisodes){$e.Season=7;$e.ReleaseDate='2015-02-24'}
$parksAnchor = @(Get-PlaylistShowMovieAnchors -Shows @($parks) -Episodes $parksEpisodes -Movies @($parksMovie) -ShowMovieLinks @([pscustomobject]@{showTmdbId='8592';movieTmdbIds=@('696507')}))
Assert-Equal 'leading article in movie title still matches the exact Parks and Recreation title' $parksAnchor[0].EpisodeIdentity 'parks-s7e13'
$cadenceInput = @((Media 'cadence-deleted')) + @(1..3 | ForEach-Object { Media ("cadence-e$_") 'episode' $_ 'show01' }) + @((Media 'cadence-next')) + @(4..5 | ForEach-Object { Media ("cadence-e$_") 'episode' $_ 'show01' })
$deletedFirstMovie = Remove-PlaylistMovieSlot -Queue $cadenceInput -MovieOrder @($cadenceInput | Where-Object Type -eq 'movie') -Identity 'cadence-deleted'
Assert-Equal 'a manually deleted movie slot is dropped without replacement' @($deletedFirstMovie.Queue | Where-Object Identity -eq 'cadence-deleted').Count 0
Assert-Equal 'deleting the head movie preserves three remaining episodes before the next movie' $deletedFirstMovie.Queue[3].Identity 'cadence-next'
$cadenceCorrectionInput = @(1..10 | ForEach-Object { Media ("move-e$_") 'episode' $_ 'show01' }) + @((Media 'move-first'),(Media 'move-second'),(Media 'move-tail'))
$movieMovedForCorrection = @(Set-PlaylistMovieCadenceOffset -Queue $cadenceCorrectionInput -EpisodeOffset 3 -EpisodesPerMovie 5)
Assert-Equal 'cadence correction puts the next movie after the earned three episodes' $movieMovedForCorrection[3].Identity 'move-first'
Assert-Equal 'following movie resumes after five more episodes' $movieMovedForCorrection[9].Identity 'move-second'
Assert-Equal 'cadence correction preserves TV order' ((@($movieMovedForCorrection | Where-Object Type -eq 'episode').Identity) -join ',') 'move-e1,move-e2,move-e3,move-e4,move-e5,move-e6,move-e7,move-e8,move-e9,move-e10'
$episodes = @(foreach ($s in $shows) { foreach ($n in 3,1,2) { Media ($s.Key + '-' + $n) 'episode' $n $s.Key } })
$plan = Get-PlaylistRounds -Shows $shows -Episodes $episodes -Original @() -Replacements @() -TvStatus @{}
Assert-Equal 'exactly 25 shows form three complete rounds' @($plan.Rounds).Count 3
Assert-Equal 'round shows are alphabetical' $plan.Rounds[0].Episodes[0].ShowKey 'show01'
Assert-Equal 'numeric episode ordering' $plan.Rounds[0].Episodes[0].Episode 1
Assert-Equal 'next round advances each show' $plan.Rounds[1].Episodes[0].Episode 2
Assert-Equal 'round has 25 distinct shows' @($plan.Rounds[0].Episodes.ShowKey|Select-Object -Unique).Count 25
$only24 = Get-PlaylistRounds -Shows @($shows | Select-Object -First 24) -Episodes $episodes -Original @() -Replacements @() -TvStatus @{}
Assert-Equal '24 active shows still queue a usable round instead of pausing' @($only24.Rounds).Count 1
Assert-Equal 'a 24-show round queues all 24 available episodes' @($only24.Rounds[0].Episodes).Count 24
Assert-True '24-show stop explains the cycle ended short of 25 slots' ($only24.Stop[0] -match 'queued 24 of 25 show slots')

# A saved active show deleted from Plex (the whole series) is a
# roster vacancy, not a reason to pause every future cycle. It must be dropped
# and an eligible downloaded standby promoted so the 25-show shape is kept.
$deadActiveId = 'plex://show/deleted-from-plex'
$first24Ids = @($shows | Select-Object -First 24 | ForEach-Object Identity)
$withPromotableStandby = Get-PlaylistRounds -Shows $shows -Episodes $episodes -Original @() -Replacements @() -TvStatus @{} -ActiveIds @($first24Ids + $deadActiveId)
Assert-Equal 'deleted active show is replaced by an eligible standby to keep the 25-show roster' @($withPromotableStandby.ActiveIds).Count 25
Assert-False 'deleted show id is dropped from the active roster' ($deadActiveId -in $withPromotableStandby.ActiveIds)
Assert-True 'downloaded standby is promoted into the vacant slot' ('show25' -in $withPromotableStandby.ActiveIds)
Assert-Equal 'roster vacancy promotion is recorded as a replacement' $withPromotableStandby.Replacements[0].From 'deleted active show'
Assert-Equal 'promoted standby is named in the replacement notice' $withPromotableStandby.Replacements[0].To 'show25'
Assert-Equal 'full rounds still form after the deleted show is replaced' @($withPromotableStandby.Rounds).Count 3

# When no standby has downloaded content, rotation continues with the survivors
# and stops at the short cycle instead of hard-pausing on the missing show.
$noStandby = Get-PlaylistRounds -Shows @($shows | Select-Object -First 24) -Episodes $episodes -Original @() -Replacements @() -TvStatus @{} -ActiveIds @($first24Ids + $deadActiveId) -CycleConsumed @('show01', $deadActiveId)
Assert-Equal 'deleted show without a standby keeps the surviving active roster' @($noStandby.ActiveIds).Count 24
Assert-False 'deleted show id is not retained when no standby is available' ($deadActiveId -in $noStandby.ActiveIds)
Assert-False 'deleted show id is removed from the consumed cycle prefix' ($deadActiveId -in $noStandby.CycleConsumed)
Assert-Equal 'surviving shows still queue a usable round' @($noStandby.Rounds).Count 1
Assert-True 'short cycle explains the missing slot without a hard pause' ($noStandby.Stop[0] -match 'queued 24 of 25 show slots')

$standby = Media 'show26' 'show'
$short = @($episodes | Where-Object { $_.ShowKey -ne 'show01' -or $_.Episode -eq 1 })
$short += @(1..3 | ForEach-Object { Media ('new-' + $_) 'episode' $_ $standby.Key })
$pairs = @([pscustomobject]@{ from = 'show01'; to = 'show26' })
$swapped = Get-PlaylistRounds -Shows ($shows + $standby) -Episodes $short -Original @() -Replacements $pairs -TvStatus @{}
Assert-Equal '26 library shows still produce 25-show rounds' @($swapped.Rounds).Count 3
Assert-True 'replacement does not enter before the old show finishes' ('show26' -notin $swapped.Rounds[0].Episodes.ShowKey)
Assert-True 'replacement enters the following round' ('show26' -in $swapped.Rounds[1].Episodes.ShowKey)
Assert-Equal 'replacement starts at its first episode' (@($swapped.Rounds[1].Episodes|Where-Object ShowKey -eq 'show26')[0].Episode) 1
Assert-Equal 'new round is alphabetized after replacement' $swapped.Rounds[1].Episodes[-1].ShowKey 'show26'
Assert-Equal 'manual override is recorded' $swapped.Replacements[0].ManualOverride $true
$blocked = Get-PlaylistRounds -Shows $shows -Episodes $short -Original @() -Replacements @() -TvStatus @{}
Assert-Equal 'one exhausted show stops further complete rounds' @($blocked.Rounds).Count 1
Assert-True 'cycle stop identifies the first exhausted show in rotation order' ($blocked.Stop[0] -match 'stopped after 0 of 25 show slots; blocked: show01: no eligible next episode and no downloaded standby is ready')
$knownEnd = @{}
$knownEnd[$shows[0].Identity] = [pscustomobject]@{ Known=$true; Ended=$true; Final=10001; Missing=@(); NextAirDate='' }
$noDownloadedStandby = Get-PlaylistRounds -Shows ($shows + $standby) -Episodes @($short | Where-Object ShowKey -ne $standby.Key) -Original @() -Replacements @() -TvStatus $knownEnd -ActiveIds @($shows.Identity)
Assert-Equal 'downloadable but not locally downloaded standby cannot replace an exhausted show' @($noDownloadedStandby.Replacements).Count 0
Assert-True 'cycle remains stopped at the exhausted show without a downloaded replacement' ($noDownloadedStandby.Stop -match 'blocked: show01: no downloadable episodes remain; cycle stops here')
$auto = Get-PlaylistRounds -Shows ($shows + $standby) -Episodes $short -Original @() -Replacements @() -TvStatus $knownEnd -ActiveIds @($shows.Identity)
Assert-Equal 'confirmed exhaustion uses an available downloaded standby' $auto.Replacements[0].To 'show26'
Assert-False 'metadata-driven replacement is not labeled a manual override' $auto.Replacements[0].ManualOverride
Assert-True 'replacement joins the rotation in alphabetical order' ($auto.Rounds[1].Episodes[-1].ShowKey -eq 'show26')
$unknownStandby = Get-PlaylistRounds -Shows ($shows + $standby) -Episodes $short -Original @() -Replacements @() -TvStatus @{} -ActiveIds @($shows.Identity)
Assert-Equal 'Plex-downloaded standby substitutes when the exhausted active show has unknown provider status' $unknownStandby.Replacements[0].To 'show26'
Assert-Equal 'unknown-status substitution preserves the active roster size' @($unknownStandby.ActiveIds).Count 25
$newerStandby = Media 'show27' 'show'; $newerStandby.AddedAt = 200
$standby.AddedAt = 100
$newShowEpisodes = @($short) + @(Media 'newer-episode' 'episode' 1 $newerStandby.Key)
$newShowEpisodes[-1].Season = 9
$newShowStatus = @{}
$newShowStatus[$shows[0].Identity] = [pscustomobject]@{ Known=$true; Ended=$true; Final=10003; Missing=@([pscustomobject]@{Number=10002}); NextAirDate='' }
$newShowStatus[$newerStandby.Identity] = [pscustomobject]@{ Known=$true; Ended=$false; Final=0; Missing=@([pscustomobject]@{Number=10001}); Future=@(); NextAirDate='' }
$newShowPlan = Get-PlaylistRounds -Shows ($shows + $standby + $newerStandby) -Episodes $newShowEpisodes -Original @() -Replacements @() -TvStatus $newShowStatus -ActiveIds @($shows.Identity)
Assert-Equal 'newest downloaded show replaces an ended active show despite stale historical gaps' $newShowPlan.Replacements[0].To 'show27'
Assert-True 'new show starts at its first downloaded unwatched episode' (@($newShowPlan.Rounds[1].Episodes | Where-Object Identity -eq 'newer-episode').Count -eq 1)
Assert-Equal 'replacement keeps the active roster at 25 shows' @($newShowPlan.ActiveIds).Count 25

# A vacant place is all a new Plex series needs. A show that left the roster returns only
# when it has an episode after its queued ones.
$newPlexSeries = Media 'show26new' 'show'; $newPlexSeries.AddedAt = 999
$newPlexEpisodes = @(1..3 | ForEach-Object { Media ('new-series-e' + $_) 'episode' $_ $newPlexSeries.Key })
$active24Ids = @($shows | Select-Object -First 24 | ForEach-Object Identity)
$finishedActive = @{}
$finishedActive[$shows[0].Identity] = [pscustomobject]@{ Known=$true; Ended=$true; Final=10003; Missing=@(); Future=@(); NextAirDate='' }
$returningActive = @{}
$returningActive[$shows[0].Identity] = [pscustomobject]@{ Known=$true; Ended=$false; Final=10003; Missing=@(); Future=@(); NextAirDate='' }
$newSeriesShows = @($shows) + @($newPlexSeries)
$newSeriesEps = @($episodes) + @($newPlexEpisodes)
$admitted = Get-PlaylistRounds -Shows $newSeriesShows -Episodes $newSeriesEps -Original @() -Replacements @() -TvStatus $finishedActive -ActiveIds $active24Ids -QueueHistory @($episodes)
Assert-Equal 'a new Plex series is admitted into a vacant rotation slot' $admitted.Replacements[0].To 'show26new'
Assert-True 'new series admission is flagged as such' $admitted.Replacements[0].NewSeries
Assert-Equal 'admission grows the active roster to the rotation size' @($admitted.ActiveIds).Count 25
Assert-True 'the admitted series contributes its first local episode' (@($admitted.Rounds | ForEach-Object Episodes | Where-Object Identity -eq 'new-series-e1').Count -eq 1)
Assert-Equal 'existing shows keep their alphabetical head' $admitted.Rounds[0].Episodes[0].ShowKey 'show01'
$noFinishedShow = Get-PlaylistRounds -Shows $newSeriesShows -Episodes $newSeriesEps -Original @() -Replacements @() -TvStatus $returningActive -ActiveIds $active24Ids -QueueHistory @($episodes)
Assert-Equal 'a new series fills a vacant place even when no active show has ended' (@($noFinishedShow.Replacements | Where-Object { $_.NewSeries }).To -join ',') 'show26new'
Assert-Equal 'the roster is complete again without waiting for a finished show' @($noFinishedShow.ActiveIds).Count 25
$alreadyQueued = Get-PlaylistRounds -Shows $newSeriesShows -Episodes $newSeriesEps -Original @() -Replacements @() -TvStatus $finishedActive -ActiveIds $active24Ids -QueueHistory $newSeriesEps
Assert-Equal 'a series already in the managed queue is not re-admitted' @($alreadyQueued.Replacements).Count 0
$secondNewSeries = Media 'show27new' 'show'; $secondNewSeries.AddedAt = 1
$secondNewEps = @(1..3 | ForEach-Object { Media ('second-new-e' + $_) 'episode' $_ $secondNewSeries.Key })
$twoCandidates = Get-PlaylistRounds -Shows (@($shows) + @($newPlexSeries) + @($secondNewSeries)) -Episodes (@($episodes) + @($newPlexEpisodes) + @($secondNewEps)) -Original @() -Replacements @() -TvStatus $finishedActive -ActiveIds $active24Ids -QueueHistory @($episodes)
Assert-Equal 'only one new series is admitted per vacant slot' @($twoCandidates.Replacements | Where-Object { $_.NewSeries }).Count 1
Assert-Equal 'the newest available Plex series is preferred' (@($twoCandidates.Replacements | Where-Object { $_.NewSeries })[0].To) 'show26new'
$active23Ids = @($shows | Select-Object -First 23 | ForEach-Object Identity)
$stuckCycle = Get-PlaylistRounds -Shows $newSeriesShows -Episodes $newSeriesEps -Original @() -Replacements @() -TvStatus $finishedActive -ActiveIds $active23Ids -StartRound 8 -CycleConsumed $active23Ids -QueueHistory @($episodes)
Assert-Equal 'a new series unsticks a fully consumed short cycle' @($stuckCycle.Rounds).Count 1
# The Queen's Gambit case (2026-12-23): every show of a short cycle is already queued
# and the new one sorts before some of them. It must join this cycle, not wait for a
# next cycle that can never start.
$zShow = Media 'show-z' 'show'; $zShow.Title = 'Zebra'; $zShow.SortTitle = 'Zebra'; $zShow.AddedAt = 1
$zEps = @(1..2 | ForEach-Object { Media ('z-e' + $_) 'episode' $_ $zShow.Key })
$alphaNew = Media 'alpha-new' 'show'; $alphaNew.AddedAt = 999; $alphaNew.Title = 'Timberlake'; $alphaNew.SortTitle = 'Timberlake'
$alphaEps = @(1..2 | ForEach-Object { Media ('alpha-new-e' + $_) 'episode' $_ $alphaNew.Key })
$midShows = @($shows | Select-Object -First 22) + @($zShow) + @($alphaNew)
$midEps = @($episodes | Where-Object { $_.ShowKey -in @($shows | Select-Object -First 22 | ForEach-Object Key) }) + @($zEps) + @($alphaEps)
$midActive = @($midShows | Where-Object { $_.Identity -ne $alphaNew.Identity } | ForEach-Object Identity) # 23 shows, Zebra is last alpha
$midConsumed = $midActive # Zebra is already queued, and Timberlake sorts before it
$midStatus = @{}
$midStatus[$shows[0].Identity] = [pscustomobject]@{ Known=$true; Ended=$true; Final=10003; Missing=@(); Future=@(); NextAirDate='' }
$midHistory = @($midEps | Where-Object { $_.ShowKey -ne $alphaNew.Key })
$mid = Get-PlaylistRounds -Shows $midShows -Episodes $midEps -Original @() -Replacements @() -TvStatus $midStatus -ActiveIds $midActive -StartRound 8 -CycleConsumed $midConsumed -QueueHistory $midHistory
Assert-Equal 'a new series joins the current cycle even when later shows are already queued' (@($mid.Replacements | Where-Object { $_.NewSeries }).To -join ',') 'Timberlake'
Assert-Equal 'its first episode is planned in the same cycle' "$($mid.Rounds[0].Number):$($mid.Rounds[0].Episodes[0].Identity)" '8:alpha-new-e1'
$midBase = @($midShows | Where-Object Identity -ne 'alpha-new' | Sort-Object SortTitle | ForEach-Object { $k = $_.Key; $midEps | Where-Object ShowKey -eq $k | Sort-Object Episode | Select-Object -First 1 })
$midBase = @(for ($i = 0; $i -lt $midBase.Count; $i++) { $midBase[$i]; if ($i % 5 -eq 4) { Media "mid-movie-$i" } }) + @(Media 'mid-tail')
$midCycles = @{}; foreach ($e in @($midBase | Where-Object Type -eq 'episode') + @($mid.Rounds[0].Episodes)) { $midCycles[$e.Identity] = 8 }
$midMerged = @(Merge-PlaylistContinuation -BaseQueue $midBase -Rounds @($mid.Rounds) -Movies @($midBase | Where-Object Type -eq 'movie'))
$midQueue = @((Repair-PlaylistEpisodeOrder -Queue $midMerged -Shows $midShows -EpisodeCycles $midCycles -OpenCycle 8).Queue)
Assert-Equal 'the new show takes its alphabetical position and later shows move down' (@($midQueue | Where-Object Type -eq 'episode' | Select-Object -Last 3 | ForEach-Object ShowKey) -join ',') 'show22,alpha-new,show-z'
Assert-Equal 'movies keep their positions after every five episodes' (@(for ($i = 0; $i -lt $midQueue.Count; $i++) { if ($midQueue[$i].Type -eq 'movie') { $i } }) -join ',') '5,11,17,23,28'
$fillShows = @($midShows) + @($newPlexSeries)
$fillPlan = Get-PlaylistRounds -Shows $fillShows -Episodes (@($midEps) + @($newPlexEpisodes)) -Original @() -Replacements @() -TvStatus @{} -ActiveIds $midActive -StartRound 8 -CycleConsumed $midConsumed -QueueHistory $midHistory
Assert-True 'two new shows complete the cycle and the next one starts' ($fillPlan.Rounds[0].Complete -and $fillPlan.Rounds[1].Number -eq 9)
Assert-Equal 'the newly scheduled episode belongs to the new Plex series' $stuckCycle.Rounds[0].Episodes[0].Identity 'new-series-e1'
Assert-Equal 'only the places still vacant need a new show' $mid.NeededShows 1
Assert-Equal 'an admitted show lowers the need' $stuckCycle.NeededShows 1
# Robot Chicken (2026-12-30): later seasons arrived first and it was queued from S07E10.
$lateShow = Media 'late-show' 'show'; $lateShow.AddedAt = 999
$lateEp = Media 'late-s7e10' 'episode' 10 $lateShow.Key; $lateEp.Season = 7
$firstEp = Media 'late-s1e1' 'episode' 1 $lateShow.Key
$waitArgs = @{ Shows=@($shows[0], $lateShow); Titles=@('late-show') }
Assert-Equal 'a listed show waits while only later seasons are in the library' (@(Get-PlaylistWaitingShows @waitArgs -Known @($lateEp)).Identity -join ',') 'late-show'
Assert-Equal 'it stops waiting when S01E01 arrives' @(Get-PlaylistWaitingShows @waitArgs -Known @($lateEp, $firstEp)).Count 0
Assert-Equal 'a show that is not listed never waits' @(Get-PlaylistWaitingShows -Shows @($lateShow) -Known @($lateEp)).Count 0
$rekeyed = Media 'old-s1e1' 'episode' 1 'old-key'; $rekeyed.Show = 'late-show'
Assert-Equal 'a watched and deleted S01E01 still counts under an old Plex key' @(Get-PlaylistWaitingShows @waitArgs -Known @($rekeyed)).Count 0
$lateActive = @($active24Ids) + @($lateShow.Identity)
$withoutLate = Get-PlaylistRounds -Shows @($shows | Select-Object -First 24) -Episodes (@($episodes) + @($lateEp)) -Original @() -Replacements @() -TvStatus @{} -ActiveIds $lateActive
Assert-False 'a waiting show gives up its place in the roster' ($lateShow.Identity -in $withoutLate.ActiveIds)
$withLate = Get-PlaylistRounds -Shows (@($shows | Select-Object -First 24) + @($lateShow)) -Episodes (@($episodes) + @($lateEp, $firstEp)) -Original @() -Replacements @() -TvStatus @{} -ActiveIds $active24Ids
Assert-Equal 'it then joins with S01E01' (@($withLate.Rounds[0].Episodes | Where-Object ShowKey -eq $lateShow.Key).Identity -join ',') 'late-s1e1'
Assert-True 'files of a waiting show never put the playlist on hold' ($managerSource.IndexOf('$playlistShowIds = @($playlistShowIds | Where-Object { $_ -notin @($waitingShows') -in 1..$managerSource.IndexOf('$absences = Get-PlaylistAbsences'))
Assert-True 'the manager leaves waiting shows out of planning' ($managerSource.Contains('-Shows @($shows | Where-Object { $_.Identity -notin @($waitingShows'))
# Boiling Point and Timberlake (2026-12-26): Plex dropped and re-added both shows. One got
# two turns in a cycle; the other lost its place and its next episode was never queued.
$backEps = @(1..3 | ForEach-Object { Media ('alpha-new-e' + $_) 'episode' $_ $alphaNew.Key })
$backAll = @($midEps | Where-Object ShowKey -ne $alphaNew.Key) + $backEps
$backArgs = @{ Shows=$midShows; Episodes=$backAll; Original=@(); Replacements=@(); TvStatus=@{}; ActiveIds=$midActive; StartRound=9; CycleConsumed=$midConsumed }
$back = Get-PlaylistRounds @backArgs -QueueHistory (@($midHistory) + @($backEps[0]))
Assert-Equal 'a show with a queued episode returns to a vacant place with its next episode' (@($back.Rounds[0].Episodes.Identity) -join ',') 'alpha-new-e2'
Assert-False 'a returning show is not announced as a new series' $back.Replacements[0].NewSeries
$backTwice = Get-PlaylistRounds @backArgs -QueueHistory (@($midHistory) + @($backEps[0..1])) -CycleShowIds @($alphaNew.Identity)
Assert-Equal 'a returning show never gets a second turn in the same cycle' @($backTwice.Rounds).Count 0
Assert-True 'it takes its place in the roster again' ($alphaNew.Identity -in $backTwice.ActiveIds)
Assert-True 'its turn in the cycle is remembered' ($alphaNew.Identity -in $backTwice.CycleConsumed)
$subEps = @($episodes | Where-Object ShowKey -ne 'show01') + $backEps
$subArgs = @{ Shows=(@($shows) + @($alphaNew)); Episodes=$subEps; Original=@(); Replacements=@(); TvStatus=$knownEnd; ActiveIds=@($shows.Identity); QueueHistory=@($backEps[0]) }
$subTwice = Get-PlaylistRounds @subArgs -CycleShowIds @($alphaNew.Identity)
Assert-False 'a show that had its turn cannot replace another one in the same cycle' ($alphaNew.Identity -in $subTwice.ActiveIds)
$subNext = Get-PlaylistRounds @subArgs
Assert-Equal 'a queued replacement continues with its next episode' (@($subNext.Rounds[0].Episodes | Where-Object ShowKey -eq $alphaNew.Key).Identity -join ',') 'alpha-new-e2'
$fullCycle = Get-PlaylistRounds -Shows (@($shows) + @($alphaNew)) -Episodes $episodes -Original @() -Replacements @() -TvStatus @{} -ActiveIds @($shows.Identity) -CycleShowIds @($alphaNew.Identity)
Assert-Equal 'a cycle never holds more than 25 shows' @($fullCycle.Rounds[0].Episodes).Count 24
$syncShows = @((Media 'sync-a' 'show'),(Media 'sync-b' 'show'),(Media 'sync-c' 'show'))
$syncQueue = @((Media 'sync-a4' 'episode' 4 'sync-a'),(Media 'sync-a5' 'episode' 5 'sync-a'),(Media 'sync-b1' 'episode' 1 'sync-b'))
$synced = Sync-PlaylistCursors -Cursors @{ 'sync-a'=10006; 'sync-c'=20003 } -Queue $syncQueue -Shows $syncShows -Missing @((Media 'sync-b2' 'episode' 2 'sync-b'))
Assert-Equal 'a position ahead of the queue goes back, so no episode is skipped' $synced['sync-a'] 10005
Assert-Equal 'a lost position is rebuilt and counts a deferred episode' $synced['sync-b'] 10002
Assert-Equal 'a show with nothing queued keeps its position' $synced['sync-c'] 20003
Assert-True 'the show list is read again after a Plex refresh' ($managerSource.Contains('$library = @(Read-ManagedLibrary); $shows = @(Read-ManagedShows)'))
Assert-True 'the manager tells the planner who is already in the unfinished cycle' ($managerSource.Contains('Get-PlaylistRounds -CycleShowIds $cycleShowIds'))
$slotQueue = @((Media 'slot-episode-1' 'episode' 1 'show01'), (Media 'slot-missing-a'), (Media 'slot-episode-2' 'episode' 2 'show02'), (Media 'slot-missing-b'))
$slotMovies = @($slotQueue | Where-Object Type -eq 'movie')
$slotRepair = Replace-PlaylistMissingMovieSlots -Queue $slotQueue -MovieOrder $slotMovies -MissingIdentities @('slot-missing-a','slot-missing-b') -Replacements @((Media 'slot-replacement-a'),(Media 'slot-replacement-b'))
Assert-Equal 'deleted filler replacement keeps the first queue position' $slotRepair.Queue[1].Identity 'slot-replacement-a'
Assert-Equal 'deleted filler replacement keeps later queue position' $slotRepair.Queue[3].Identity 'slot-replacement-b'
Assert-Equal 'movie order receives replacements in the matching slots' ($slotRepair.Movies.Identity -join ',') 'slot-replacement-a,slot-replacement-b'
Assert-Equal 'slot repair leaves the saved queue untouched until its result is committed' $slotQueue[1].Identity 'slot-missing-a'
$slotBad = $false
try { Replace-PlaylistMissingMovieSlots -Queue $slotQueue -MovieOrder $slotMovies -MissingIdentities @('slot-missing-a','slot-missing-b') -Replacements @((Media 'slot-replacement-a'),(Media 'slot-replacement-a')) } catch { $slotBad = $true }
Assert-True 'replacement refuses duplicate random selections' $slotBad
$slotCurrent = @($slotQueue | Where-Object { $_.Identity -cne 'slot-missing-a' })
$manualRemoved = @(Get-PlaylistManualMovieRemovals -Queue $slotQueue -Current $slotCurrent -Library $slotQueue)
Assert-Equal 'a movie manually removed from the managed playlist becomes a replacement slot' ($manualRemoved -join ',') 'slot-missing-a'
$retiredNotReplaced = @(Get-PlaylistManualMovieRemovals -Queue $slotQueue -Current $slotCurrent -Library $slotQueue -RetiredIdentities @('slot-missing-a'))
Assert-Equal 'explicit watched retirement is not treated as a random replacement slot' $retiredNotReplaced.Count 0
$replacementGroupMovies = @((Media 'replacement-franchise-1'),(Media 'replacement-franchise-2'))
$replacementGroup = [pscustomobject]@{ Id='replacement-franchise'; Name='replacement franchise'; Kind='franchise'; Members=$replacementGroupMovies }
$replacementAnchored = Media 'replacement-show-movie'
$replacementWatched = Media 'replacement-watched'; $replacementWatched.Watched=$true
$replacementDeleted = @((Media 'replacement-deleted-a'),(Media 'replacement-deleted-b'))
$replacementPool = @(1..10 | ForEach-Object { Media ("replacement-random-$_") }) + $replacementGroupMovies + $replacementAnchored + $replacementWatched + $replacementDeleted
$replacementTestPath = Join-Path ([IO.Path]::GetTempPath()) ('movie-replacement-test-' + [guid]::NewGuid().ToString('N') + '.mkv')
[IO.File]::WriteAllText($replacementTestPath, 'test')
foreach ($movie in $replacementPool) { $movie.Paths = @($replacementTestPath) }
$replacementMovieOrder = @($replacementGroupMovies[0],(Media 'replacement-random-2'),(Media 'replacement-random-3'),$replacementDeleted[0],$replacementDeleted[1])
try {
    $plannedReplacements = @(Get-PlaylistMovieReplacements -Movies $replacementPool -Groups @($replacementGroup) -MovieOrder $replacementMovieOrder -MissingIdentities @($replacementDeleted.Identity) -ReservedIdentities @($replacementAnchored.Identity) -Seed 42)
    $repeatReplacements = @(Get-PlaylistMovieReplacements -Movies $replacementPool -Groups @($replacementGroup) -MovieOrder $replacementMovieOrder -MissingIdentities @($replacementDeleted.Identity) -ReservedIdentities @($replacementAnchored.Identity) -Seed 42)
}
finally { Remove-Item -LiteralPath $replacementTestPath -Force }
Assert-Equal 'removed movie slots receive the requested number of random replacements' $plannedReplacements.Count 2
Assert-Equal 'random movie replacement plan is deterministic for the saved seed' ($plannedReplacements.Identity -join ',') ($repeatReplacements.Identity -join ',')
Assert-Equal 'replacement follows queued franchise installments and their two-movie spacing' $plannedReplacements[0].Identity 'replacement-franchise-2'
Assert-Equal 'removed movie identities are not selected again' @($plannedReplacements | Where-Object Identity -in $replacementDeleted.Identity).Count 0
Assert-Equal 'replacement selection excludes show-linked movies reserved for anchors' @($plannedReplacements | Where-Object Identity -eq $replacementAnchored.Identity).Count 0
Assert-Equal 'replacement selection excludes watched movies' @($plannedReplacements | Where-Object Identity -eq $replacementWatched.Identity).Count 0
Assert-Equal 'replacement selection does not duplicate movies already in the saved order' @($plannedReplacements | Where-Object Identity -in @('replacement-random-2','replacement-random-3')).Count 0
$replacementWriteBlock = Get-SourceBetween -Script 'playlist-manager.ps1' -Start 'if ($manualMovieRemovalIds.Count -and -not $unresolved.Count)' -End '$status = @{}'
Assert-True 'manager applies group- and show-rule-aware replacements to manually removed movie slots' ($replacementWriteBlock -match 'Get-PlaylistMovieReplacements' -and $replacementWriteBlock -match 'Replace-PlaylistMissingMovieSlots' -and $replacementWriteBlock -match 'MovieOrder')

$resumeQueue = @($episodes | Where-Object { $_.ShowKey -notin @($shows[0..13].Key) })
$resumeQueue += @(1..2 | ForEach-Object { Media ('new-resume-' + $_) 'episode' $_ $standby.Key })
$resumeConsumed = @($shows | Sort-Object SortTitle,Identity | Select-Object -First 13 | ForEach-Object Identity)
$resumeStatus = @{}; $resumeStatus[$shows[13].Identity] = [pscustomobject]@{ Known=$true; Ended=$false; Final=0; Missing=@(); Future=@(); NextAirDate='' }
$resumePlan = Get-PlaylistRounds -Shows ($shows + $standby) -Episodes $resumeQueue -Original @() -Replacements @() -TvStatus $resumeStatus -ActiveIds @($shows.Identity) -CycleConsumed $resumeConsumed
Assert-Equal 'downloaded standby resumes after already-consumed cycle prefix' $resumePlan.Rounds[0].Episodes[0].ShowKey 'show15'
Assert-Equal 'downloaded standby is sorted into its correct rotation position' $resumePlan.Rounds[0].Episodes[-1].ShowKey 'show26'

$darkMatter = Media 'dark-matter' 'show'
$darkMatter.Title = 'Dark Matter'; $darkMatter.SortTitle = 'Dark Matter'
$darkMatterFirst = Media 'darkmatter-s1e1' 'episode' 1 $darkMatter.Key
$darkMatterFirst.Show = $darkMatter.Title
$darkMatterNext = Media 'darkmatter-s2e3' 'episode' 3 $darkMatter.Key
$darkMatterNext.Show = $darkMatter.Title; $darkMatterNext.Season = 2
$darkMatterEpisodes = @($darkMatterFirst, $darkMatterNext)
$darkMatterCursors = @{ $shows[0].Identity = 10001; $darkMatter.Identity = 20002 }
$darkMatterConsumed = @($shows | Sort-Object SortTitle,Identity | Select-Object -Skip 1 -First 12 | ForEach-Object Identity)
$darkMatterBlockedEpisodes = @($short | Where-Object ShowKey -ne $shows[13].Key) + $darkMatterEpisodes
$darkMatterBlockedPlan = Get-PlaylistRounds -Shows ($shows + $darkMatter) -Episodes $darkMatterBlockedEpisodes `
    -Original @() -Replacements @() -TvStatus $knownEnd -Cursors $darkMatterCursors `
    -ActiveIds @($shows.Identity) -CycleConsumed $darkMatterConsumed -StartRound 8
Assert-Equal 'replacement in a blocked cycle starts at its first episode, not its stale cursor' `
    $darkMatterBlockedPlan.Cursors[$darkMatter.Identity] 10001
$darkMatterPlan = Get-PlaylistRounds -Shows ($shows + $darkMatter) -Episodes (@($short) + $darkMatterEpisodes) `
    -Original @() -Replacements @() -TvStatus $knownEnd -Cursors $darkMatterCursors `
    -ActiveIds @($shows.Identity) -CycleConsumed $darkMatterConsumed -StartRound 8
Assert-True 'alphabetically earlier replacement joins the current cycle' `
    ('dark-matter' -in $darkMatterPlan.Rounds[0].Episodes.ShowKey)
Assert-Equal 'newly activated show ignores its stale later-season cursor' @($darkMatterPlan.Rounds[0].Episodes | Where-Object ShowKey -eq 'dark-matter')[0].Identity 'darkmatter-s1e1'

$rotationNames = @('The Bear','Castle Rock','Curb Your Enthusiasm','Doctor Who','Euphoria','Fable','Hacks','House of the Dragon','Impuros',"It's Always Sunny in Philadelphia",'Jurassic World','Lanterns','Louis Theroux: Life on the Edge','Modern Family','New Bandits','Parks and Recreation','Penn & Teller: Fool Us','The Simpsons','The Sopranos','South Park','Spider-Noir','Star Wars: The Clone Wars','Ted Lasso',"Widow's Bay",'X-Men')
$repairShows = @($rotationNames | ForEach-Object { $s=Media $_ 'show'; if($s.Title -eq 'The Bear'){$s.SortTitle='Bear'}; $s })
$repairQueue = @(); $repairTv = 0; $repairMovie = 0
for($cycle=1;$cycle -le 2;$cycle++) {
    foreach($s in $repairShows) {
        $epNo = if($s.Title -eq 'Penn & Teller: Fool Us' -and $cycle -eq 1){5} elseif($s.Title -eq 'Penn & Teller: Fool Us'){4} else {$cycle}
        $repairQueue += (Media ('repair-' + $s.Key + '-' + $cycle) 'episode' $epNo $s.Key)
        $repairQueue[-1].Show=$s.Title
        $repairTv++
        if($repairTv % 5 -eq 0){$repairQueue += (Media ('repair-movie-' + (++$repairMovie))) }
    }
}
foreach($s in $repairShows | Select-Object -First 16) {
    $thirdEpisode = if($s.Title -eq 'New Bandits'){7}else{3}
    $repairQueue += (Media ('repair-' + $s.Key + '-3') 'episode' $thirdEpisode $s.Key)
    $repairQueue[-1].Show=$s.Title
    $repairTv++
    if($repairTv % 5 -eq 0){$repairQueue += (Media ('repair-movie-' + (++$repairMovie))) }
}
$repair = Repair-PlaylistQueueBeforeBlockedShow -Queue $repairQueue -Shows $repairShows -ActiveIds @($repairShows.Identity) -StopShow 'New Bandits'
Assert-Equal 'cycle repair stops before the blocked show rather than wrapping to Bear' $repair.Queue[-1].Show 'Modern Family'
Assert-True 'cycle repair excludes blocked New Bandits from the current cycle' (@($repair.Queue|Where-Object { $_.Show -eq 'New Bandits' -and $_.Season -eq 1 -and $_.Episode -eq 3 }).Count -eq 0)
Assert-Equal 'cycle repair retains the two complete prior cycles and only the valid preceding shows' @($repair.Queue|Where-Object Type -eq 'episode').Count 64
$pennRepair=@($repair.Queue|Where-Object Show -eq 'Penn & Teller: Fool Us')
Assert-Equal 'Penn & Teller remains queued and episode-sorted' ($pennRepair.Season -join ',') '1,1'
Assert-Equal 'Penn & Teller earlier cycle contains E04 before E05' ($pennRepair.Episode -join ',') '4,5'
Assert-Equal 'repaired current partial cycle is recorded as consumed through its predecessor' @($repair.CycleConsumed).Count 14

$seed = @($episodes|Where-Object Episode -eq 2)
$anchored = Get-PlaylistRounds -Shows $shows -Episodes $episodes -Original $seed -Replacements @() -TvStatus @{}
Assert-Equal 'manual queue anchor prevents older episode reintroduction' $anchored.Rounds[0].Episodes[0].Episode 2
$missingStatus = @{}
$missingStatus[$shows[0].Identity] = [pscustomobject]@{ Known = $true; Ended = $false; Final = 10003; Missing = @([pscustomobject]@{Number=10002}); NextAirDate = '' }
$gap = Get-PlaylistRounds -Shows $shows -Episodes $episodes -Original @() -Replacements @() -TvStatus $missingStatus
Assert-Equal 'known missing episode prevents jumping to later episodes' @($gap.Rounds).Count 1
$more = Get-PlaylistRounds -Shows $shows -Episodes $episodes -Original @() -Replacements @() -TvStatus @{} -Cursors $plan.Cursors -ActiveIds $plan.ActiveIds -StartRound 4
Assert-Equal 'rerun after all planned episodes adds no duplicate rounds' @($more.Rounds).Count 0

$movies = @(1..40 | ForEach-Object { Media ('movie{0:00}' -f $_) })
$empty = Get-PlaylistMovies -Movies $movies -Groups @() -Slots 0 -Seed 42
Assert-Equal 'no complete round means no random movie dump' @($empty.Movies).Count 0
$mp = Get-PlaylistMovies -Movies $movies -Groups @() -Slots 10 -Seed 42
Assert-Equal 'explicit null existing queue initializes as an array' @( (Get-PlaylistMovies -Movies $movies -Groups @() -Slots 5 -Seed 42 -Existing $null).Movies ).Count 5
Assert-Equal 'two TV rounds create exactly ten ordinary movies' @($mp.Movies).Count 10
Assert-Equal 'movie draw has no duplicates' @($mp.Movies.Identity|Select-Object -Unique).Count 10
$repeat = Get-PlaylistMovies -Movies $movies -Groups @() -Slots 10 -Seed 42
Assert-Equal 'same seed produces repeatable preview' ($mp.Movies.Identity -join ',') ($repeat.Movies.Identity -join ',')
$extended = Get-PlaylistMovies -Movies $movies -Groups @() -Slots 15 -Seed 42 -Existing $mp.Movies
Assert-Equal 'extension preserves prior random selections' ($extended.Movies[0..9].Identity -join ',') ($mp.Movies.Identity -join ',')
Assert-Equal 'extension adds only newly required slots' @($extended.Movies).Count 15
$preferred = Get-PlaylistMovies -Movies $movies -Groups @() -Slots 5 -Seed 42 -Preferred $movies[20..39]
Assert-Equal 'initial import preserves existing random movie choices' $preferred.Movies[0].Identity $movies[20].Identity
Assert-Equal 'preferences do not dump the whole copied tail' @($preferred.Movies).Count 5
$gMovies = @(1..3|ForEach-Object { Media ('group-' + $_) 'movie' $_ })
$group = [pscustomobject]@{ Id = 'g'; Name = 'story'; Kind = 'franchise'; Members = $gMovies }
# Seed an already-selected first installment with two preceding random films.
$prior = @($movies[0], $movies[1], $gMovies[0])
$gp = Get-PlaylistMovies -Movies ($movies + $gMovies) -Groups @($group) -Slots 3 -Seed 8 -Existing $prior
$positions = @(for($i=0;$i -lt $gp.Movies.Count;$i++){if($gp.Movies[$i].Identity -in $gMovies.Identity){$i}})
Assert-Equal 'group expansion reaches its final installment' $gp.Movies[-1].Identity 'group-3'
Assert-Equal 'exactly two unrelated movies separate installments' ($positions[1] - $positions[0]) 3
Assert-Equal 'spacing persists for the third installment' ($positions[2] - $positions[1]) 3
Assert-Equal 'no random tail beyond the last installment' @($gp.Movies).Count 9
Assert-Equal 'group entries stay in installment order' ((@($gp.Movies | Where-Object { $_.Identity -in $gMovies.Identity }).Identity) -join ',') 'group-1,group-2,group-3'
$scarce = Get-PlaylistMovies -Movies @($movies[0],$movies[1],$gMovies[0],$gMovies[1],$gMovies[2]) -Groups @($group) -Slots 3 -Seed 1 -Existing $prior
Assert-True 'insufficient fillers is an explicit shortage' ($scarce.Stop -match 'Not enough unrelated')
$watched = Media 'watched'; $watched.Watched = $true
$filtered = Get-PlaylistMovies -Movies ($movies + $watched) -Groups @() -Slots 40 -Seed 2
Assert-True 'watched films do not enter random selection' ('watched' -notin $filtered.Movies.Identity)
$queue = @(Merge-PlaylistQueue -Rounds $plan.Rounds[0..1] -Movies $mp.Movies)
Assert-Equal 'two merged rounds contain 60 items' $queue.Count 60
Assert-Equal 'movie after five TV episodes' $queue[5].Type 'movie'
Assert-Equal 'TV resumes immediately after a movie' $queue[6].Type 'episode'
Assert-Equal 'last entry of a round is a movie' $queue[29].Type 'movie'
$partialQueue = @(Merge-PlaylistQueue -Rounds @([pscustomobject]@{ Episodes = $episodes[0..3] }) -Movies @())
Assert-Equal 'available partial cycle is kept without inventing a fifth slot' $partialQueue.Count 4

$middleShort = @($episodes | Where-Object { $_.ShowKey -ne 'show14' -or $_.Episode -eq 1 })
$untilGap = Get-PlaylistRounds -Shows $shows -Episodes $middleShort -Original @() -Replacements @() -TvStatus @{}
Assert-Equal 'future cycle keeps the eligible ordered prefix before its blocker' @($untilGap.Rounds).Count 2
Assert-Equal 'partial future cycle keeps the first thirteen eligible shows' @($untilGap.Rounds[1].Episodes).Count 13
Assert-Equal 'partial cycle stops immediately before the unavailable fourteenth show' $untilGap.Rounds[1].Episodes[-1].ShowKey 'show13'
Assert-True 'cycle stop names the first blocked show and reason' ($untilGap.Stop[0] -match 'stopped after 13 of 25 show slots; blocked: show14: no eligible next episode and no downloaded standby is ready')
Assert-Equal 'partial-cycle prefix is persisted for exact resumption' @($untilGap.CycleConsumed).Count 13
Assert-Equal 'partial cycle is resumed with the same cycle number' $untilGap.NextCycleNumber 2
$blockedAgain = Get-PlaylistRounds -Shows $shows -Episodes $middleShort -Original @() -Replacements @() -TvStatus @{} -Cursors $untilGap.Cursors -ActiveIds $untilGap.ActiveIds -CycleConsumed $untilGap.CycleConsumed -StartRound $untilGap.NextCycleNumber
Assert-Equal 'retry cannot skip the missing show to start another cycle' @($blockedAgain.Rounds).Count 0
$updated = $middleShort + (Media 'new-show14-2' 'episode' 2 'show14')
$resume = Get-PlaylistRounds -Shows $shows -Episodes $updated -Original @() -Replacements @() -TvStatus @{} -Cursors $untilGap.Cursors -ActiveIds $untilGap.ActiveIds -CycleConsumed $untilGap.CycleConsumed -StartRound $untilGap.NextCycleNumber
Assert-Equal 'downloaded content resumes at the blocked show' $resume.Rounds[0].Episodes[0].ShowKey 'show14'
Assert-Equal 'resume completes the twelve remaining rotation positions' @($resume.Rounds[0].Episodes).Count 12
$gapMovies = (Get-PlaylistMovies -Movies $movies -Groups @() -Slots 7 -Seed 42).Movies
$gapQueue = @(Merge-PlaylistQueue -Rounds $untilGap.Rounds -Movies $gapMovies)
Assert-Equal '38 queued TV episodes receive seven earned movie slots' @($gapQueue|Where-Object Type -eq 'movie').Count 7
Assert-Equal 'three trailing episodes carry cadence across retry' (Get-PlaylistEpisodeOffset $gapQueue) 3
$resumeMovies = @($gapMovies) + @($movies | Where-Object { $_.Identity -notin $gapMovies.Identity } | Select-Object -First 3)
$resumedQueue = @(Merge-PlaylistContinuation -BaseQueue $gapQueue -Rounds @($resume.Rounds[0]) -Movies $resumeMovies)
Assert-Equal 'next movie follows two resumed episodes that finish the pending five' $resumedQueue[$gapQueue.Count+2].Type 'movie'

# The existing queue is the viewing continuation point, NOT a request to rebuild
# a round from alphabetic position one. Even watched/partial historical entries
# remain until an explicitly approved removal policy says otherwise.
$spider = Media 'already-queued-spider' 'episode' 4 $shows[23].Key
$spider.Watched = $true
$partial = Media 'already-queued-partial' 'episode' 6 $shows[23].Key
$base = @($spider, (Media 'already-queued-star' 'episode' 6 $shows[24].Key), $movies[4], $partial, $movies[2], $movies[0])
$continuation = New-PlaylistContinuationState -Queue $base -Shows $shows -Replacements @() -Server 'fake' -SourceId '1' -TargetId '2'
Assert-Equal 'continuation imports existing order exactly, not alphabetically' ($continuation.Queue.Identity -join ',') ($base.Identity -join ',')
Assert-Equal 'viewing head stays Spider-Noir-like, even if now watched' $continuation.Queue[0].Identity $spider.Identity
Assert-Equal 'import cursor includes the incomplete last round' $continuation.Cursors[$shows[23].Identity] 10006
Assert-Equal 'historical entries are not falsely recorded as new full rounds' @($continuation.Rounds).Count 0
$unchanged = @(Merge-PlaylistContinuation -BaseQueue $base -Rounds @() -Movies @($base|Where-Object Type -eq 'movie'))
Assert-Equal 'shortage preserves already-queued partial-round entries' ($unchanged.Identity -join ',') ($base.Identity -join ',')
$suffixMovies = @($base|Where-Object Type -eq 'movie') + $movies[10..14]
$appended = @(Merge-PlaylistContinuation -BaseQueue $base -Rounds @($plan.Rounds[0]) -Movies $suffixMovies)
Assert-Equal 'new episodes preserve relative order of every existing item' ((@($appended | Where-Object { $_.Identity -in $base.Identity }).Identity) -join ',') ($base.Identity -join ',')
Assert-Equal 'only a complete extension is appended' $appended.Count ($base.Count+30)
$bad=$false
try { Merge-PlaylistContinuation -BaseQueue $base -Rounds @() -Movies @($base|Where-Object Type -eq 'movie'|Sort-Object Identity) } catch { $bad=$true }
Assert-True 'existing movie tail cannot be silently reordered' $bad

# Continue after the next earned movie, not after the entire movie reserve.
$reserveBase = @($plan.Rounds[0].Episodes[0..4]) + $movies[0..10]
$newSegment = [pscustomobject]@{Number=2;Episodes=@($plan.Rounds[1].Episodes[0..12])}
$woven = @(Merge-PlaylistContinuation -BaseQueue $reserveBase -Rounds @($newSegment) -Movies $movies[0..10])
Assert-Equal 'TV continuation starts immediately after Next Goal Wins-like anchor' $woven[6].Identity $newSegment.Episodes[0].Identity
Assert-Equal 'five new episodes consume the next already queued movie' $woven[11].Identity $movies[1].Identity
Assert-Equal 'next five new episodes consume the following queued movie' $woven[17].Identity $movies[2].Identity
Assert-Equal 'existing movie reserve supplies slots without extra movies' @($woven|Where-Object Type -eq 'movie').Count 11
Assert-Equal 'every old movie retains its original relative order' ((@($woven|Where-Object Type -eq 'movie').Identity)-join ',') ($movies[0..10].Identity-join ',')
Assert-Equal 'original queue head is not moved' $woven[0].Identity $reserveBase[0].Identity
$weaveContext = Get-PlaylistContinuationContext $woven
Assert-Equal 'three episodes before gap resume before unearned next movie' $weaveContext.Offset 3
$resumedSegment = [pscustomobject]@{Number=2;Episodes=@($plan.Rounds[1].Episodes[13..24])}
$wovenMore = @(Merge-PlaylistContinuation -BaseQueue $woven -Rounds @($resumedSegment) -Movies $movies[0..10])
Assert-Equal 'resume at missing show precedes the unused movie reserve' $wovenMore[$weaveContext.Prefix.Count].Identity $resumedSegment.Episodes[0].Identity
Assert-Equal 'two resumed episodes finish the old five before the movie' $wovenMore[$weaveContext.Prefix.Count+2].Identity $weaveContext.Tail[0].Identity
Assert-Equal 'retry without new episodes changes no order' ((@(Merge-PlaylistContinuation -BaseQueue $woven -Rounds @() -Movies $movies[0..10]).Identity)-join ',') ($woven.Identity-join ',')

$wanted = Media 'old'; $found = Media 'new'; $found.Ids = $wanted.Ids
Assert-Equal 'stable identity resolves a changed ratingKey' (Resolve-PlaylistMedia $wanted @($found)).Key 'new'
Assert-Equal 'missing library media stays unresolved' (Resolve-PlaylistMedia $wanted @()) $null
Assert-Equal 'ambiguous identity does not pick an arbitrary edition' (Resolve-PlaylistMedia $wanted @($found,$wanted)) $null
$validProbe = Test-PlaylistMediaProbeJson '{"media":{"track":[{"@type":"General","FileSize":"1024"},{"@type":"Video","Format":"AVC"}]}}' 1024
Assert-True 'integrity probe accepts a readable video track with matching size' $validProbe.Healthy
$headerOnlyProbe = Test-PlaylistMediaProbeJson '{"media":{"track":[{"@type":"General","FileSize":"8"}]}}' 8
Assert-False 'integrity probe flags a container with no video stream' $headerOnlyProbe.Healthy
$sizeProbe = Test-PlaylistMediaProbeJson '{"media":{"track":[{"@type":"General","FileSize":"8"},{"@type":"Video"}]}}' 16
Assert-True 'integrity probe explains a reported-size mismatch' ($sizeProbe.Reason -match 'possible truncation')
$invalidProbe = Test-PlaylistMediaProbeJson 'not-json' 8
Assert-False 'integrity probe flags unreadable metadata output' $invalidProbe.Healthy
$cadenceQueue = @((Media 'cadence-movie-a')) + @(1..4 | ForEach-Object { Media ("cadence-episode-$_") 'episode' $_ 'show01' }) + @((Media 'cadence-movie-b'),(Media 'cadence-after-b' 'episode' 5 'show01'))
$cadenceGaps = @(Get-PlaylistCadenceGaps -Queue $cadenceQueue -EpisodesPerMovie 5)
Assert-Equal 'four-episode movie interval is detected as cadence gap' $cadenceGaps.Count 1
Assert-Equal 'cadence gap identifies the following movie' $cadenceGaps[0].NextMovie.Identity 'cadence-movie-b'
Assert-Equal 'cadence gap reports one-based position of the preceding movie' $cadenceGaps[0].PreviousPosition 1
Assert-Equal 'cadence gap reports one-based position of the following movie' $cadenceGaps[0].NextPosition 6
$tailQueue = $cadenceQueue + @((Media 'reserve-movie-a'),(Media 'reserve-movie-b'))
Assert-Equal 'movie-only reserve tail does not create false cadence gaps' @(Get-PlaylistCadenceGaps -Queue $tailQueue -EpisodesPerMovie 5).Count 1
$fullCadence = @((Media 'full-movie-a')) + @(1..5 | ForEach-Object { Media ("full-episode-$_") 'episode' $_ 'show01' }) + @((Media 'full-movie-b'),(Media 'full-after-b' 'episode' 6 'show01'))
$fullCadenceGaps = @(Get-PlaylistCadenceGaps -Queue $fullCadence -EpisodesPerMovie 5)
Assert-Equal 'five-episode movie interval is accepted' $fullCadenceGaps.Count 0

$bfShows = @(
    [pscustomobject]@{ Identity='bf-show-a'; Key='bf-key-a'; SortTitle='A'; Title='Show A' },
    [pscustomobject]@{ Identity='bf-show-b'; Key='bf-key-b'; SortTitle='B'; Title='Show B' },
    [pscustomobject]@{ Identity='bf-show-c'; Key='bf-key-c'; SortTitle='C'; Title='Show C' }
)
$bfQueue = @( (Media 'bf-movie-1'),
    (Media 'bf-a-1' 'episode' 1 'bf-key-a'),(Media 'bf-b-1' 'episode' 1 'bf-key-b'),
    (Media 'bf-a-2' 'episode' 2 'bf-key-a'),(Media 'bf-b-2' 'episode' 2 'bf-key-b'),
    (Media 'bf-movie-2'),(Media 'bf-tail' 'episode' 9 'bf-key-c') )
$bfEpisodes = @( (Media 'bf-c-1' 'episode' 1 'bf-key-c'),(Media 'bf-c-2' 'episode' 2 'bf-key-c'),
    (Media 'bf-a-3' 'episode' 3 'bf-key-a') )
$bf = Fill-PlaylistCadenceGaps -Queue $bfQueue -Shows $bfShows -Episodes $bfEpisodes -ActiveIds @('bf-show-a','bf-show-b','bf-show-c')
Assert-Equal 'backfill fills a short TV block' @($bf.Filled).Count 1
Assert-Equal 'backfill inserts exactly one entry' @($bf.Queue).Count (@($bfQueue).Count + 1)
Assert-Equal 'backfill places the episode before the following movie' $bf.Queue[5].Identity 'bf-c-1'
Assert-Equal 'backfill preserves the relative order of every existing item' `
    ((@($bf.Queue | Where-Object { $_.Identity -ne 'bf-c-1' }).Identity) -join ',') ((@($bfQueue).Identity) -join ',')
Assert-Equal 'backfill removes the cadence gap' @(Get-PlaylistCadenceGaps -Queue $bf.Queue -EpisodesPerMovie 5).Count 0
Assert-Equal 'backfill names the show that supplied the episode' $bf.Filled[0].Show.Title 'Show C'
$bfNone = Fill-PlaylistCadenceGaps -Queue $bfQueue -Shows $bfShows -Episodes @() -ActiveIds @('bf-show-a','bf-show-b','bf-show-c')
Assert-Equal 'backfill leaves a gap unsolved when no episode is available' @($bfNone.Filled).Count 0
Assert-Equal 'backfill reports the unsolved gap' @($bfNone.Unfilled).Count 1
Assert-Equal 'backfill never changes the queue when it cannot fill' ((@($bfNone.Queue).Identity) -join ',') ((@($bfQueue).Identity) -join ',')
$bfCursor = Fill-PlaylistCadenceGaps -Queue $bfQueue -Shows $bfShows -Episodes $bfEpisodes -Cursors @{ 'bf-show-c' = 10001 } -ActiveIds @('bf-show-a','bf-show-b','bf-show-c')
Assert-Equal 'backfill respects the saved cursor instead of reusing an older episode' $bfCursor.Queue[5].Identity 'bf-c-2'
$bfDuplicate = Fill-PlaylistCadenceGaps -Queue $bfQueue -Shows $bfShows -Episodes $bfEpisodes -ActiveIds @('bf-show-a','bf-show-b')
Assert-Equal 'backfill never gives one block two episodes of the same show' @($bfDuplicate.Filled).Count 0
$bfFullQueue = @( (Media 'bf-full-movie-1'),
    (Media 'bf-full-a-1' 'episode' 1 'bf-key-a'),(Media 'bf-full-b-1' 'episode' 1 'bf-key-b'),
    (Media 'bf-full-a-2' 'episode' 2 'bf-key-a'),(Media 'bf-full-b-2' 'episode' 2 'bf-key-b'),
    (Media 'bf-full-c-1' 'episode' 1 'bf-key-c'),(Media 'bf-full-movie-2') )
$bfFull = Fill-PlaylistCadenceGaps -Queue $bfFullQueue -Shows $bfShows -Episodes $bfEpisodes -ActiveIds @('bf-show-a','bf-show-b','bf-show-c')
Assert-Equal 'backfill leaves a complete five-episode block untouched' @($bfFull.Filled).Count 0

$bfCycleShows = @(
    [pscustomobject]@{ Identity='bfc-a'; Key='bfck-a'; SortTitle='A'; Title='A' },
    [pscustomobject]@{ Identity='bfc-b'; Key='bfck-b'; SortTitle='B'; Title='B' },
    [pscustomobject]@{ Identity='bfc-c'; Key='bfck-c'; SortTitle='C'; Title='C' },
    [pscustomobject]@{ Identity='bfc-d'; Key='bfck-d'; SortTitle='D'; Title='D' },
    [pscustomobject]@{ Identity='bfc-e'; Key='bfck-e'; SortTitle='E'; Title='E' }
)
$bfCycleQueue = @( (Media 'bfc-m1'),
    (Media 'bfc-a1' 'episode' 1 'bfck-a'),(Media 'bfc-b1' 'episode' 1 'bfck-b'),
    (Media 'bfc-d1' 'episode' 1 'bfck-d'),(Media 'bfc-e1' 'episode' 1 'bfck-e'),
    (Media 'bfc-m2'),(Media 'bfc-a2' 'episode' 2 'bfck-a'),
    (Media 'bfc-m3'),(Media 'bfc-b2' 'episode' 2 'bfck-b'),
    (Media 'bfc-m4'),(Media 'bfc-d2' 'episode' 2 'bfck-d'),
    (Media 'bfc-m5'),(Media 'bfc-e2' 'episode' 2 'bfck-e') )
$bfCycleEpisodes = @((Media 'bfc-c1' 'episode' 1 'bfck-c'))
$bfCycle = Fill-PlaylistCadenceGaps -Queue $bfCycleQueue -Shows $bfCycleShows -Episodes $bfCycleEpisodes -ActiveIds @('bfc-a','bfc-b','bfc-c','bfc-d','bfc-e')
Assert-Equal 'cycle-aware backfill fills the short block' @($bfCycle.Filled).Count 1
Assert-Equal 'cycle-aware backfill inserts the missing show in alphabetical position' $bfCycle.Queue[3].Identity 'bfc-c1'
Assert-Equal 'cycle-aware backfill never repeats a show already used in the cycle' @(@($bfCycle.Queue | Where-Object { $_.ShowKey -eq 'bfck-c' })).Count 1

$bfOrderShows = @(
    [pscustomobject]@{ Identity='bfo-a'; Key='bfok-a'; SortTitle='A'; Title='A' },
    [pscustomobject]@{ Identity='bfo-b'; Key='bfok-b'; SortTitle='B'; Title='B' },
    [pscustomobject]@{ Identity='bfo-c'; Key='bfok-c'; SortTitle='C'; Title='C' }
)
$bfOrderQueue = @( (Media 'bfo-m1'),
    (Media 'bfo-a1' 'episode' 1 'bfok-a'),(Media 'bfo-b1' 'episode' 1 'bfok-b'),
    (Media 'bfo-a2' 'episode' 2 'bfok-a'),(Media 'bfo-b2' 'episode' 2 'bfok-b'),
    (Media 'bfo-m2'),(Media 'bfo-c1' 'episode' 1 'bfok-c'),(Media 'bfo-m3') )
$bfOrderEpisodes = @((Media 'bfo-c2' 'episode' 2 'bfok-c'))
$bfOrder = Fill-PlaylistCadenceGaps -Queue $bfOrderQueue -Shows $bfOrderShows -Episodes $bfOrderEpisodes -ActiveIds @('bfo-a','bfo-b','bfo-c')
Assert-Equal 'backfill never puts a later episode ahead of an earlier queued episode of the same show' @($bfOrder.Filled).Count 0
Assert-Equal 'backfill leaves the queue untouched when the only standby would invert its episode order' ((@($bfOrder.Queue).Identity) -join ',') ((@($bfOrderQueue).Identity) -join ',')

$ops = @(Get-PlaylistSyncOperations -Desired $movies[0..2] -Current @($movies[0],$movies[3]))
Assert-Equal 'sync adds only missing items' @($ops|Where-Object Kind -eq 'add').Count 2
Assert-Equal 'sync removes unwanted references, not files' @($ops|Where-Object Kind -eq 'remove').Count 1
$same = @(Get-PlaylistSyncOperations -Desired $movies[0..2] -Current $movies[0..2])
Assert-Equal 'already synchronized playlist is idempotent' $same.Count 0
$bad = $false
try { Get-PlaylistSyncOperations -Desired @($movies[0],$movies[0]) -Current @() } catch { $bad = $true }
Assert-True 'duplicate desired entries are refused' $bad
$guardQueue = @(1..243 | ForEach-Object {
    $type = if ($_ -in @(61,108,231)) { 'movie' } else { 'episode' }
    Media ("guard-item-$_") $type $_ 'guard-show'
})
Assert-True 'complete saved queue passes the preservation guard' (Assert-PlaylistBaseQueuePreserved -BaseQueue $guardQueue -Desired $guardQueue)
foreach ($position in @(61,108,231)) {
    $missingGuardItem = $false
    $proposalWithHole = @($guardQueue | Where-Object Identity -CNE $guardQueue[$position - 1].Identity)
    try { [void](Assert-PlaylistBaseQueuePreserved -BaseQueue $guardQueue -Desired $proposalWithHole) } catch { $missingGuardItem = $_.Exception.Message -match 'omitted or reordered' }
    Assert-True "saved movie at position $position cannot be omitted from a proposal" $missingGuardItem
}
$reorderedGuardQueue = @($guardQueue[1],$guardQueue[0]) + @($guardQueue | Select-Object -Skip 2)
$bad = $false
try { [void](Assert-PlaylistBaseQueuePreserved -BaseQueue $guardQueue -Desired $reorderedGuardQueue) } catch { $bad = $_.Exception.Message -match 'omitted or reordered' }
Assert-True 'saved item reordering is rejected by the preservation guard' $bad

$script:PlaylistBase = 'http://127.0.0.1:1'
$script:SourcePlaylistId = '1'; $script:ManagedPlaylistId = '2'; $script:PlaylistApply = $true
$bad = $false
try { Invoke-PlaylistPlex '/playlists/1/items/5' 'Delete' } catch { $bad = $_.Exception.Message -match 'outside the managed' }
Assert-True 'API guard refuses mutation of the original' $bad
$bad = $false
try { Invoke-PlaylistPlex '/library/metadata/8' 'Delete' } catch { $bad = $_.Exception.Message -match 'restricted' }
Assert-True 'API guard refuses library/media deletion' $bad
$script:PlaylistApply = $false
$bad = $false
try { Invoke-PlaylistPlex '/playlists/2/items/5' 'Delete' } catch { $bad = $_.Exception.Message -match 'require -Apply' }
Assert-True 'preview cannot perform playlist writes' $bad

# Provider behavior is tested with a deterministic metadata fake, not a real key.
function Get-PlaylistMetadata {
    param([string]$Path)
    if ($script:MetadataFails) { throw 'provider unavailable' }
    if ($Path -eq 'tv/99') { return [pscustomobject]@{ status='Ended'; seasons=@([pscustomobject]@{season_number=1}) } }
    if ($Path -eq 'tv/99/season/1') {
        return [pscustomobject]@{ episodes=@(
            [pscustomobject]@{season_number=1;episode_number=1;air_date='2000-01-01'},
            [pscustomobject]@{season_number=1;episode_number=2;air_date='2000-01-02'},
            [pscustomobject]@{season_number=1;episode_number=3;air_date='2099-01-03'}
        ) }
    }
    if ($Path -eq 'tv/98') { return [pscustomobject]@{ status='Ended'; seasons=@([pscustomobject]@{season_number=1}) } }
    if ($Path -eq 'tv/98/season/1') {
        return [pscustomobject]@{ episodes=@(
            [pscustomobject]@{season_number=1;episode_number=1;air_date='2000-01-01';id=981},
            [pscustomobject]@{season_number=1;episode_number=2;air_date='2000-01-02';id=982},
            [pscustomobject]@{season_number=1;episode_number=3;air_date='2000-01-03';id=983}
        ) }
    }
    throw 'Unexpected fake metadata request.'
}
$providerShow = Media 'provider-show' 'show'; $providerShow.Ids += 'tmdb://99'
$localEpisode = Media 'provider-episode' 'episode' 1 $providerShow.Key
$script:MetadataFails = $false
$tv = Get-PlaylistTvStatus $providerShow @($localEpisode) 10001
Assert-True 'TMDb status is accepted only after successful metadata read' $tv.Known
Assert-True 'TMDb ended status is represented' $tv.Ended
Assert-Equal 'released missing episode is identified' $tv.Missing[0].Episode 2
Assert-Equal 'unaired future episode is not a missing-download notice' @($tv.Missing).Count 1
Assert-Equal 'next release date is available for notification' $tv.NextAirDate '2099-01-03'
Assert-Equal 'final episode includes future scheduled finale' $tv.Final 10003

# The download list must not inherit the rotation-cursor filter used for retirement.
$behindShow = Media 'behind-show' 'show'; $behindShow.Ids += 'tmdb://98'
$behindLocal = Media 'behind-episode' 'episode' 3 $behindShow.Key
$tvBehind = Get-PlaylistTvStatus $behindShow @($behindLocal) 10003 10001
Assert-Equal 'retirement check ignores episodes behind the cursor' @($tvBehind.Missing).Count 0
Assert-Equal 'download check keeps aired episodes behind the cursor' @($tvBehind.DownloadMissing).Count 2
Assert-Equal 'behind-cursor download episodes keep their episode number' $tvBehind.DownloadMissing[0].Episode 1
$tvWatched = Get-PlaylistTvStatus $behindShow @($behindLocal) 10003 10001 @('tmdb://982')
Assert-Equal 'watched episode is not offered for download again' @($tvWatched.DownloadMissing).Count 1
Assert-Equal 'unwatched behind-cursor episode remains downloadable' $tvWatched.DownloadMissing[0].Episode 1
# Plex may number a season differently: TMDb's E2 a Plex special, so TMDb's E3 is Plex's E2.
$shiftedLast = Media 'shifted-last' 'episode' 2 $behindShow.Key; $shiftedLast.Ids += 'tmdb://983'
$plexSpecial = Media 'plex-special' 'episode' 17 $behindShow.Key; $plexSpecial.Season = 0; $plexSpecial.Ids += 'tmdb://982'
$tvShifted = Get-PlaylistTvStatus $behindShow @($shiftedLast, $plexSpecial) 10001 10001
Assert-Equal 'an episode Plex numbers differently is not missing' (@($tvShifted.DownloadMissing | ForEach-Object Episode) -join ',') '1'
Assert-Equal 'planning sees the same gap' (@($tvShifted.Missing | ForEach-Object Episode) -join ',') '1'
$tvShifted = Get-PlaylistTvStatus $behindShow @($shiftedLast) 10001 10001
Assert-Equal 'a shifted number never hides the episode it replaces' (@($tvShifted.DownloadMissing | ForEach-Object Episode) -join ',') '1,2'
$otherShow = Media 'other-show-episode' 'episode' 1 'another-show'; $otherShow.Ids += 'tmdb://981'
$foreignId = Media 'foreign-id' 'episode' 1 $behindShow.Key; $foreignId.Ids += 'tmdb://555'
Assert-Equal 'an episode of another show does not count' (@((Get-PlaylistTvStatus $behindShow @($otherShow) 10001 10001).Missing).Count) 3
Assert-Equal 'an id TMDb does not list falls back to the number' (@((Get-PlaylistTvStatus $behindShow @($foreignId) 10001 10001).Missing | ForEach-Object Episode) -join ',') '2,3'
# Finishing a show must not list the seasons watched before it was in Plex.
$seenLocal = Media 'seen-episode' 'episode' 2 $behindShow.Key; $seenLocal.Watched = $true
Assert-Equal 'the download list starts at the first unwatched episode' (Get-PlaylistCollectionStart $behindShow @($seenLocal, $behindLocal) @($seenLocal)) 10003
$afterSeen = Get-PlaylistCollectionStart $behindShow @($seenLocal) @($seenLocal)
Assert-Equal 'with nothing unwatched it starts after the furthest watched' $afterSeen 10003
$tvFinished = Get-PlaylistTvStatus $behindShow @($seenLocal) 10003 $afterSeen @('tmdb://982')
Assert-Equal 'only later episodes of a watched show are offered' (@($tvFinished.DownloadMissing | ForEach-Object Episode) -join ',') '3'
Assert-Equal 'a watched episode counts after its file is deleted' (Get-PlaylistCollectionStart $behindShow @() @($seenLocal)) 10003
Assert-Equal 'a show never watched starts at its beginning' (Get-PlaylistCollectionStart $behindShow @() @()) 1
$script:MetadataFails = $true
$tv = Get-PlaylistTvStatus $providerShow @($localEpisode) 10001
Assert-False 'provider failure never fabricates an ended decision' $tv.Ended
Assert-False 'provider failure is explicitly unknown' $tv.Known
$script:MetadataFails = $false

# Execute the real synchronization algorithm against a fake Plex backend. No
# HTTP request, real playlist, token, playback state or media is touched.
$script:PlaylistApply = $true
$script:FakeItems = @($movies[2], $movies[0], $movies[3])
$script:FakeLibrary = $movies
$script:FakeWrites = @()
$script:IgnoreAdds = $false
$script:IgnoreMoves = $false
function Read-ManagedItems { param($Id) return $script:FakeItems }
function Invoke-PlaylistPlex {
    param([string]$Path, [string]$Method='Get')
    if ($Path -eq '/identity') { return ([xml]'<MediaContainer machineIdentifier="fake"/>').DocumentElement }
    $script:FakeWrites += "$Method $Path"
    if ($Path -notmatch '^/playlists/2/') { throw 'Fake backend detected a write outside managed copy.' }
    if ($Method -eq 'Delete') {
        if ($Path -eq '/playlists/2/items') { $script:FakeItems = @(); return }
        $id = ($Path -split '/')[-1]
        $script:FakeItems = @($script:FakeItems | Where-Object { $_.PlaylistItemId -ne $id })
    }
    elseif ($Path -match '/items\?uri=(.+)$') {
        $key = ([uri]::UnescapeDataString($Matches[1]) -split '/')[-1]
        if (-not $script:IgnoreAdds) { foreach($part in $key.Split(',')){ $script:FakeItems += @($script:FakeLibrary | Where-Object Key -eq $part)[0] } }
    }
    elseif ($Path -match '/items/([^/]+)/move(?:\?after=(.+))?$') {
        if ($script:IgnoreMoves) { return }
        $id = $Matches[1]; $after = $Matches[2]
        $moving = @($script:FakeItems | Where-Object PlaylistItemId -eq $id)[0]
        $list = [Collections.Generic.List[object]]::new()
        foreach ($x in $script:FakeItems) { if($x.PlaylistItemId -ne $id){ $list.Add($x) } }
        $index = 0
        if ($after) { for($i=0;$i -lt $list.Count;$i++){if($list[$i].PlaylistItemId -eq $after){$index=$i+1;break}} }
        $list.Insert($index,$moving); $script:FakeItems = @($list.ToArray())
    }
    else { throw 'Unexpected fake request.' }
}
$ok = Set-PlaylistIntendedItems -Desired $movies[0..2] -Current $script:FakeItems
Assert-True 'real sync algorithm verifies fake server order' $ok
Assert-Equal 'fake backend receives all desired items in order' ($script:FakeItems.Identity -join ',') ($movies[0..2].Identity -join ',')
Assert-True 'all mutations target only the managed playlist' (@($script:FakeWrites|Where-Object {$_ -notmatch '^\w+ /playlists/2/'}).Count -eq 0)
$script:FakeWrites = @()
[void](Set-PlaylistIntendedItems -Desired $movies[0..2] -Current $script:FakeItems)
Assert-Equal 'second sync sends no mutation when already correct' $script:FakeWrites.Count 0
$script:FakeItems = @($movies[0],$movies[2])
[void](Set-PlaylistIntendedItems -Desired $movies[0..2] -Current $script:FakeItems)
Assert-Equal 'recovery restores missing middle item at its exact position' ($script:FakeItems.Identity -join ',') ($movies[0..2].Identity -join ',')
$script:FakeItems = @($movies[2],$movies[0],$movies[1]); $script:IgnoreMoves = $true
[void](Set-PlaylistIntendedItems -Desired $movies[0..2] -Current $script:FakeItems)
Assert-Equal 'ineffective Plex move falls back to verified ordered references' ($script:FakeItems.Identity -join ',') ($movies[0..2].Identity -join ',')
$script:IgnoreMoves = $false
$script:FakeItems = @($movies[0]); $script:IgnoreAdds = $true
$bad = $false
try { Set-PlaylistIntendedItems -Desired $movies[0..2] -Current $script:FakeItems } catch { $bad = $_.Exception.Message -match 'absent|Verification' }
Assert-True 'server silently ignoring additions is a failure, not success' $bad
$script:IgnoreAdds = $false

$script:FakeLibrary = $guardQueue
$script:FakeItems = @($guardQueue | Where-Object Identity -notin @($guardQueue[60].Identity,$guardQueue[107].Identity,$guardQueue[230].Identity))
[void](Set-PlaylistIntendedItems -Desired $guardQueue -Current $script:FakeItems)
Assert-Equal 'sync restores all three missing entries without leaving playlist holes' ($script:FakeItems.Identity -join ',') ($guardQueue.Identity -join ',')
foreach ($position in @(61,108,231)) {
    Assert-Equal "sync restores the missing movie at position $position" $script:FakeItems[$position - 1].Identity $guardQueue[$position - 1].Identity
}

# 2026-12-30: 13 episodes stood after the last film, as a new cycle, until the moves reached them.
$script:FakeItems = @($guardQueue | Where-Object Identity -notin @($guardQueue[180..184].Identity)); $script:FakeWrites = @()
[void](Set-PlaylistIntendedItems -Desired $guardQueue -Current $script:FakeItems)
Assert-Equal 'each new item is moved to its place before the next one is added' (@($script:FakeWrites | ForEach-Object { if ($_ -match '/move') { 'move' } else { 'add' } }) -join ',') (@(1..5 | ForEach-Object { 'add', 'move' }) -join ',')
Assert-Equal 'new items added one at a time end in the intended order' ($script:FakeItems.Identity -join ',') ($guardQueue.Identity -join ',')

# --- Shows to consider ---
$showTmp = Join-Path ([IO.Path]::GetTempPath()) ('playlist-shows-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $showTmp)
$realMetadata = ${function:Get-PlaylistMetadata}; $realNews = ${function:Invoke-PlaylistNewsSearch}; $realAccount = ${function:Invoke-PlaylistPlexAccount}
try {
    $script:FakeTv = @{}
    $mkTv = {
        param($Id, $Name, $Status, $Seasons, $Next, $Votes)
        $script:FakeTv[$Id] = [pscustomobject]@{ id = $Id; name = $Name; original_name = $Name; vote_count = $Votes; status = $Status; type = 'Scripted'; first_air_date = '2019-01-01'; last_air_date = '2021-02-02'
            seasons = @($Seasons); next_episode_to_air = $Next; number_of_episodes = 20; episode_run_time = @(60); original_language = 'en'; overview = 'A <b>plot</b>'; external_ids = [pscustomobject]@{ imdb_id = "tt$Id" } }
    }
    $s1 = [pscustomobject]@{ season_number = 1; air_date = '2019-01-01' }; $s2 = [pscustomobject]@{ season_number = 2; air_date = $null }
    & $mkTv 1 'Alpha' 'Returning Series' @($s1) $null 900
    & $mkTv 2 'Alpha' 'Ended' @($s1) $null 500
    & $mkTv 3 'Bravo' 'Canceled' @($s1) $null 10
    & $mkTv 5 'Delta Force' 'Ended' @($s1) $null 10
    & $mkTv 4 'Owned' 'Ended' @($s1) $null 10
    function Get-PlaylistMetadata {
        param([string]$Path)
        if ($script:TvDown) { throw 'offline' }
        if ($Path -match '^tv/(\d+)') { return $script:FakeTv[[int]$Matches[1]] }
        $q = [uri]::UnescapeDataString(($Path -replace '^.*query=([^&]*).*$', '$1'))
        return [pscustomobject]@{ results = @($script:FakeTv.Values | Where-Object { $_.name -like "$q*" }) }
    }
    $showList = Join-Path $showTmp 'series.txt'; $showState = Join-Path $showTmp 'series-tmdb.json'
    [IO.File]::WriteAllLines($showList, [string[]]('Alpha', 'Bravo', 'Owned', 'No Such Show'))
    $library = @([pscustomobject]@{ Ids = @('tmdb://4') })
    $w = Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows $library
    Assert-Equal 'shows to consider leave out what is already in Plex' (@($w.Items.Title) -join '|') 'Alpha|Bravo'
    Assert-Equal 'an owned show is only named' ($w.Owned -join '|') 'Owned'
    $saved = @([IO.File]::ReadAllText($showState) | ConvertFrom-Json | ForEach-Object { $_ })
    Assert-Equal 'only an owned show is marked for removal from the note' (@($saved | Where-Object InPlex | ForEach-Object Text) -join '|') 'Owned'
    [void](Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows @())
    $saved = @([IO.File]::ReadAllText($showState) | ConvertFrom-Json | ForEach-Object { $_ })
    Assert-Equal 'a show that left Plex loses the mark' @($saved | Where-Object InPlex).Count 0
    Assert-Equal 'a show TMDb does not know is reported' ($w.Unmatched -join '|') 'No Such Show'
    Assert-True 'the best known of two namesakes is used and flagged' ($w.Items[0].Id -eq '1' -and $w.Items[0].Shared)
    Assert-Equal 'a cancellation is stated' $w.Items[1].Say 'Canceled'
    Assert-Equal 'a returning status alone is not called a renewal' $w.Items[0].Phase 'open'
    Assert-Equal 'a first look reports no changes' @($w.Items | Where-Object Change).Count 0
    Assert-Equal 'extra words in the note do not hide a show' (@('Bravo (outro nome)', 'Nada - Bravo' | ForEach-Object { (Find-PlaylistWantedShow $_).Id }) -join '|') '3|3'
    $guess = Find-PlaylistWantedShow 'Delta'
    Assert-True 'a match by the start of the name is marked as a guess' ($guess.Id -eq '5' -and $guess.Shared)
    $script:FakeTv[1].seasons = @($s1, $s2)
    $w = Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows $library
    Assert-Equal 'a newly announced season is reported as a change' $w.Items[0].Change 'Season 2 announced, no date'
    $script:TvDown = $true
    $w = Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows $library
    Assert-True 'without TMDb the last known facts stay' ($w.Items.Count -eq 2 -and $w.Failed -gt 0 -and $w.Items[0].Change -eq 'Season 2 announced, no date')
    $script:TvDown = $false

    $rss = { param($Heads) '<rss><channel>' + (-join @($Heads | ForEach-Object { "<item><title>$_ - Site</title><link>https://news.google.com/rss/articles/x</link><pubDate>Tue, 01 Dec 2026 08:00:00 GMT</pubDate><source url=`"https://s`">Site</source></item>" })) + '</channel></rss>' }
    $heads = "'Dark' Renewed for One Last Run", 'After Dark Season 1 Review', 'A dark new trailer', 'Dark Season 4 Trailer', "'Dark' Renewed for One Last Run", "'Dark' Cast Reunites"
    $picked = @(Select-PlaylistShowNews -Xml (& $rss $heads) -Title 'Dark').Title
    Assert-True 'headlines about other things and repeats are dropped' ($picked.Count -eq 3 -and @($picked | Where-Object { $_ -in $heads[0], $heads[3], $heads[5] }).Count -eq 3)
    Assert-Equal 'a finished show keeps only real developments' @(Select-PlaylistShowNews -Xml (& $rss $heads) -Title 'Dark' -Finished).Count 2
    $script:NewsAsked = 0
    function Invoke-PlaylistNewsSearch { param([string]$Query) $script:NewsAsked++; if ($script:NewsAsked -gt 1) { throw '429' }; return (& $rss @('Alpha Season 2 Trailer')) }
    $newsPath = Join-Path $showTmp 'series-news.json'
    $failure = Add-PlaylistShowNews -Items $w.Items -CachePath $newsPath -PauseSeconds 0
    Assert-True 'news stops at the first refusal and keeps what it has' ($failure -and $script:NewsAsked -eq 2 -and @($w.Items[0].News).Count -eq 1)
    $script:NewsAsked = 0
    [void](Add-PlaylistShowNews -Items $w.Items -CachePath $newsPath -PauseSeconds 0)
    Assert-Equal 'a show asked today is not asked again' $script:NewsAsked 1

    $script:AccountAsked = @(); $script:AccountCount = 2
    function Invoke-PlaylistPlexAccount {
        param([string]$Path, [string]$Site)
        $script:AccountAsked += $Path
        if ($script:AccountDown) { throw 'Plex is away' }
        if ($Path -like 'matches*%2F1') { return [xml]'<MediaContainer><Directory guid="plex://show/aaa"/></MediaContainer>' }
        if ($Path -like 'matches*') { return [xml]'<MediaContainer/>' }
        if ($Path -eq 'aaa/userState') { return [xml]"<MediaContainer><UserState viewedLeafCount=`"$script:AccountCount`"/></MediaContainer>" }
        if ($Path -eq 'aaa/children') { return [xml]'<MediaContainer><Directory index="0" ratingKey="s0"/><Directory index="1" ratingKey="s1"/><Directory index="2" ratingKey="s2"/></MediaContainer>' }
        if ($Path -like 's1/*') { return [xml]'<MediaContainer><Video index="1" title="One" originallyAvailableAt="2019-01-01"/><Video index="2" title="Two" viewCount="1" lastViewedAt="1700000000" originallyAvailableAt="2019-01-08"/><Video index="3" title="Three" viewCount="1" lastViewedAt="1700100000" originallyAvailableAt="2019-01-15"/></MediaContainer>' }
        return [xml]'<MediaContainer><Video index="1" title="Four &lt;4&gt;" originallyAvailableAt="2020-01-01"/><Video index="2" title="Five" originallyAvailableAt="2999-01-01"/></MediaContainer>'
    }
    $watchedPath = Join-Path $showTmp 'series-watched.json'
    Assert-Equal 'watched episodes are read without trouble' (Add-PlaylistShowProgress -Items $w.Items -CachePath $watchedPath) ''
    $progress = $w.Items[0].Progress
    Assert-True 'the next episode follows the furthest watched one, across seasons' ($progress.Next.S -eq 2 -and $progress.Next.E -eq 1 -and $progress.Out)
    Assert-True 'unmarked earlier and unaired later episodes are counted apart' ($progress.Holes -eq 1 -and $progress.Left -eq 1 -and $progress.Watched -eq 2)
    Assert-True 'a show never started has no next episode' ($null -eq $w.Items[1].Progress)
    $script:AccountAsked = @()
    [void](Add-PlaylistShowProgress -Items $w.Items -CachePath $watchedPath)
    Assert-Equal 'the account is not asked again within six hours' $script:AccountAsked.Count 0
    [IO.File]::WriteAllText($watchedPath, ([IO.File]::ReadAllText($watchedPath) -replace '"At":\s*"[^"]*"', '"At": "2020-01-01T00:00:00"'))
    $script:AccountDown = $true
    Assert-True 'without the account the last known progress stays' ((Add-PlaylistShowProgress -Items $w.Items -CachePath $watchedPath) -and $w.Items[0].Progress.Next.E -eq 1 -and $script:AccountAsked.Count -eq 1)
    Assert-False 'a season still coming out is not searched as a whole' $progress.WholeSeason
    $e = { param($S, $E, $Date, $Seen) [pscustomobject]@{ S = $S; E = $E; Title = ''; Date = $Date; Seen = $Seen } }
    $complete = @((& $e 1 1 '2019-01-01' '2020-01-01'), (& $e 1 2 '2019-01-08' ''), (& $e 2 1 '2020-01-01' ''), (& $e 2 2 '2020-01-08' ''))
    Assert-False 'in the middle of a season only the next episode is searched' (Get-PlaylistNextEpisode $complete).WholeSeason
    $complete[1].Seen = '2020-01-02'
    Assert-True 'a complete next season is searched as a whole' (Get-PlaylistNextEpisode $complete).WholeSeason
    Assert-Equal 'a season search names only the season' (Get-PlaylistSearchUrl -Template 'https://x/{query}' -Show 'A B' -Season 4) 'https://x/a%20b%20s04'
    $upToDate = Get-PlaylistNextEpisode @([pscustomobject]@{ S = 1; E = 1; Title = ''; Date = '2019-01-01'; Seen = '2020-01-01' }, [pscustomobject]@{ S = 1; E = 2; Title = ''; Date = '2999-01-01'; Seen = '' })
    Assert-True 'an unaired episode is not offered to watch yet' (-not $upToDate.Out -and $upToDate.Left -eq 0)

    $w.Items[1] | Add-Member -NotePropertyName Rating -NotePropertyValue ([pscustomobject]@{ Imdb = '8.0'; Rotten = '90%'; Audience = '70%'; ImdbId = 'tt3'; RottenUrl = '' })
    $showPage = Join-Path $showTmp 'page.html'
    Write-PlaylistDownloadList -Path $showPage -Shows $w -SearchUrl 'https://example.com/{query}' -Drives @([pscustomobject]@{ Letter = 'A'; Free = 60; Total = 100 }, [pscustomobject]@{ Letter = 'B'; Free = 15; Total = 100 }, [pscustomobject]@{ Letter = 'C'; Free = 1; Total = 100 })
    $showText = [IO.File]::ReadAllText($showPage)
    Assert-True 'shows are ordered by their average score' ($showText.IndexOf('id="show-3"') -gt 0 -and $showText.IndexOf('id="show-3"') -lt $showText.IndexOf('id="show-1"') -and $showText.Contains('data-score="80"'))
    Assert-True 'the page names the next episode and marks started shows' ($showText.Contains('<strong>Next: S02E01</strong><span>Four &lt;4&gt;</span>') -and $showText.Contains('data-show="started" aria-pressed="false">Already started 1<') -and ([regex]::Matches($showText, 'data-started="1"')).Count -eq 1)
    Assert-True 'Search on a started show looks for what comes next' ($showText.Contains('href="https://example.com/alpha%20s02e01"') -and $showText.Contains('>Search S02E01</a>') -and $showText.Contains('href="https://example.com/bravo"'))
    Assert-Equal 'every show from the note can be removed on the page' ([regex]::Matches($showText, 'class="cand"[^>]* data-listed="').Count) 2

    # The shows recommended to continue a short cycle.
    $cand = { param($Id, $Score, $Added, $Phase = 'finished', $Progress = $null) [pscustomobject]@{ Id = "$Id"; Title = "Show <$Id>"; Phase = $Phase; Seasons = 1; Episodes = 8; FirstYear = '2020'; Genres = 'Drama'; Poster = ''; Added = $Added; Progress = $Progress
        Rating = $(if ($Score) { [pscustomobject]@{ Imdb = $Score; Rotten = ''; Audience = ''; ImdbId = ''; RottenUrl = '' } }) } }
    $order = { param($Items, $Needed) @(Select-PlaylistCycleShows -Items $Items -Needed $Needed | ForEach-Object { $_.Item.Id }) -join '|' }
    $pool = @((& $cand 1 '8.0' '2026-01-01'), (& $cand 2 '8.5' '2026-02-01'), (& $cand 3 '7.8' '2026-03-01'), (& $cand 4 '' '2026-03-01'), (& $cand 5 '7.9' ''))
    Assert-Equal 'only as many shows as the cycle needs are recommended' (& $order $pool 2) '2|3'
    Assert-Equal 'a newer entry beats a slightly better score, and unscored shows come last' (& $order $pool 9) '2|3|1|5|4'
    Assert-Equal 'without dates the scores alone decide' (& $order @((& $cand 1 '8.0' ''), (& $cand 2 '8.5' ''), (& $cand 3 '7.8' '')) 9) '2|1|3'
    Assert-Equal 'a complete cycle gets no recommendation' (& $order $pool 0) ''
    $kinds = @((& $cand 1 '9.0' ''), (& $cand 2 '8.9' ''), (& $cand 3 '7.0' ''), (& $cand 4 '6.0' ''))
    foreach ($n in 0..3) { $kinds[$n] | Add-Member Kind @('Animation', 'Animation', 'Comedy', 'Animation')[$n] }
    Assert-Equal 'two shows of the same type are not recommended together' (& $order $kinds 2) '1|3'
    Assert-Equal 'a type repeats only when no other is left' (& $order $kinds 4) '1|3|2|4'
    Assert-Equal 'animation counts as the type wherever TMDb lists it' ((Get-PlaylistShowKind @('Action & Adventure', 'Drama', 'Animation')) + '|' + (Get-PlaylistShowKind @('Drama', 'Crime')) + '|' + (Get-PlaylistShowKind @())) 'Animation|Crime|'
    $seen = [pscustomobject]@{ Next = $null; Out = $false; Left = 0 }; $waits = [pscustomobject]@{ Next = [pscustomobject]@{ S = 2; E = 1 }; Out = $false; Left = 0 }; $ready = [pscustomobject]@{ Next = [pscustomobject]@{ S = 1; E = 5 }; Out = $true; Left = 4 }
    Assert-Equal 'shows with nothing to watch now cannot fill a place' (& $order @((& $cand 1 '9.9' '' 'soon'), (& $cand 2 '9.8' '' 'finished' $seen), (& $cand 3 '9.7' '' 'coming' $waits), (& $cand 4 '6.0' '' 'open' $ready)) 9) '4'
    $cyclePage = {
        param($Items, $Needed)
        Write-PlaylistDownloadList -Path $showPage -Shows ([pscustomobject]@{ Items = $Items; Owned = @(); Unmatched = @() }) -Cycle ([pscustomobject]@{ Number = 8; Filled = 25 - $Needed; Size = 25; Needed = $Needed })
        [IO.File]::ReadAllText($showPage)
    }
    foreach ($item in $pool) { foreach ($name in 'Original', 'LastAir', 'Network', 'Say', 'Change', 'ChangedAt', 'Note', 'Overview', 'Trailer') { $item | Add-Member $name '' }; $item | Add-Member Minutes 60; $item | Add-Member Shared $false; $item | Add-Member News @() }
    $cycleText = & $cyclePage $pool 2
    Assert-True 'the page says how many shows continue the cycle, before the shows to consider' ($cycleText.Contains('Add 2 shows to continue cycle 8') -and $cycleText.Contains('23 of 25 shows are in it') -and $cycleText.IndexOf('id="cycle"') -lt $cycleText.IndexOf('id="shows"'))
    Assert-True 'each recommendation links to its card and shows its date' (([regex]::Matches($cycleText, 'class="to-show"')).Count -eq 2 -and $cycleText.Contains('href="#show-2"') -and $cycleText.Contains('On your list since 1 Feb 2026') -and $cycleText.Contains('Show &lt;2&gt;'))
    Assert-True 'a list too short for the cycle is stated' ((& $cyclePage @($pool[0]) 2).Contains('no other show ready to watch for 1 of these places') -and (& $cyclePage @() 2).Contains('no show ready to watch for 2 of these places'))
    Assert-False 'the section is gone once the cycle is complete' (& $cyclePage $pool 0).Contains('id="cycle"')

    $addedPath = Join-Path $showTmp 'series-added.json'
    [IO.File]::WriteAllText($addedPath, '[{"Text": "Alpha", "Added": "2026-05-04"}]')
    $dated = Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows $library -AddedPath $addedPath
    Assert-Equal 'the day a show was added to the note reaches the page' (@($dated.Items.Added) -join '|') '2026-05-04|'
    [IO.File]::WriteAllText($addedPath, '{broken')
    Assert-Equal 'a damaged dates file costs only the dates' (Get-PlaylistWantedShows -ListPath $showList -StatePath $showState -Shows $library -AddedPath $addedPath).Items.Count 2
    $pick = Get-PlaylistWantedShows -ListPath "$showList.none" -StatePath "$showState.picks" -Picks @([pscustomobject]@{ Text = 'Alpha'; TmdbId = '1' })
    Assert-False 'a pick of the daily review is not in the note' $pick.Items[0].Listed
    Assert-True 'show texts are escaped' ($showText.Contains('A &lt;b&gt;plot&lt;/b&gt;') -and -not $showText.Contains('<b>plot'))
    Assert-True 'storage comes before everything else on the page' ($showText.IndexOf('class="drives"') -gt 0 -and $showText.IndexOf('class="drives"') -lt $showText.IndexOf('<h1>'))
    Assert-Equal 'drive bars are colored by how full they are' (@([regex]::Matches($showText, '<li data-level="(\w+)"') | ForEach-Object { $_.Groups[1].Value }) -join '|') 'room|filling|full'
}
finally {
    ${function:Get-PlaylistMetadata} = $realMetadata; ${function:Invoke-PlaylistNewsSearch} = $realNews; ${function:Invoke-PlaylistPlexAccount} = $realAccount
    Remove-Item -LiteralPath $showTmp -Recurse -Force
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('playlist-test-' + [guid]::NewGuid().ToString('N'))
try {
    $path = Join-Path $tmp 'state.json'
    Write-PlaylistJson $path ([pscustomobject]@{ Count = 1 })
    Write-PlaylistJson $path ([pscustomobject]@{ Count = 2 })
    Assert-Equal 'atomic state replace saves current intent' ([IO.File]::ReadAllText($path)|ConvertFrom-Json).Count 2
    Assert-Equal 'atomic state replace keeps previous intent as backup' ([IO.File]::ReadAllText((Join-Path $tmp 'backup\playlist-state.json'))|ConvertFrom-Json).Count 1
    Assert-Equal 'recovery copies of the real data go to the project backup folder' (Get-PlaylistBackupPath 'C:\x\playlist-data' 'a.json') 'C:\x\backup\a.json'
    1..2 | ForEach-Object { Write-PlaylistJson (Join-Path $tmp 'other.json') ([pscustomobject]@{ Count = $_ }) }
    Assert-Equal 'other files are replaced without leaving a copy' @(Get-ChildItem $tmp -Recurse -File).Count 3
    $busyPath = Join-Path $tmp 'other.json'
    $holder = [PowerShell]::Create().AddScript('param($p) $f = [IO.File]::Open($p, "Open", "Read", "Read"); Start-Sleep -Milliseconds 700; $f.Dispose()').AddArgument($busyPath)
    $held = $holder.BeginInvoke(); Start-Sleep -Milliseconds 300
    Write-PlaylistJson $busyPath ([pscustomobject]@{ Count = 9 })
    [void]$holder.EndInvoke($held); $holder.Dispose()
    Assert-Equal 'a file someone is reading is replaced as soon as it is free' ([IO.File]::ReadAllText($busyPath) | ConvertFrom-Json).Count 9
    Assert-Equal 'state writer leaves no temporary files' @(Get-ChildItem $tmp -Filter '*.tmp').Count 0
}
finally { if(Test-Path $tmp){ Remove-Item -LiteralPath $tmp -Recurse -Force } }

# Durable missing-media handling: identity rebind, deferral, ledger, restoration.
$rebindOld = Media 'rebind-old' 'episode' 3 'rebind-show'
$rebindNew = Media 'rebind-new' 'episode' 3 'rebind-show'; $rebindNew.Ids = @($rebindOld.Ids); $rebindNew.Key = '4536'
Assert-Equal 'stable identity finds a re-keyed item even when ratingKey changed' @(Get-PlaylistMediaMatches -Wanted $rebindOld -Library @($rebindNew)).Count 1
Assert-Equal 'identity matches expose the current ratingKey' @(Get-PlaylistMediaMatches -Wanted $rebindOld -Library @($rebindNew))[0].Key '4536'
$deferItem = Media 'defer-item' 'episode' 4 'defer-show'; $deferItem.Title = 'VisionQuest'
$deferEntry = New-PlaylistMissingEntry -Item $deferItem -Position 41
Assert-Equal 'deferred item retains its identity' $deferEntry.Identity 'defer-item'
Assert-Equal 'deferred item retains its saved zero-based slot' $deferEntry.Position 41
Assert-True 'deferred item records when it was first seen' ([bool]$deferEntry.FirstSeen)
$insertBase = @((Media 'insert-a'),(Media 'insert-b'),(Media 'insert-c'))
Assert-Equal 'queue insert places an item at the start' ((Insert-PlaylistQueueItem -Queue $insertBase -Position 0 -Item (Media 'insert-first')).Identity -join ',') 'insert-first,insert-a,insert-b,insert-c'
Assert-Equal 'queue insert places an item in the middle' ((Insert-PlaylistQueueItem -Queue $insertBase -Position 2 -Item (Media 'insert-mid')).Identity -join ',') 'insert-a,insert-b,insert-mid,insert-c'
Assert-Equal 'queue insert appends beyond the tail' ((Insert-PlaylistQueueItem -Queue $insertBase -Position 9 -Item (Media 'insert-last')).Identity -join ',') 'insert-a,insert-b,insert-c,insert-last'

# --- Temporary absence (2026-12-26): a move makes Plex drop files for a while. ---
Assert-Equal 'a movie Plex lost is not a manual removal' @(Get-PlaylistManualMovieRemovals -Queue $slotQueue -Current $slotCurrent -Library $slotCurrent).Count 0
$rekeyed = Media 'slot-missing-a'; $rekeyed.Key = 'new-key'
Assert-Equal 'a movie Plex added again under a new key is not a manual removal' @(Get-PlaylistManualMovieRemovals -Queue $slotQueue -Current $slotCurrent -Library (@($slotCurrent) + @($rekeyed))).Count 0

$awayTmp = Join-Path ([IO.Path]::GetTempPath()) ('absence-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($awayTmp)
try {
    $now = [datetime]::new(2026, 12, 26, 18, 0, 0)
    function AwayMedia([string]$Id, [string]$Type, [int]$Episode, [string]$File) {
        $x = Media "plex://$Id" $Type $Episode $(if ($Type -eq 'episode') { 'away-show' } else { '' })
        $x.Paths = @((Join-Path $awayTmp $File)); $x | Add-Member SectionId '2' -PassThru
    }
    $awayShow = Media 'away-show' 'show'; $awayShow.Identity = 'plex://show/away'
    $e1 = AwayMedia 'e1' 'episode' 1 'e1.mkv'; $e2 = AwayMedia 'e2' 'episode' 2 'e2.mkv'; $film = AwayMedia 'film' 'movie' 0 'film.mkv'
    $seenAll = Update-PlaylistLibrarySeen -Seen @{} -Library @($e1, $e2, $film) -Shows @($awayShow) -Now $now
    $seenLess = Update-PlaylistLibrarySeen -Seen $seenAll -Library @($e1) -Shows @() -Now $now
    $later = { param($Hours, $Extra = @{}) $a = @{ Seen = $seenLess; QueuedIds = @('plex://film'); ShowIds = @('plex://show/away'); Now = $now.AddHours($Hours) }; foreach ($k in $Extra.Keys) { $a[$k] = $Extra[$k] }; Get-PlaylistAbsences @a }
    Assert-Equal 'a queued movie and an episode of an active show are waited for' (@((& $later 1).Hold.Entry.Identity | Sort-Object) -join ',') 'plex://e2,plex://film'
    Assert-Equal 'nothing is given up during the wait' @((& $later 47).Gone).Count 0
    Assert-Equal 'after two days without the file it counts as deleted' "$(@((& $later 49).Hold).Count)/$(@((& $later 49).Gone).Count)" '0/2'
    Assert-Equal 'a file known to have been moved is waited for longer' (@((& $later 49 @{ MovedFiles = @{ 'film.mkv' = 'X:\film.mkv' } }).Hold.Entry.Identity) -join ',') 'plex://film'
    [IO.File]::WriteAllText((Join-Path $awayTmp 'e2.mkv'), 'x')
    Assert-Equal 'a file that is still on disk is waited for longer' (@((& $later 49).Hold.Entry.Identity) -join ',') 'plex://e2'
    Assert-Equal 'media the playlist does not use never stops it' @((& $later 1 @{ QueuedIds = @(); ShowIds = @() }).Hold).Count 0
    Assert-Equal 'a retired item is not waited for' (@((& $later 1 @{ RetiredIds = @('plex://film') }).Hold.Entry.Identity) -join ',') 'plex://e2'
    $offline = [char[]](90..68) | Where-Object { -not [IO.DriveInfo]::new("$_").IsReady } | Select-Object -First 1
    $seenLess['plex://film'].Paths = @("${offline}:\film.mkv")
    Assert-True 'an unplugged drive never turns into a deletion' ('plex://film' -in @((& $later 5000).Hold.Entry.Identity))
    $seenAgain = Update-PlaylistLibrarySeen -Seen $seenLess -Library @($e1) -Shows @() -Now $now.AddHours(9)
    Assert-Equal 'the wait counts from the first absence' $seenAgain['plex://e2'].AbsentSince $now.ToString('o')
    $back = Update-PlaylistLibrarySeen -Seen $seenAgain -Library @($e1, $e2, $film) -Shows @($awayShow) -Now $now
    Assert-Equal 'returning ends the wait' @($back.Values | Where-Object AbsentSince).Count 0
    $again = AwayMedia 'other' 'episode' 2 'e2.mkv'
    Assert-False 'a file Plex matched again under another identity is not away' (Update-PlaylistLibrarySeen -Seen $seenAll -Library @($e1, $again, $film) -Shows @($awayShow) -Now $now).ContainsKey('plex://e2')
    $moveLine = { param($At, $File) ([ordered]@{ at = $At.ToString('o'); event = 'moved'; dest = (Join-Path $awayTmp $File) } | ConvertTo-Json -Compress) }
    $real = Get-Date
    [IO.File]::WriteAllLines((Join-Path $awayTmp 'moves-20261226.jsonl'), [string[]]@((& $moveLine $real 'e2.mkv'), (& $moveLine $real 'nowhere.mkv'), (& $moveLine $real.AddDays(-3) 'old.mkv')))
    [IO.File]::WriteAllText((Join-Path $awayTmp 'old.mkv'), 'x')
    Assert-Equal 'a fresh move Plex does not list asks for a library update' (@(Get-PlaylistUnlistedMoves -LogDirectory $awayTmp -Library @($e1) -Now $real | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ',') 'e2.mkv'
    Assert-Equal 'a listed move asks for nothing' @(Get-PlaylistUnlistedMoves -LogDirectory $awayTmp -Library @($e1, $e2) -Now $real).Count 0
}
finally { Remove-Item -LiteralPath $awayTmp -Recurse -Force }
# Slots come back by their neighbours: r1 is watched meanwhile, and r3 and r4 are both away.
$slots = @(1..6 | ForEach-Object { Media "r$_" })
$away3 = New-PlaylistMissingEntry -Item $slots[2] -Position 2 -Queue $slots; $away4 = New-PlaylistMissingEntry -Item $slots[3] -Position 3 -Queue $slots
$slotNow = @($slots[1], $slots[4], $slots[5])
foreach ($entry in $away3, $away4) { $slotNow = @(Insert-PlaylistQueueItem -Queue $slotNow -Position (Get-PlaylistRestoreIndex -Queue $slotNow -Entry $entry) -Item $entry) }
Assert-Equal 'returning items get their exact slots back' ($slotNow.Identity -join ',') 'r2,r3,r4,r5,r6'
Assert-Equal 'an entry saved without neighbours uses its position' (Get-PlaylistRestoreIndex -Queue $slots -Entry ([pscustomobject]@{ Position = 4 })) 4
Assert-True 'the manager waits for Plex before reading anything from it' ($managerSource.IndexOf('$librarySettled = Wait-PlaylistScan') -gt 0 -and $managerSource.IndexOf('$librarySettled = Wait-PlaylistScan') -lt $managerSource.IndexOf('$library = @(Read-ManagedLibrary)'))
Assert-Equal 'planning, backfill, order repair and the saved order all respect the wait' ([regex]::Matches($managerSource, '-not \$unresolved\.Count -and -not \$hold\)|\$unresolved\.Count -or \$hold\)').Count) 4
Assert-True 'the library is never updated while one of its drives is unplugged' ($managerSource.Contains('The Plex library was not updated: drive'))

$ledgerTmp = Join-Path ([IO.Path]::GetTempPath()) ('missing-ledger-test-' + [guid]::NewGuid().ToString('N') + '.md')
try {
    [IO.File]::WriteAllText($ledgerTmp, "# Library: episodes missing locally`n`n- **Last updated:** 2026-11-17 06:50 -03:00`n- **Source of truth:** keep me too.`n`nProse that must survive, including from jury duty.`n")
    Update-PlaylistMissingLedger -Path $ledgerTmp -Missing @($deferEntry) -History @() | Out-Null
    $ledgerText = [IO.File]::ReadAllText($ledgerTmp)
    Assert-True 'ledger preserves unrelated prose' ($ledgerText -match 'Prose that must survive, including from jury duty.')
    Assert-True 'ledger preserves neighbouring metadata lines' ($ledgerText -match '(?m)^- \*\*Source of truth:\*\* keep me too\.$')
    $updatedLine = [regex]::Match($ledgerText, '(?m)^- \*\*Last updated:\*\*[^\r\n]*$').Value
    Assert-True 'ledger rewrites a stale Last updated header with a fresh timestamp' ($updatedLine -match '20\d\d-\d\d-\d\d \d\d:\d\d [+-]\d\d:\d\d' -and $updatedLine -notmatch '2026-11-17')
    Assert-True 'ledger lists a deferred episode with its show' ($ledgerText -match '\| defer-show \| S01E04 VisionQuest \|')
    Assert-True 'ledger records the saved one-based slot' ($ledgerText -match '\| #42 \|')
    $resolvedEntry = [pscustomobject]@{ Identity=$deferEntry.Identity; Show=$deferEntry.Show; Title=$deferEntry.Title
        Season=$deferEntry.Season; Episode=$deferEntry.Episode; Type=$deferEntry.Type
        FirstSeen=$deferEntry.FirstSeen; ResolvedAt=(Get-Date).ToString('o'); How='Plex library item reappeared after refresh' }
    Update-PlaylistMissingLedger -Path $ledgerTmp -Missing @() -History @($resolvedEntry) | Out-Null
    $resolvedText = [IO.File]::ReadAllText($ledgerTmp)
    Assert-True 'resolved ledger rows move to history instead of disappearing' ($resolvedText -match '### Auto-tracked resolved media')
    Assert-True 'resolved row keeps the reappearance explanation' ($resolvedText -match 'Plex library item reappeared after refresh')
    Assert-Equal 'ledger never duplicates its managed block' ([regex]::Matches($resolvedText, '<!-- playlist-manager:missing:start -->').Count) 1
    Update-PlaylistMissingLedger -Path $ledgerTmp -Missing @() -History @($resolvedEntry) | Out-Null
    Assert-Equal 'ledger updates are idempotent' ([regex]::Matches([IO.File]::ReadAllText($ledgerTmp), '<!-- playlist-manager:missing:start -->').Count) 1
}
finally { if (Test-Path -LiteralPath $ledgerTmp) { Remove-Item -LiteralPath $ledgerTmp -Force } }

$downloadTmp = Join-Path ([IO.Path]::GetTempPath()) ('download-list-test-' + [guid]::NewGuid().ToString('N') + '.md')
try {
    $dlItems = @(
        [pscustomobject]@{ Show='Zeta Show'; Season=2; Episode=10; AirDate='2026-11-17' },
        [pscustomobject]@{ Show='Alpha Show'; Season=1; Episode=4; AirDate='' },
        [pscustomobject]@{ Show='Zeta Show'; Season=2; Episode=11; AirDate='2026-11-18' }
    )
    Write-PlaylistDownloadList -Path $downloadTmp -DownloadItems $dlItems
    $dlText = [IO.File]::ReadAllText($downloadTmp)
    Assert-True 'download list is an HTML page listing each episode' ($dlText.StartsWith('<!DOCTYPE html>') -and $dlText -match '<h2>Alpha Show</h2><ul>\s*<li><div><b>S01E04</b>')
    Assert-True 'download page carries its own tab icon' ($dlText -match '<link rel="icon" type="image/svg\+xml" href="data:image/svg\+xml,%3Csvg[^"<>#]+">')
    Assert-True 'download list includes the air date when known' ($dlText -match 'aired 2026-11-17<')
    Assert-True 'download list sorts by show then episode' ($dlText.IndexOf('Alpha Show') -lt $dlText.IndexOf('Zeta Show') -and $dlText.IndexOf('S02E10') -lt $dlText.IndexOf('S02E11'))
    Assert-True 'download list counts episodes and shows' ($dlText -match '3 episodes across 2 shows')
    $searchTemplate = 'https://example.com/?q={query}&x=a%20b'
    Write-PlaylistDownloadList -Path $downloadTmp -DownloadItems $dlItems -SearchUrl $searchTemplate
    Assert-True 'download list links each episode to its search' ([IO.File]::ReadAllText($downloadTmp).Contains('<a href="https://example.com/?q=alpha%20show%20s01e04&amp;x=a%20b" target="_blank"'))
    Assert-False 'a short episode list is not split into seasons' ([IO.File]::ReadAllText($downloadTmp).Contains('<div class="seasons">'))
    $manyItems = @(foreach ($s in 10, 9) { foreach ($e in 1..5) { [pscustomobject]@{ Show='Long Show'; Season=$s; Episode=$e; AirDate='2020-01-01' } } })
    Write-PlaylistDownloadList -Path $downloadTmp -DownloadItems $manyItems -SearchUrl $searchTemplate
    $manyText = [IO.File]::ReadAllText($downloadTmp)
    Assert-Equal 'a long episode list folds into seasons in order' (@([regex]::Matches($manyText, '<details name="Long Show" data-season="(\d+)">') | ForEach-Object { $_.Groups[1].Value }) -join ',') '9,10'
    Assert-True 'a folded season offers its own search and still lists each episode' ($manyText.Contains('?q=long%20show%20s09&amp;') -and $manyText.Contains('?q=long%20show%20s10e05&amp;') -and $manyText.Contains('10 episodes in 2 seasons'))
    Write-PlaylistDownloadList -Path $downloadTmp -DownloadItems @([pscustomobject]@{ Show='A & <b>B</b>'; Season=1; Episode=1; AirDate='' }) -SearchUrl 'javascript:{query}'
    $unsafeText = [IO.File]::ReadAllText($downloadTmp)
    Assert-True 'download page escapes titles and only links to web addresses' ($unsafeText.Contains('<h2>A &amp; &lt;b&gt;B&lt;/b&gt;</h2>') -and -not $unsafeText.Contains('javascript:'))
    Assert-Equal 'search link drops punctuation' (Get-PlaylistSearchUrl $searchTemplate "Penn & Teller: Widow's (US)" 11 6) 'https://example.com/?q=penn%20teller%20widows%20us%20s11e06&x=a%20b'
    Assert-Equal 'search link drops accents' (Get-PlaylistSearchUrl $searchTemplate ('Ver' + [char]0xF4 + 'nica') 3 4) 'https://example.com/?q=veronica%20s03e04&x=a%20b'
    Assert-Equal 'no search link without a configured address' (Get-PlaylistSearchUrl '' 'Show' 1 1) ''
    Write-PlaylistDownloadList -Path $downloadTmp -DownloadItems @()
    Assert-True 'empty download list says nothing to download' ([IO.File]::ReadAllText($downloadTmp) -match 'Nothing to download\.' -and [IO.File]::ReadAllText($downloadTmp) -notmatch '<li>')
}
finally { if (Test-Path -LiteralPath $downloadTmp) { Remove-Item -LiteralPath $downloadTmp -Force } }

# --- Wanted movies (playlist-data/filmes.txt) ---
$parsedLine = ConvertFrom-PlaylistWantedLine 'First Name / Second Name (2023)'
Assert-Equal 'wanted line reads alternative names and the year' "$($parsedLine.Names -join '|')|$($parsedLine.Year)" 'First Name|Second Name|2023'
Assert-Equal 'a title that is only a year stays a title' (ConvertFrom-PlaylistWantedLine '1917').Names[0] '1917'
$wantedTmp = Join-Path ([IO.Path]::GetTempPath()) ('wanted-movies-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($wantedTmp)
& {
    # Child scope: the fake TMDb answers only these checks.
    function Get-PlaylistMetadata {
        param([string]$Path)
        if ($Path -like 'search/*') {
            $all = @(
                [pscustomobject]@{ id=1; title='Remake'; original_title='Remake'; release_date='1990-01-01' }
                [pscustomobject]@{ id=2; title='Remake'; original_title='Remake'; release_date='2020-05-05' }
                [pscustomobject]@{ id=3; title='Owned'; original_title='Owned'; release_date='2001-01-01' }
                [pscustomobject]@{ id=4; title='Seen'; original_title='Seen'; release_date='2002-01-01' }
                [pscustomobject]@{ id=5; title='Future'; original_title='Future'; release_date='2999-01-01' }
                [pscustomobject]@{ id=6; title='Just Moved'; original_title='Just Moved'; release_date='2003-01-01' }
            )
            $query = [uri]::UnescapeDataString([regex]::Match($Path, 'query=([^&]+)').Groups[1].Value)
            return [pscustomobject]@{ results = @($all | Where-Object { $_.title -ieq $query }) }
        }
        $dates = @{ '1'='1990-01-01'; '2'='2020-05-05'; '3'='2001-01-01'; '4'='2002-01-01'; '5'='2999-01-01'; '6'='2003-01-01' }
        $names = @{ '1'='Remake'; '2'='Remake'; '3'='Owned'; '4'='Seen'; '5'='Future'; '6'='Just Moved' }
        $id = $Path -replace '^movie/', ''
        return [pscustomobject]@{ title=$names[$id]; release_date=$dates[$id] }
    }
    $listPath = Join-Path $wantedTmp 'filmes.txt'; $matchPath = Join-Path $wantedTmp 'filmes-tmdb.json'
    [IO.File]::WriteAllLines($listPath, [string[]]@('Remake 2020', 'remake (2020)', 'Remake', 'Owned', 'Seen', 'Future', 'Just Moved', ''))
    $owned = @(
        [pscustomobject]@{ Type='movie'; Ids=@('tmdb://3'); Watched=$false; Paths=@('F:\Movies\Owned.mkv') }
        [pscustomobject]@{ Type='movie'; Ids=@('tmdb://6'); Watched=$false; Paths=@('F:\Movies\Just.Moved.mkv') }
        [pscustomobject]@{ Type='episode'; Ids=@('tmdb://2'); Watched=$true; Paths=@() }
    )
    $first = Get-PlaylistWantedMovies -ListPath $listPath -MatchPath $matchPath -Library $owned -WatchedIds @('tmdb://4')
    Assert-Equal 'wanted movies list every film that is not owned or watched, once each' (@($first.Missing | ForEach-Object Query) -join '|') 'Remake 2020|Remake|Future 2999'
    Assert-Equal 'a title shared by two films is left unmatched, not guessed' (@($first.Missing | Where-Object { -not $_.Matched }).Count) 1
    Assert-Equal 'an unreleased wanted movie stays listed and is marked' (@($first.Missing | Where-Object { $_.Matched -and -not $_.Released } | ForEach-Object Title) -join '|') 'Future'
    $second = Get-PlaylistWantedMovies -ListPath $listPath -MatchPath $matchPath
    Assert-Equal 'a watched film stays off the list and a lost unwatched one returns' (@($second.Missing | ForEach-Object Title) -join '|') 'Remake|Remake|Owned|Future|Just Moved'
    $third = Get-PlaylistWantedMovies -ListPath $listPath -MatchPath $matchPath -MovedFiles @{ 'Just.Moved.mkv' = 'D:\Movies\Just.Moved.mkv' }
    Assert-False 'a film the balancer just moved is not listed as missing' ('Just Moved' -in @($third.Missing | ForEach-Object Title))
    $pagePath = Join-Path $wantedTmp 'page.html'
    Write-PlaylistDownloadList -Path $pagePath -Movies $first -SearchUrl 'https://example.com/?q={query}'
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-True 'download page links movies by title and year' ($page.Contains('id="round">Round 1</h2>') -and $page.Contains('https://example.com/?q=remake%202020"') -and $page.Contains('not matched on TMDb'))
    $names = @('Zulu', 'Mike', 'Alpha', 'Yankee', 'Bravo', 'X-ray', 'Charlie')
    $mk = { param($List) [pscustomobject]@{ Unreleased=0; Missing=@($List | ForEach-Object { [pscustomobject]@{ Title=$_; ReleaseDate='2001-01-01'; Query=$_; Matched=($_ -ne 'Mike'); Id="tmdb://$_"; Poster='/ok.jpg' } }) } }
    $own = { param($List) @($List | ForEach-Object { [pscustomobject]@{ Type='movie'; Ids=@("tmdb://$_") } }) }
    $roundPath = Join-Path $wantedTmp 'round.json'
    $round = Update-PlaylistMovieRound -Movies (& $mk $names) -StatePath $roundPath
    Write-PlaylistDownloadList -Path $pagePath -Movies (& $mk $names) -Round $round
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-Equal 'download page keeps movies in the order of the note' (@([regex]::Matches($page, 'class="title">(.*?)<') | ForEach-Object { $_.Groups[1].Value }) -join '|') ($names -join '|')
    Assert-True 'the first five are the current round, the rest come later' ($page.IndexOf('Bravo</h3>') -gt 0 -and $page.IndexOf('Round 2') -lt $page.IndexOf('>X-ray</span>'))
    $round = Update-PlaylistMovieRound -Movies (& $mk @('Zulu', 'Alpha', 'Yankee', 'Bravo', 'X-ray')) -StatePath $roundPath -Library (& $own @('Mike', 'Charlie'))
    Assert-Equal 'any wanted movie that reaches Plex fills a slot of the round' "$($round.Number):$(@($round.Landed.Title | Sort-Object) -join '|')" '1:Charlie|Mike'
    $round = Update-PlaylistMovieRound -Movies (& $mk @('Alpha', 'Bravo', 'X-ray')) -StatePath $roundPath -Library (& $own @('Mike', 'Charlie', 'Zulu'))
    Assert-Equal 'a movie only removed from the note does not count as downloaded' $round.Landed.Count 3
    $round = Update-PlaylistMovieRound -Movies (& $mk @()) -StatePath $roundPath -Library (& $own @('Alpha', 'Bravo', 'X-ray'))
    Assert-Equal 'five downloads finish the round and the extra one starts the next' "$($round.Number):$($round.Landed.Count)" '2:1'
    $soon = & $mk $names; $soon.Missing[0] | Add-Member Released $false; $soon.Missing[0].ReleaseDate = '2999-01-01'
    Write-PlaylistDownloadList -Path $pagePath -Movies $soon -SearchUrl 'https://example.com/?q={query}'
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-True 'an unreleased movie waits outside the current round, dated and without a search' ($page.IndexOf('X-ray</h3>') -gt 0 -and $page -match '>Zulu</span><span class="facts">out 2999-01-01</span></div><span class="soon">')
    Write-PlaylistDownloadList -Path $pagePath -Movies (& $mk @('Zulu')) -Drives @([pscustomobject]@{ Letter='K'; Free=50GB; Total=2TB })
    Assert-True 'the page shows free space on each drive' ([IO.File]::ReadAllText($pagePath) -match '<li data-level="full" title="98% used"><span><b class="drive" data-drive="K">K:</b> <strong>50 GB</strong> free')
    $lightOf = {
        param([double[]]$FreeGB, $LightRound)
        Write-PlaylistDownloadList -Path $pagePath -Movies (& $mk @('Zulu')) -Round $LightRound -Drives @($FreeGB | ForEach-Object { [pscustomobject]@{ Letter='K'; Free=$_ * 1GB; Total=2TB } })
        [regex]::Match([IO.File]::ReadAllText($pagePath), 'class="light" data-light="(\w+)"').Groups[1].Value
    }
    Assert-Equal 'the light is green when all drives together reach 250 GB' (& $lightOf @(100, 150) $null) 'go'
    Assert-Equal 'the light is red below 250 GB' (& $lightOf @(100, 149) $null) 'stop'
    Assert-True 'a red light says how much space is missing' ([IO.File]::ReadAllText($pagePath).Contains('free up 1 GB first'))
    Assert-Equal 'a started round is amber, not red' (& $lightOf @(100) ([pscustomobject]@{ Number=1; Size=5; Landed=@([pscustomobject]@{ Id='x'; Title='X'; Poster='' }) })) 'busy'
    Write-PlaylistDownloadList -Path $pagePath -DownloadItems @([pscustomobject]@{ Show='S'; Season=1; Episode=1; AirDate='' }) -Drives @([pscustomobject]@{ Letter='K'; Free=1GB; Total=2TB })
    Assert-False 'episodes alone show no light' ([IO.File]::ReadAllText($pagePath).Contains('class="light"'))
    Write-PlaylistDownloadList -Path $pagePath -Movies (& $mk @('Zulu')) -DownloadItems @([pscustomobject]@{ Show='Some Show'; Season=1; Episode=1; AirDate='' }) -Drives @([pscustomobject]@{ Letter='K'; Free=1GB; Total=2TB })
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-True 'the light comes first, then the movie round, then episodes' ($page.IndexOf('class="light"') -gt 0 -and $page.IndexOf('class="light"') -lt $page.IndexOf('class="round"') -and $page.IndexOf('class="round"') -lt $page.IndexOf('Some Show</h2>'))
    Write-PlaylistDownloadList -Path $pagePath -Movies (& $mk @('Zulu', 'Mike')) -SyncedChange '2026-01-01T10:00:00.000Z'
    Assert-True 'the page knows how many slots the round has left to fill' ([IO.File]::ReadAllText($pagePath).Contains('data-open="5" data-size="5"'))
    Assert-True 'the page knows which of its changes were synced' ([IO.File]::ReadAllText($pagePath).Contains('data-synced="2026-01-01T10:00:00.000Z"'))
    $script:omdbCalls = @()
    function Invoke-PlaylistOmdb {
        param([string]$Query, [string]$ApiKey)
        $script:omdbCalls += $Query
        if ($Query -match 'tt9') { throw 'OMDb request failed' }
        if ($Query -match 'Episode') { return [pscustomobject]@{ imdbRating='8.1'; imdbID='tt22'; Ratings=@() } }
        return [pscustomobject]@{ imdbRating='7.4'; tomatoURL=$(if ($Query -match 'tt1&') { 'https://www.rottentomatoes.com/m/zulu/' } else { 'http://www.rottentomatoes.com/m/old/' }); Ratings=@([pscustomobject]@{ Source='Rotten Tomatoes'; Value='91%' }) }
    }
    function Invoke-PlaylistPlexScores {
        param([string]$ImdbId, [switch]$Show)
        if ($Show) { return [xml]'<MediaContainer><Directory guid="plex://show/1" rating="7.9" ratingImage="imdb://image.rating" audienceRating="8.8" audienceRatingImage="rottentomatoes://image.rating.upright"/></MediaContainer>' }
        return [xml]'<MediaContainer><Video guid="plex://movie/1" rating="5.9" ratingImage="rottentomatoes://image.rating.rotten" audienceRating="8.2" audienceRatingImage="rottentomatoes://image.rating.upright"/></MediaContainer>'
    }
    $rated = & $mk @('Zulu', 'Mike'); $rated.Missing[0] | Add-Member ImdbId 'tt1'
    $ratedEpisode = [pscustomobject]@{ Show='Some Show'; Season=1; Episode=2; AirDate='2001-01-01'; ShowImdbId='tt2' }
    $ratingPath = Join-Path $wantedTmp 'ratings.json'
    [void](Add-PlaylistRatings -Movies $rated.Missing -Episodes @($ratedEpisode) -CachePath $ratingPath -ApiKey 'k')
    Write-PlaylistDownloadList -Path $pagePath -Movies $rated -DownloadItems @($ratedEpisode)
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-True 'movies show IMDb, critics and public scores' ($page -match 'Zulu</h3>.*?IMDb</i>7\.4<.*?critics-rotten\.svg" alt="critics">59%<.*?audience-fresh\.svg" alt="public">82%<')
    Assert-True 'a score Plex took from another site is not shown as Rotten Tomatoes' ($page -match 'Some Show</h2>.*?critics-fresh\.svg" alt="critics">91%<.*?audience-fresh\.svg" alt="public">88%<')
    Assert-True 'episodes show their own score next to the show score' ($page -match 'Some Show</h2><span class="scores">.*?7\.4' -and $page -match 'S01E02</b>.*?IMDb</i>8\.1<')
    Assert-True 'scores link to the exact IMDb and Rotten Tomatoes pages' ($page -match 'Zulu</h3>.*?imdb\.com/title/tt1/".*?href="https://www\.rottentomatoes\.com/m/zulu/"' -and $page -match 'S01E02</b>.*?imdb\.com/title/tt22/"')
    Assert-True 'an outdated Rotten Tomatoes address becomes a search' ($page.Contains('rottentomatoes.com/search?search=Some%20Show') -and -not $page.Contains('/m/old/'))
    $callsBefore = $script:omdbCalls.Count
    [void](Add-PlaylistRatings -Movies $rated.Missing -Episodes @($ratedEpisode) -CachePath $ratingPath -ApiKey 'k')
    Assert-Equal 'saved scores are not asked for again' $script:omdbCalls.Count $callsBefore
    $old = [IO.File]::ReadAllText($ratingPath) | ConvertFrom-Json; $old.tt1.PSObject.Properties.Remove('RottenUrl')
    Write-PlaylistJson -Path $ratingPath -Value $old
    [void](Add-PlaylistRatings -Movies $rated.Missing -CachePath $ratingPath -ApiKey 'k')
    Assert-Equal 'scores saved without links are asked for once more' $script:omdbCalls.Count ($callsBefore + 1)
    $callsBefore = $script:omdbCalls.Count
    $broken = & $mk @('A', 'B'); $broken.Missing[0] | Add-Member ImdbId 'tt91'; $broken.Missing[1] | Add-Member ImdbId 'tt92'
    # 2026-12-30: OMDb never answered for one movie, which blocked all later scores in every run.
    $script:PlaylistScoreFailures = 0; $script:PlaylistScoreStop = ''
    $failure = Add-PlaylistRatings -Movies $broken.Missing -CachePath $ratingPath -ApiKey 'k'
    Assert-True 'one failed score request does not stop the others' ($failure -match 'OMDb' -and $script:omdbCalls.Count -eq $callsBefore + 2)
    $failure = Add-PlaylistRatings -Movies $broken.Missing -CachePath $ratingPath -ApiKey 'k'
    Assert-True 'a title that failed is not asked for again in the next run' (-not $failure -and $script:omdbCalls.Count -eq $callsBefore + 2)
    $after = [IO.File]::ReadAllText($ratingPath) | ConvertFrom-Json
    Assert-Equal 'a failure keeps the saved scores' "$($after.tt1.Imdb) $($after.tt2.Imdb)" '7.4 7.4'
    $after.tt91.RetryAt = (Get-Date).AddMinutes(-1).ToString('o'); Write-PlaylistJson -Path $ratingPath -Value $after
    $script:PlaylistScoreFailures = 0
    [void](Add-PlaylistRatings -Movies $broken.Missing -CachePath $ratingPath -ApiKey 'k')
    $after = [IO.File]::ReadAllText($ratingPath) | ConvertFrom-Json
    Assert-True 'a title that fails again waits longer' ($after.tt91.Failures -eq 2 -and ([datetime]$after.tt91.RetryAt) -gt (Get-Date).AddDays(1.5))
    $callsBefore = $script:omdbCalls.Count; $script:PlaylistScoreFailures = 0
    $down = & $mk @('C', 'D', 'E', 'F'); for ($i = 0; $i -lt 4; $i++) { $down.Missing[$i] | Add-Member ImdbId "tt93$i" }
    [void](Add-PlaylistRatings -Movies $down.Missing -CachePath $ratingPath -ApiKey 'k')
    [void](Add-PlaylistRatings -Movies $down.Missing -CachePath $ratingPath -ApiKey 'k')
    Assert-Equal 'three failures in a row stop the requests of the whole run' $script:omdbCalls.Count ($callsBefore + 3)
    $script:PlaylistScoreFailures = 0; $script:PlaylistScoreStop = ''
    # Saved 10 days ago: only a title that came out recently is asked for again.
    $ageCache = @{}
    foreach ($id in 'tt51', 'tt52', 'tt53') { $ageCache[$id] = [pscustomobject]@{ Imdb=$(if ($id -eq 'tt53') { '7.0' } else { '' }); Rotten=''; Audience=''; ImdbId=$id; RottenUrl=''; At=(Get-Date).AddDays(-10).ToString('o') } }
    $callsBefore = $script:omdbCalls.Count
    [void](Get-PlaylistRating -ImdbId 'tt51' -ReleaseDate '2001-01-01' -Cache $ageCache -ApiKey 'k')
    [void](Get-PlaylistRating -ImdbId 'tt53' -Show -Cache $ageCache -ApiKey 'k')
    Assert-Equal 'an old title without a score, and a rated show without a date, wait 30 days' $script:omdbCalls.Count $callsBefore
    [void](Get-PlaylistRating -ImdbId 'tt52' -ReleaseDate (Get-Date).AddDays(-20).ToString('yyyy-MM-dd') -Cache $ageCache -ApiKey 'k')
    Assert-Equal 'a recent title is asked for again after 7 days' $script:omdbCalls.Count ($callsBefore + 1)
    $foreign = & $mk @('Pulse', 'Zulu'); $foreign.Missing[0] | Add-Member Original 'Kairo <1>'
    Write-PlaylistDownloadList -Path $pagePath -Movies $foreign
    $page = [IO.File]::ReadAllText($pagePath)
    Assert-True 'a foreign film shows its English and original names' ($page -match 'Pulse</h3><span class="original" dir="auto">Kairo &lt;1&gt;</span>' -and $page -match 'Zulu</h3><p')
    Assert-Equal 'no movie list means no movies' @((Get-PlaylistWantedMovies -ListPath (Join-Path $wantedTmp 'absent.txt') -MatchPath $matchPath).Missing).Count 0
}
Remove-Item -LiteralPath $wantedTmp -Recurse -Force

$lostTmp = Join-Path ([IO.Path]::GetTempPath()) ('destroyed-media-test-' + [guid]::NewGuid().ToString('N'))
try {
    $logDir = Join-Path $lostTmp 'logs'
    $seasonDir = Join-Path $lostTmp 'Show A\Season 1'
    [void][IO.Directory]::CreateDirectory($logDir)
    [void][IO.Directory]::CreateDirectory($seasonDir)
    $gonePath = Join-Path $seasonDir 'Show.A.S01E03.mkv'
    $keptPath = Join-Path $seasonDir 'Show.A.S01E04.mkv'
    [IO.File]::WriteAllText($keptPath, 'x')
    $logLines = @(
        ([pscustomobject]@{ event='recycle_destroyed'; from=$gonePath; name='Show.A.S01E03.mkv' } | ConvertTo-Json -Compress),
        ([pscustomobject]@{ event='recycle_destroyed'; from=$gonePath; name='Show.A.S01E03.mkv' } | ConvertTo-Json -Compress),
        ([pscustomobject]@{ event='recycle_destroyed'; from=$keptPath; name='Show.A.S01E04.mkv' } | ConvertTo-Json -Compress),
        ([pscustomobject]@{ event='moved'; from=$gonePath; name='Show.A.S01E05.mkv' } | ConvertTo-Json -Compress)
    )
    [IO.File]::WriteAllLines((Join-Path $logDir 'moves-20261118.jsonl'), $logLines)
    $detected = @(Get-PlaylistDestroyedMedia -LogDirectory $logDir -Library @())
    Assert-Equal 'destroyed-media detector finds a purge whose file is gone' $detected.Count 1
    Assert-Equal 'destroyed-media detector names the show from the path' $detected[0].Show 'Show A'
    Assert-Equal 'destroyed-media detector keeps the episode number' $detected[0].Episode 3
    $restored = [pscustomobject]@{ Type='episode'; Show='Show A'; Season=1; Episode=3; Paths=@($keptPath) }
    Assert-Equal 'destroyed-media detector skips an episode restored elsewhere' @(Get-PlaylistDestroyedMedia -LogDirectory $logDir -Library @($restored)).Count 0
}
finally { if (Test-Path -LiteralPath $lostTmp) { Remove-Item -LiteralPath $lostTmp -Recurse -Force } }

$movedTmp = Join-Path ([IO.Path]::GetTempPath()) ('relocated-media-test-' + [guid]::NewGuid().ToString('N'))
try {
    $logDir = Join-Path $movedTmp 'logs'
    $seasonDir = Join-Path $movedTmp 'Show B\Season 1'
    [void][IO.Directory]::CreateDirectory($logDir)
    [void][IO.Directory]::CreateDirectory($seasonDir)
    $newPath = Join-Path $seasonDir 'Show.B.S01E02.mkv'
    [IO.File]::WriteAllText($newPath, 'x')
    $gonePath = Join-Path $seasonDir 'Show.B.S01E03.mkv'
    $lines = @(
        ([pscustomobject]@{ event='moved'; source=$gonePath; dest=$newPath } | ConvertTo-Json -Compress),
        ([pscustomobject]@{ event='moved'; source=$gonePath; dest=$gonePath } | ConvertTo-Json -Compress)
    )
    [IO.File]::WriteAllLines((Join-Path $logDir 'moves-20261118.jsonl'), $lines)
    $relocated = @(Get-PlaylistRelocatedMedia -LogDirectory $logDir)
    Assert-Equal 'relocated-media detector finds a moved file that still exists' $relocated.Count 1
    Assert-Equal 'relocated-media detector names the show from the destination' $relocated[0].Show 'Show B'
    Assert-Equal 'relocated-media detector keeps the episode number' $relocated[0].Episode 2
    Assert-Equal 'relocated-media detector keeps the destination path' $relocated[0].Path $newPath
    $subPath = Join-Path $seasonDir 'Show.B.S01E04.srt'; [IO.File]::WriteAllText($subPath, 'x')
    [IO.File]::WriteAllText((Join-Path $logDir 'moves-20261119.jsonl'), ([pscustomobject]@{ event='moved'; source='x'; dest=$subPath } | ConvertTo-Json -Compress))
    Assert-Equal 'a moved subtitle does not count as the episode' @(Get-PlaylistRelocatedMedia -LogDirectory $logDir).Count 1
    # Plex says "The Show: B!", the folder is "Show B": learned from another episode.
    $relShow = [pscustomobject]@{ Title='The Show: B!'; Key='rel-b' }
    $relEps = @([pscustomobject]@{ ShowKey='rel-b'; Paths=@('F:\TV\Show B\Season 1\Show.B.S01E01.mkv') })
    $relMissing = @([pscustomobject]@{ Season=1; Episode=2 }, [pscustomobject]@{ Season=1; Episode=3 })
    $relSplit = Split-PlaylistRelocatedEpisodes -Show $relShow -Missing $relMissing -Relocated $relocated -Episodes $relEps
    Assert-Equal 'an episode the balancer just moved is not listed as missing' (@($relSplit.Missing | ForEach-Object Episode) -join ',') '3'
    Assert-Equal 'the moved episode is reported with its new path' $relSplit.Moved[0].Path $newPath
    $relOther = Split-PlaylistRelocatedEpisodes -Show ([pscustomobject]@{ Title='Show C'; Key='rel-c' }) -Missing $relMissing -Relocated $relocated -Episodes $relEps
    Assert-Equal 'a move of another show does not hide a missing episode' @($relOther.Missing).Count 2
}
finally { if (Test-Path -LiteralPath $movedTmp) { Remove-Item -LiteralPath $movedTmp -Recurse -Force } }

$invGood = @()
for ($cycle=1; $cycle -le 2; $cycle++) {
    $invGood += @((Media ('inv-movie-a-' + $cycle)),(Media ('inv-s1-' + $cycle) 'episode' $cycle 'inv-show-1'),(Media ('inv-s2-' + $cycle) 'episode' $cycle 'inv-show-2'),
        (Media ('inv-s3-' + $cycle) 'episode' $cycle 'inv-show-3'),(Media ('inv-s4-' + $cycle) 'episode' $cycle 'inv-show-4'),(Media ('inv-s5-' + $cycle) 'episode' $cycle 'inv-show-5'))
}
Assert-True 'invariant gate accepts ordered complete cycles' (Assert-PlaylistQueueInvariants -Queue $invGood -EpisodesPerMovie 5 -RotationSize 5)
$badInvariant = $false
try { Assert-PlaylistQueueInvariants -Queue @($invGood[0],$invGood[0]) -EpisodesPerMovie 5 -RotationSize 5 } catch { $badInvariant = $true }
Assert-True 'invariant gate rejects duplicate identities' $badInvariant
$badInvariant = $false
$inverted = @((Media 'inv-movie-x'),(Media 'inv-late' 'episode' 5 'inv-show-x'),(Media 'inv-early' 'episode' 2 'inv-show-x'))
try { Assert-PlaylistQueueInvariants -Queue $inverted -EpisodesPerMovie 5 -RotationSize 5 } catch { $badInvariant = $true }
Assert-True 'invariant gate rejects a later episode ahead of an earlier one' $badInvariant
$badInvariant = $false
$tooMany = @((Media 'inv-movie-y')) + @(1..6 | ForEach-Object { Media ("inv-ep-$_") 'episode' $_ ("inv-other-$_") })
try { Assert-PlaylistQueueInvariants -Queue $tooMany -EpisodesPerMovie 5 -RotationSize 5 } catch { $badInvariant = $true }
Assert-True 'invariant gate rejects more than five episodes before a movie' $badInvariant

$managerSource = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'playlist-manager.ps1'))
$libSource = [IO.File]::ReadAllText((Join-Path $script:TestRoot 'playlist-lib.ps1'))
Assert-True 'manager persists re-bound keys across Queue, BaseQueue and Movies' `
    ($managerSource.Contains("foreach (`$savedName in @('Queue', 'BaseQueue', 'Movies'))") -and $managerSource.Contains("re-keyed Plex item(s) by stable identity across Queue, BaseQueue and Movies"))
Assert-True 'manager defers missing media without blocking the playlist' ($managerSource -match 'Deferred missing item:' -and $managerSource -match 'deferred-missing-media')
Assert-True 'manager restores reappeared media at its saved slot' ($managerSource -match 'Insert-PlaylistQueueItem -Queue \$savedItems -Position \(Get-PlaylistRestoreIndex -Queue \$savedItems -Entry \$entry\)' -and $managerSource -match 'restored-missing-')
Assert-True 'manager records deferral, restoration and rebind counts in the result' `
    ($managerSource -match 'DeferredMissing = @\(\$deferred\).Count' -and $managerSource -match 'RestoredMissing = @\(\$restored\).Count' -and $managerSource -match 'ReboundKeys = @\(\$rebound\).Count')
Assert-True 'manager refuses duplicate identities before writing a proposal' ($managerSource -match 'Refusing to write a playlist with duplicate identities')
Assert-True 'manager checks recent balancer moves before listing an episode as missing' `
    ($managerSource.IndexOf('Split-PlaylistRelocatedEpisodes -Show', [StringComparison]::Ordinal) -gt 0 -and
     $managerSource.IndexOf('Split-PlaylistRelocatedEpisodes -Show', [StringComparison]::Ordinal) -lt $managerSource.IndexOf('$downloadItems += [pscustomobject]', [StringComparison]::Ordinal))
Assert-True 'manager does not add download items from the move logs' `
    (-not $managerSource.Contains('Get-PlaylistDestroyedMedia -LogDirectory') -and
     $managerSource.Contains('$toDownload = @(Get-PlaylistProp $st ''DownloadMissing'' @($st.Missing))'))
Assert-True 'manager excludes watched episodes from the download list' `
    ($managerSource.Contains('$watchedEpisodeIds = @()') -and
     $managerSource.Contains('$watchedEpisodeIds = @($watchedEpisodeIds | Select-Object -Unique)') -and
     $managerSource.Contains('Get-PlaylistTvStatus $show $episodes $anchor $collectionAnchor $watchedEpisodeIds'))
Assert-True 'manager builds the download list from the cursor-independent missing set' `
    ($managerSource.Contains('$toDownload = @(Get-PlaylistProp $st ''DownloadMissing'' @($st.Missing))') -and
     $managerSource.Contains('$collectionAnchor = if ($seed.Count)') -and
     $managerSource.Contains('Get-PlaylistCollectionStart -Show $show -Episodes $episodes -Watched $watchedSources') -and
     $managerSource.Contains('Get-PlaylistTvStatus $show $episodes $anchor $collectionAnchor'))
Assert-True 'manager refreshes the short download checklist on normal runs only' `
    ($managerSource.Contains('Path = $downloadPath; DownloadItems = @($downloadItems)') -and $managerSource.Contains('Write-PlaylistDownloadList @page') -and
     $managerSource.Contains('# Keep the short download checklist fresh on every normal run.'))
Assert-True 'live and example configs document both missing-media files' `
    ((Get-Content (Join-Path $script:TestRoot 'playlist.config.json') -Raw) -match '"missingMediaLedgerPath"\s*:\s*"LIBRARY-MISSING-DETAILS\.md"' -and
     (Get-Content (Join-Path $script:TestRoot 'playlist.config.json') -Raw) -match '"downloadListPath"\s*:\s*"LIBRARY-MANAGER\.html"' -and
     (Get-Content (Join-Path $script:TestRoot 'playlist.config.example.json') -Raw) -match '"missingMediaLedgerPath"\s*:\s*"LIBRARY-MISSING-DETAILS\.md"' -and
     (Get-Content (Join-Path $script:TestRoot 'playlist.config.example.json') -Raw) -match '"downloadListPath"\s*:\s*"LIBRARY-MANAGER\.html"')
# --- Playlist order repair (2026-12-22: Rick and Morty / Saturday Night Live) ---
$ordShows = @(foreach ($n in 'a','b','c','d','e','f') { [pscustomobject]@{ Identity="ord-$n"; Key="ordk-$n"; Title="Show $n"; SortTitle="Show $n" } })
function OrdQueue {
    # 'a1' = show a, episode 1; '~x' = movie x
    param([string]$Spec)
    @(foreach ($t in $Spec.Split(' ')) {
        if ($t.StartsWith('~')) { Media $t } else { Media "ord-ep-$t" 'episode' ([int]$t.Substring(1)) ('ordk-' + $t[0]) }
    })
}
function OrdText { param([object[]]$Queue) (@($Queue | ForEach-Object { $_.Identity -replace '^ord-ep-','' }) -join ' ') }
function OrdCycles {
    param([object[]]$Queue, [int[]]$Cycles)
    $m = @{}; $n = 0
    foreach ($e in @($Queue | Where-Object Type -eq 'episode')) { $m[$e.Identity] = $Cycles[$n]; $n++ }
    return $m
}
# Cycle 2 holds show b twice and out of alphabetical order; b3 plays before b1.
$ordQueue = OrdQueue 'c1 d1 ~1 a1 c2 d2 ~2 a2 b3 ~3 d3 b1 ~4 a3 b2 c3 ~5 ~6'
$ordMap = OrdCycles $ordQueue @(1,1, 2,2,2, 3,3,3,3, 4,4,4)
$ordFix = Repair-PlaylistEpisodeOrder -Queue $ordQueue -Shows $ordShows -EpisodeCycles $ordMap -OpenCycle 4
Assert-Equal 'order repair sorts cycles, sequences episodes and spreads a doubled show' (OrdText $ordFix.Queue) 'c1 d1 ~1 a1 b1 d2 ~2 a2 b2 ~3 c2 d3 ~4 a3 b3 c3 ~5 ~6'
Assert-Equal 'order repair leaves no show twice in a cycle' @($ordFix.Duplicates).Count 0
$ordAgain = Repair-PlaylistEpisodeOrder -Queue $ordFix.Queue -Shows $ordShows -EpisodeCycles $ordFix.EpisodeCycles -OpenCycle 4
Assert-Equal 'order repair is stable: a second run moves nothing' @($ordAgain.Moved).Count 0
Assert-Equal 'order repair does not modify its inputs' (OrdText $ordQueue) 'c1 d1 ~1 a1 c2 d2 ~2 a2 b3 ~3 d3 b1 ~4 a3 b2 c3 ~5 ~6'

# A finished show dropping out makes cycles uneven; recorded cycles must hold.
$ordUneven = OrdQueue 'c1 d1 a1 b1 c2 a2 b2 c3 d2'
$ordUnevenFix = Repair-PlaylistEpisodeOrder -Queue $ordUneven -Shows $ordShows -EpisodeCycles (OrdCycles $ordUneven @(1,1,2,2,2,3,3,3,3)) -OpenCycle 3
Assert-Equal 'order repair leaves correct uneven cycles untouched' @($ordUnevenFix.Moved).Count 0

$ordStuck = OrdQueue 'a1 b1 b2 a2 b3'
$ordStuckFix = Repair-PlaylistEpisodeOrder -Queue $ordStuck -Shows $ordShows -EpisodeCycles (OrdCycles $ordStuck @(1,2,2,3,3)) -OpenCycle 3
Assert-Equal 'an unplaceable doubled show is reported' $ordStuckFix.Duplicates[0].Count 2
Assert-Equal 'an unplaceable doubled show still plays in episode order' (OrdText $ordStuckFix.Queue) 'a1 b1 b2 a2 b3'

$ordImported = Repair-PlaylistEpisodeOrder -Queue (OrdQueue 'c2 a1 ~1 c1 b1') -Shows $ordShows
Assert-Equal 'an imported queue without known cycles only has episode numbers corrected' (OrdText $ordImported.Queue) 'c1 a1 ~1 c2 b1'

# First run on a state saved before cycles were recorded.
$ordOld = OrdQueue 'c1 d1 ~1 a1 b1 c2 d2 ~2 a2 b2 d3 c3 ~3 a3 e1'
$ordBoot = Get-PlaylistEpisodeCycles -Queue $ordOld -Saved $null -Shows $ordShows -CycleConsumed @('ord-a','ord-f') -NextCycleNumber 9 -RotationSize 4
Assert-Equal 'cycles of an older state are read from the queue even when its roster changed' `
    ((@($ordOld | Where-Object Type -eq 'episode' | ForEach-Object { $ordBoot[$_.Identity] })) -join ',') '6,6,7,7,7,7,8,8,8,8,9,9'
$ordMisfit = Get-PlaylistEpisodeCycles -Queue $ordOld -Saved $null -Shows $ordShows -CycleConsumed @('ord-a','ord-f') -NextCycleNumber 9 -RotationSize 3
Assert-Equal 'cycle boundaries that are not alphabetical restarts are rejected' $ordMisfit.Count 0
$ordSaved = (@{ 'ord-ep-a1'=5; 'ord-ep-c1'=5; 'gone'=4; 'deferred'=5 } | ConvertTo-Json) | ConvertFrom-Json
$ordLoaded = Get-PlaylistEpisodeCycles -Queue (OrdQueue 'a1 b1 c1') -Saved $ordSaved -Shows $ordShows -NextCycleNumber 9 -KeepIds @('deferred')
Assert-Equal 'saved cycles win, an untracked episode joins its neighbour' "$($ordLoaded['ord-ep-a1']),$($ordLoaded['ord-ep-b1']),$($ordLoaded['ord-ep-c1'])" '5,5,5'
Assert-True 'cycles are kept for deferred items and dropped for retired ones' ($ordLoaded.ContainsKey('deferred') -and -not $ordLoaded.ContainsKey('gone'))

# Backfill: fill only a cycle that is really short, and never repeat a show in it.
$ordFillQueue = OrdQueue '~0 a1 b1 ~1 d1 a2 b2 ~2 c1 d2 ~3'
$ordFillEps = @((Media 'ord-ep-c2' 'episode' 2 'ordk-c'),(Media 'ord-ep-e1' 'episode' 1 'ordk-e'))
$ordFillMap = OrdCycles $ordFillQueue @(1,1,1,2,2,2,2)
$ordFill = Fill-PlaylistCadenceGaps -Queue $ordFillQueue -Shows $ordShows -Episodes $ordFillEps -EpisodesPerMovie 3 -RotationSize 4 -EpisodeCycles $ordFillMap -OpenCycle 3
Assert-Equal 'backfill fills only the short cycle and leaves a complete one alone' "$(@($ordFill.Filled).Count):$($ordFill.Filled[0].Episode.Identity):$($ordFill.Filled[0].Cycle)" '1:ord-ep-e1:1'
$ordOpen = Fill-PlaylistCadenceGaps -Queue $ordFillQueue -Shows $ordShows -Episodes $ordFillEps -EpisodesPerMovie 3 -RotationSize 4 -EpisodeCycles $ordFillMap -OpenCycle 1
Assert-Equal 'backfill never fills the cycle still being planned' @($ordOpen.Filled).Count 0

$ordRepairAt = $managerSource.IndexOf('Repair-PlaylistEpisodeOrder -Queue $desired', [StringComparison]::Ordinal)
Assert-True 'manager repairs order after backfill and before saving the proposal' `
    ($ordRepairAt -gt $managerSource.IndexOf('Fill-PlaylistCadenceGaps -Queue', [StringComparison]::Ordinal) -and
     $ordRepairAt -lt $managerSource.IndexOf('$candidate = [pscustomobject]@{ Version = 2', [StringComparison]::Ordinal))
Assert-True 'a corrected order becomes the protected queue and its cycles are saved' `
    ($managerSource.Contains('-or $orderRepaired) { $savedBase = @($desired) }') -and $managerSource.Contains('EpisodeCycles = $episodeCycles'))
Write-TestResult -Suite 'playlist-manager'
