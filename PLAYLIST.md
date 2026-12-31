# Playlist manager

## Not in Plex now never means deleted (2026-12-26, supersedes the rules below)

The balancer moves files and the manager runs right after it. Until Plex has scanned the
new place, moved episodes, movies and even whole shows are gone from it, and they often come
back with new keys. Every decision must allow for that. The rule sits in one place, at the
start of `playlist-manager.ps1`, before anything is decided:

1. Wait until Plex is not scanning.
2. If a file moved in the last day is not listed at its new place, or something the last run
   saw is gone, update that Plex library and read everything again. A library is never
   updated while one of its drives is unplugged.
3. If something the playlist depends on is still away, **hold**: a queued item, or any
   unwatched episode of a show in the playlist or the roster. On hold nothing is planned,
   replaced, reordered, backfilled or offered for download, and no show loses its place or
   its turn. Only the live playlist goes without the missing items, because Plex cannot list them.
4. When it returns, it gets its exact slot back, found by its saved neighbours.

It counts as deleted after 48 hours (`temporaryAbsenceHours`), or after 7 days while its file
is still on disk. On an unplugged drive it never does. The queue is weeks long, so
waiting costs nothing. Deleting a show on purpose therefore frees its place two days later.

A movie counts as removed by hand only when it is still in the library under its saved key.
Before, a movie that Plex dropped during a move was replaced by a random one.

`playlist-data/library-seen.json` holds what the last run saw. The notice is `waiting-for-library`.
Do not add a new check for missing media elsewhere: extend `Get-PlaylistAbsences`.

## Order is enforced on every run (2026-12-22, supersedes the rules below)

Every normal run checks the TV order of the WHOLE managed queue and corrects it:

- each show's episodes play in season/episode order;
- each 25-show cycle is alphabetical by Plex sort title;
- a cycle never holds the same show twice. The extra episode trades places with a
  show from the nearest cycle that lacks it. The cycle being watched and the one
  still being planned keep their members.

Only episodes trade places. Movies keep their exact positions, and nothing is added
or removed. Corrections are announced as `episode-order-repair`; an extra episode that
no cycle can take is announced as `cycle-duplicate-*`.

Older text here says existing order is never re-sorted. That now covers membership
and movie order only: protecting a wrong TV order brought the same mistakes back every
hour. An imported manual queue whose cycles are unknown still only gets its episode
numbers corrected, because its cycle boundaries cannot be known.

Plex can drop a show and add it again, for example after its files move (2026-12-26, Boiling
Point and Timberlake). So that this never repeats, skips or locks out a show:

- the show list is read again after every Plex refresh the manager starts;
- a show's position is always its last queued episode, whatever cursor was saved;
- a show with an episode in the unfinished cycle has had its turn, even if it left the roster;
- a show that left the roster may take a vacant place when it has an episode after its queued ones.

`state.json` records each episode's cycle in `EpisodeCycles`. Do not replace this with
counting slots or movies: the count drifts whenever an item leaves the queue. That
drift let gap backfill put Rick and Morty and Saturday Night Live twice in one cycle.

## Critical continuation rule (user correction)

LATEST STOP RULE: 25 is the size of the active roster, not a gate requiring 25
eligible episodes before any new cycle work can be queued. Continue in alphabetical
rotation order from the saved consumed prefix. Queue each next downloaded, unwatched
episode; when an outgoing show is finished, substitute an eligible downloaded show
and continue in the same cycle. Keep the roster at 25. Stop immediately before the
first show that has neither an eligible next episode nor a ready replacement; save
the prefix and resume at that exact slot when content or a substitution becomes
available. Do not skip ahead or discard eligible work from earlier slots. Add one
movie per five newly queued TV episodes, preserving the trailing cadence and the
existing relative order/insertion point rather than appending after the movie reserve.

A saved active show that is deliberately deleted from Plex (the whole series, not a
temporary disk/key problem) is a roster vacancy once the wait above is over.
Drop the dead id from `ActiveIds` and from any unfinished cycle's consumed prefix,
then promote an eligible standby (a show with an already downloaded, unwatched local
episode) into the vacant slot so the 25-show shape is kept. If no standby has
downloaded content, continue with the surviving shows and stop at the first blocked
show as usual; do not hard-pause merely because fewer than 25 active shows are visible.
A deleted id that is also a configured manual replacement target is inert until that
config is updated.

The manual queue is an EXISTING VIEWING POSITION, not a template to rebuild from
the alphabetically first show. Preserve every imported item's order, including a
mid-cycle head, already-queued incomplete cycles, and the existing movie tail.
The queue originally starts with Spider-Noir because that is where viewing had
reached. Alphabetical/25-show/five-episode rules constrain NEW extensions only;
they never authorize retroactive sorting or removal of existing selections.

The first implementation violated this rule by rebuilding two full rounds,
moving the head to The Bear and dropping four existing episodes. Those four
actually belonged to complete manual cycles: the rebuild had ignored the viewing
head's mid-cycle offset. That was
incorrect, NOT intended behavior. A one-time script, since removed, restored
the 135-item original order from the protected snapshot and rebased state to
version 2 with an immutable `BaseQueue`. A read-only continuation preview then
proposed zero additions/removals. Local automatic maintenance is paused pending
review; no file or watch-state deletion was performed.

After the separately confirmed watched-head retirement below, the live queue has
three remaining episodes of the already-started cycle, then two complete
25-distinct-show cycles. Fewer than 25 episodes remaining at the HEAD does not
mean that cycle was built incorrectly or needs replacement episodes inserted.

The user explicitly clarified the insertion point: AFTER "Next Goal Wins", add
The Bear S04E10 and continue the TV cycle. The movie-only tail is a reserve of
already selected films: reuse its next movie after every five TV episodes, in
unchanged movie order. Do not draw extra random films while this reserve can fill
the slots. Keep the existing viewing head and all old items' relative order.
On resuming a partial five-episode block, insert the remaining episodes BEFORE
the next unused reserve movie, not after it. A shortage stops NEW
additions only; keep all already-queued episodes. Watching an episode does not
by itself enable automatic removal while the deletion/removal policy is disabled.

This feature is separate from drive balancing. `playlist-manager.ps1` previews
by default and maintains only the configured managed copy with `-Apply`. It never
changes the original playlist or watch state. Media deletion is controlled by
`watchedFileDeletion` in the private playlist config; it is enabled by default.
A successful apply scans only the first `watchedRetirementWindow` entries (default
5) for Plex-watched episodes or movies, even when unwatched entries precede them.
It removes watched items within that initial window, preserves the relative order
of all remaining entries, and does not replace a retired movie with a random
film. Eligibility is frozen at run start, so removing an item does not expand the
window and sweep later positions in the same run. Items beyond it wait until a
later run moves them into the window. Set `watchedFileDeletion` to `false` to
disable file retirement while keeping playlist organization enabled.

Plex can keep a finished file open, which blocks its deletion. When only Plex has it
open, the run stops Plex Media Server, deletes the file and always starts Plex again.
This also stops anything else that is playing. It waits for a later run while another
program has the file open. A file being watched is never deleted, nor its playback
stopped for it: what plays when the run gets to deleting stays until a later run.
A watched title that is not in the managed playlist is never deleted.

Manually removing an unwatched movie from the managed playlist creates a vacancy,
not a request to disable balancing or restore the removed title. On the next
manager run, that saved movie slot is filled in place with a randomly selected
unwatched movie that is available in the library. Selection uses the same
franchise installment ordering and spacing rules as normal movie planning, and
reserves show-linked movies for their episode anchors. The replacement preserves
the other queue entries and their order. Explicit watched retirements are
excluded, and removed episodes are not treated as movie vacancies.

An explicit, narrowly scoped watched retirement is now available separately:

```powershell
# Only after confirming this exact episode was watched from the managed queue:
.\playlist-retire-watched.ps1 -Show 'Show title' -Season 1 -Episode 4 -ConfirmedPlaylistViewing
# Add -Apply to permanently delete that ONE confirmed watched head episode file.
```

This is not an automatic sweep of Plex's watched flags. It requires a matching
verified queue/head, Plex watched state, one exact media file inside configured
roots, no active Plex session for that item/file, and exclusive access. Per the
user's policy, confirmed watched-playlist retirement does NOT query, launch or
close qBittorrent. This exception does not change storage-balancing or recycle-bin
torrent protections. A durable retirement transaction is saved before permanent deletion;
state and BaseQueue then exclude the item without reordering the remaining queue.
Recovery honors completed retirement records and pauses for incomplete ones.
Pending transactions are retried only when the same watched item is still within
the configured window and its exact file remains under a configured library root;
an absent file is reconciled only on a confirmed-ready volume. Retirement reads
the root config as UTF-8 so accented paths compare consistently. For an authorized
retirement, a ReadOnly attribute is cleared only for the exclusive DeleteOnClose
attempt and restored if deletion fails. A recovery-only retry is bounded to its
pending transaction; normal configured applies continue through eligible watched
episodes and movies in the initial window while preserving all other queue order.
Old snapshot restoration refuses to overwrite intentional retirements.

The user explicitly confirmed Spider-Noir S01E04 was finished while Clone Wars
S02E06 was playing. That one file was deleted and the managed entry removed.
The remaining original order was verified, Clone Wars remained playing, and no
watch flags were altered. Deleting shared media naturally makes it unavailable
from any other playlist referencing it; no original-playlist API edit is made.
This explicit command remains available when automatic watched-head retirement is
disabled. Both paths use durable transactions; interrupted deletions pause recovery
for inspection rather than reintroducing a deleted item.

```powershell
# First copy playlist.config.example.json to playlist.config.json and edit it.
.\playlist-manager.ps1                      # preview + local notifications
.\playlist-manager.ps1 -Apply               # extend/recover/reorder the copy
.\playlist-manager.ps1 -Apply -RecoverOnly  # repair saved intent, no new rounds
```

Personal configuration is Git-ignored. `playlist-data\` holds durable intended
queue, atomic state, metadata cache, `queue.md`, `last-result.json` and deduplicated notifications.
It is also Git-ignored and is NOT subject to dated audit-log pruning: losing
this state would lose the information needed to detect disappearing entries.
Recovery copies are in `backup\`: the previous state (`playlist-state.json`) and the
playlist before the latest apply and before the latest retirement.

With `maintenanceEnabled: true` and an initialized state, the existing hourly
watcher runs playlist maintenance after balancing/reconcile, regardless of drive
slack. It uses the same mutex and a 1500-second child timeout. No schedule or Plex
startup setting is changed. Notices appear in `status.ps1`, the watcher log, and
`playlist-data\notifications.json`; no external notification account is configured.

TMDb checks accept `tmdbReadToken` OR `tmdbApiKey` in the private, Git-ignored
`playlist.config.json` (either one is enough). Local settings take precedence;
`TMDB_READ_TOKEN`/`TMDB_API_KEY` environment variables remain fallback options.
Run `.\Test-Tmdb.ps1` to validate the credential without displaying it or changing
Plex. Never put real credentials in the committed example configuration. Without
it the manager explicitly reports that TV completion/released-episode checks and
TMDb franchise discovery are unavailable; it does not claim they succeeded.
Manual replacement overrides, user-confirmed thematic groups and conservative
numbered/shared-prefix title grouping still work. TMDb collection order uses
release/installment order, not an inferred fictional-universe timeline.

`cadenceBackfill` (default `true` in `playlist.config.example.json`) makes the
manager repair historical four-episode TV blocks on the next apply. When Plex
deletes a show, its queued episodes disappear and leave a short block that the
manager previously only reported. With backfill on, an eligible downloaded next
episode is inserted immediately before the following movie so the five-episode
cadence is restored. The inserted item respects saved cursors, known-missing and
future episodes and the watched flag; it never duplicates an already-queued
episode or gives one block two episodes of the same show. The substitute is
chosen from the saved alphabetical rotation and inserted at its correct position
in the block, and it is never a show already used elsewhere in the same
`rotationSize`-show cycle, so a cycle keeps 25 distinct shows. If every eligible
standby is already used in that cycle, the gap is deliberately left short rather
than repeating a show. A show is also skipped when an earlier episode of it is
still queued later in the playlist, so a fill can never make S02E01 play before
S01E01. Existing order is preserved, and the filled queue becomes
the new protected base so a later run cannot drop the inserted items. Set
`cadenceBackfill` to `false` to report gaps
without changing the queue. Backfills are announced as `cadence-backfill-*`
notices in `queue.md`, `notifications.json`, `status.ps1` and `last-result.json`
(`CadenceFills` / `UnfilledGaps`); preview mode only reports what would be filled
and never edits the live playlist.

The older read-only discovery tool remains available independently:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\playlist-preview.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\playlist-preview.ps1 -Offline
```

It connects to the local Plex server using `PLEX_TOKEN` from the environment or
the current Windows user's Plex registry preferences. The token is never written
to a report. No new provider account is created. XML responses are decoded as
UTF-8, and library and playlist responses are paginated.

Reports go to `logs\playlist-preview\preview.md` and `preview.json` inside this
project. They contain personal viewing/library metadata and are Git-ignored by
the existing `logs/*` rule. Re-running replaces these two generated reports.
Personal conversation context, live Plex playlist IDs, observations and pending
decisions are saved in `PLAYLIST-CONTEXT.local.md` (also Git-ignored). All code,
rules, reports and handoff context are therefore available in this project.

## Confirmed scheduling rules

- Each round has 25 distinct shows, alphabetically ordered, one next episode from
  each. The preview currently uses Plex sort titles (ignoring a leading "The");
  this matches the observed manual order but is an implementation interpretation.
- Episodes advance numerically by season and episode, not alphabetically by title.
- One movie goes after every five episodes: five movie slots per complete round.
- Queue episodes up to the first missing next episode/replacement, preserving the
  partial cycle before that point. Name the shortage so the user can download
  replacement or newly released media. Do not skip the blocked show or require
  the entire cycle to be ready before adding its first episode.
  The rotation is 25 active shows, not a 25-show library limit: additional shows
  may wait as replacements. After a show's final queued episode, a replacement
  can occupy its slot in the next cycle without rewriting already queued items.
  A newly activated show starts at its first local unwatched episode rather than
  inheriting a stale cursor. It joins the CURRENT cycle, in its alphabetical position,
  even when later shows are already queued; their episodes move down one place.
- A new show in Plex with a downloaded, unwatched episode fills any vacant place on the
  next run. Alphabetical order decides only its position and never makes it wait, and no
  active show has to end first. Cycles continue until no new show is left to add.
  A show that left the roster can return the same way, after its queued episodes.
- A show whose title is in `startAtFirstEpisode` in the private config joins only once S01E01
  is in the library, and starts there. Use it for a show whose later seasons download first.
  Once S01E01 is queued or watched the show stays in, also after that file is deleted.
- Playlist notifications state the current cycle number, scheduled slots, and
  slots remaining to its end. They also summarize aired/released episodes missing
  locally, explicitly say when none are known missing, and mark the check
  incomplete when provider status is unavailable.
- Ordinary movie selection is random, without duplicates. Do not queue the entire
  movie library simply because it is available.
- Show/movie associations use explicit TMDb IDs in `showMovieLinks`, not title
  similarity. Keep linked movies out of random selection. With release dates,
  anchor each movie after that show's latest episode released before the movie;
  place it immediately after that episode when it enters the queue and restart
  the five-episode cadence there. Unknown or ambiguous ID/date matches are not
  guessed.
- Selecting a member of a related group brings in the group's available entries,
  ordered by installment for story franchises and by release date for documentary
  groups such as Louis Theroux. Separate related entries by two unrelated movies.
- Movie-only extension ends when the selected related group finishes. No extra
  random tail. Downloading remains manual.
- Discover related groups from Plex metadata or public internet sources, with
  title matching only as a fallback; do not require manual group designation as
  the only supported method. Terminator 1, 2, 3 is the reference franchise example.
- A film's library presence is not itself a reason to add it. Generate ordinary
  movie slots only after each five queued TV episodes, or fillers necessary to finish a related
  group that has entered the queue. The copied manual movie tail is not a rule to
  reproduce automatically.

## Roster, persistence and remaining limits

The older `playlist-preview.ps1` still requires exactly 25 selected IDs. The new
manager supports 25 ACTIVE shows plus standby replacements. It anchors initial
episode positions to the manual queue and persists cursors/active roster thereafter.
Manual replacement pairs are explicit overrides, recorded as such, not invented TMDb
completion results. With provider-confirmed completion and the final episode queued,
an available standby can be selected in alphabetical order.
Unknown or continuing exhausted shows pause the next round; a deliberately deleted
active show instead opens a roster vacancy that is filled from eligible downloadable
standbys.
Specials (season zero) remain excluded provisionally; duplicate media versions of
the same episode count once. Ambiguous edition matches block recovery.

The active roster is 24 shows.
The manager preserves the existing movie queue exactly, not merely as draw
preferences. New movie selection stops at five-episode slot demand or a selected
group's final entry. These bounds do not retrospectively trim the imported tail.
Later random choices are persisted; retries do not reshuffle the queue.
Fillers are unrelated singletons to avoid recursive expansion of every franchise.

In the discovery report, Wikidata groups are **candidates**, not accepted rules.
The optional Wikidata P179 lookup needs no API key, but P179
also includes universes and lists unrelated to franchises; it is not safe to use
blindly. Title fallback discovers Louis Theroux titles, but misses documentaries
whose titles do not include his name. Release dates shown for candidates are not
assumed to be story installment order. An online failure is reported without
pretending unrelatedness has been established.

The manager implements bounded movie scheduling and managed-copy synchronization.
The locally confirmed Louis Theroux group includes My Scientology Movie and
Altered States: Love Without Limits explicitly, so title fallback cannot omit them.
Group detection without provider credentials is necessarily incomplete. Complex
story chronology and alternate cuts need explicit order/edition policy; do not
pretend generic release-date sorting solves those cases. No automatic download
or watched-file deletion is implemented or enabled.

## Files kept ready to play

`K:` reads a file at full speed for about six weeks after it was written, then at a few MB/s,
which is too slow for a large film. `playlist-ready.ps1` moves such files to a fast drive before
their turn. Settings are in `playlistReady` in the private config; `enabled` is false by default.

- **What:** unwatched items among the first `positions` (10) of the managed playlist whose file has
  been on one of the `sources` (`K:`) for `minDaysOnDrive` (40) days or more.
- **Where to:** the first of `destinations` with room, leaving `keepFreeGB` free (1 GB if not set).
  Items up to `lookAhead` (40) that fit nowhere are announced on the page and in `status.ps1`.
  The page measures the missing room each time it is rebuilt. Nothing is ever deleted to make room.
- **How:** the copy has a name Plex ignores until it is complete; it is not read back to compare. It is then renamed, and the
  original is deleted only once Plex lists both files on the same item; otherwise the copy is undone.
  Copying pauses while something plays from the slow drive.
- **Afterwards:** `playlist-data/ready.json` lists the moved files and the balancer leaves them alone
  until they are watched or drop out of the first `lookAhead` items.

The switch holds the balancer's lock, because `reconcile.ps1` removes one of any two equal files and
the watched-file cleanup skips items with two paths. Never let either see both copies.

It needs its own scheduled task: a copy can take hours and the hourly one is stopped after 50 minutes.

```powershell
.\playlist-ready.ps1          # preview
.\playlist-ready.ps1 -Apply   # copy, when enabled

$action = New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PWD\playlist-ready.ps1`" -Apply"
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(35) -RepetitionInterval (New-TimeSpan -Hours 1)
$options = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 12) -StartWhenAvailable
Register-ScheduledTask -TaskName PlexPlaylistReady -Action $action -Trigger $trigger -Settings $options
```

## TV status, missing episodes and notifications

Use TMDb TV metadata and episode air dates, matched to Plex using external IDs,
to distinguish a completed series from a continuing series with missing local
content. Downloading stays manual; notify the user when a show needs updating.

- **Ended/canceled, final released episode consumed:** the show can give way to
  a standby replacement. Ended/canceled status alone is insufficient: final
  episodes may still be missing locally or have future air dates.
- **Released episodes missing locally:** report the show and missing season/episode
  numbers, whether the show is continuing or ended; do not call it finished merely
  because its local queue is empty.
- **Continuing, caught up, future episode announced:** report waiting for release,
  not a download shortage. Do not automatically retire a continuing show just
  because it has no local next episode. If no full round is possible, pause it.
- **Continuing, no next date known:** status is awaiting new information, not ended.
- **Provider unavailable, ambiguous match/order, or incomplete data:** report
  unknown rather than authorizing retirement. Match numbering carefully; specials
  and alternate episode orders require an explicit policy.

An air date signals broadcast/release metadata, not guaranteed downloadable
availability. Notifications should say "aired/released episode missing locally,"
not promise that a file is available. Do not re-alert unchanged shortages every
poll; persist/deduplicate alerts. Notification destination (local status/log,
desktop, email, etc.) still needs selection; do not configure one unasked.

TMDb requires an API credential. Local authentication and live metadata checks
have now succeeded using the private configuration. Never embed credentials in
source, reports, logs or committed config. Use Test-Tmdb.ps1 for uncached validation.

## Media integrity notifications

MediaInfo probing is disabled by default and is not part of routine playlist
reconciliation. When explicitly enabled with `mediaIntegrityCheckEnabled`, the
manager probes reachable files in the proposed managed queue. It warns when the
container cannot be parsed, no video track is reported, or the reported file size
differs from disk. Results are cached by path, size, and modification time. Alerts
never delete or modify media; missing files remain under Plex refresh/recheck.

## TV/movie cadence notifications

Check movie boundaries through the last queued TV episode and report intervals
with four TV episodes where five are expected. Exclude the trailing movie-only
reserve/franchise tail so reserve movies do not create false alarms. With
`cadenceBackfill` enabled the manager also fills such gaps from eligible next
downloaded episodes before the following movie (see configuration above); when
no eligible content exists the gap is left intact and reported as `UnfilledGaps`.

## Missing playlist items and recovery

Plex's library catalog is authoritative for indexed media and eligibility; durable
state preserves intended viewing order, cursors and queue positions. Do not use a
local file check to overrule an item that Plex still lists. Drive-to-drive moves,
disconnected disks, disk errors and Plex rescans can remove playlist entries or
recreate an item with a different Plex ratingKey. Persist stable identities and
intended positions locally without storing credentials.

- Compare the intended queue with Patrick Automated. Detect missing entries,
  preserving their positions and the remaining TV/movie/group ordering.
- If the item is still in Plex, restore its playlist reference at the intended
  position. Resolve by stable media identity, not title alone or a stale ratingKey.
- If Plex still lists the item but its path is inaccessible to the manager, retain
  and reconcile the playlist reference from Plex metadata; warn and skip local
  integrity probing rather than treating the item as absent from the library.
- If not indexed, first check whether its known source/destination volume and
  library paths are accessible, including any successful balancer move record.
  A missing or malfunctioning disk is not evidence of a watched/deleted item.
- For accessible media that Plex cannot find, trigger the relevant library's
  "Update Libraries"/scan operation, targeted to the affected folder when
  supported. Wait for scan completion with a bounded retry policy, resolve the
  item again, then restore it in order. Do not assume scan submission is completion.
- If the volume is absent/unhealthy, notify the user and retain the unresolved
  queue slot. Avoid repeatedly scanning an unavailable library root.
- If a completed scan still cannot resolve the media, notify the user with the
  item, expected location, affected drive/library and recovery outcome. Preserve
  the intended queue and retry safely later, without repeated identical alerts.
- Do not run destructive cleanup, empty Plex trash, or mark an item watched as
  part of recovery. Do not change Plex's library/trash settings without approval.
- Multiple missing items must be restored in their original relative positions,
  without duplicates and without reshuffling random movies on every retry.
- Distinguish manager-approved watched-item removal and deliberate user edits
  from accidental disappearance. Persist explicit removal decisions so a future
  recovery pass cannot re-add an item the user intentionally removed. The user
  edit/reconciliation policy needs agreement before enabling write mode.

Recovery edits are limited to the managed copy. The manager shares the balancer
mutex and matches stable provider/Plex GUIDs rather than relying on a stale
ratingKey or path. When an intended item is absent from Plex, or Plex still lists
it with a path that is no longer available, the manager refreshes the affected
Plex library section and waits for the scan with a timeout. It then rereads the
Plex library and resolves the item again by stable identity. If the item reappears,
the managed playlist can be repaired at its intended position. A changed
ratingKey with the same stable identity is rebound in place and persisted to
`Queue`, `BaseQueue` and `Movies`, so a Plex re-key is never confused with missing
media.

If a section refresh still cannot find the item, the manager **defers** it: the
saved slot moves to `state.Missing`, a row is written to `LIBRARY-MISSING-DETAILS.md`
with that slot, and synchronization continues without the dead reference. The short
"what to download" checklist in `LIBRARY-MANAGER.html` is regenerated on every normal run
from TMDb releases versus the local Plex library, starting at each show's collection
start rather than the rotation cursor — so aired episodes already passed in an earlier
cycle are still listed when their file is missing. Watched episodes are excluded from
that list: a viewed item whose file was later retired is not offered for download again.
Set `downloadSearchUrl` in the private config to turn each entry into a search link;
`{query}` becomes the show and episode, such as `timberlake s01e04`. Leave it empty for
plain text. The page is made to be opened in a browser and reloads itself
within seconds of a new version, but not while you review or type a search. `page-refresh.ps1` makes it
again in seconds from what the last run saved. After `page-refresh.ps1 -Setup` once, the task
`PlexLibraryPageRefresh` does so every 5 minutes and also scans the drives and asks Plex what was watched and
what arrived (`-Live`). New releases, scores, news and the reviews still come from the hourly run.
A show with more than six episodes to download lists its seasons instead: each has its own search,
and a click opens its episodes.

The page is titled "What to watch next". Under storage and that title come the daily review,
movies, shows (episodes to download, the cycle, shows to consider) and Star Wars, in that order.
Each section is at least one screen tall, and the arrow at its end goes to the next one. In windows from
1200 pixels wide the page scales itself to the size of the window, down to 85%. What a section holds never
changes the scale: a section with more than fits is taller than the screen. Shows to consider fill a screen of their own, below the episodes and the cycle.

Click the title bar of a section to collapse or expand it. Each browser remembers its own choice, and a
link to a collapsed section expands it.

**Storage** is a dashboard (`playlist-storage.ps1`): when the light will turn green, what to watch
next, what fills each drive, the movies waiting longest, what was added
and removed in 30 days and the latest changes.

**Next green light** adds the size of each title in the managed playlist, in order, to the space free
now until it reaches `movieRoundMinFreeGB`. The date is that number of titles divided by how many you
watch a day, counted from the `retirement-*.json` records: the middle of the last 14, 30 and 60 days,
with the other two as the range. New downloads cannot be foreseen and push it back. The panel needs
`watchedFileDeletion: true`, since otherwise watching frees nothing.
 Sizes and changes come from `storage-history/`, names and watched marks from
Plex. It only reads and never deletes anything. Without that history only the drives are shown.

The **Movies** section is built from `playlist-data/filmes.txt`: one movie per
line, ideally with its year (`The Return 2024`); `Name / Other name 2003` tries both names.
Movies stay in the file's order, which is the download priority; never sort them.
That private file mirrors the unticked entries of the Google Keep note "Filmes". `watch.ps1`
runs `keep-sync.ps1` before the playlist manager, and about once a day it ticks in Keep the
movies that are in Plex (or were watched there) and repeated movies, keeping the highest
copy, then copies the rest. It never deletes or reorders entries. Run `keep-sync.ps1 -Setup`
once: it opens a separate browser window to sign in to Google. After that each sync opens
keep.google.com hidden in that same browser profile, `playlist-data/keep-browser`, so there is no
new sign-in for Google to warn about. Never copy or share that folder: it holds the sign-in. The
unofficial `gkeepapi` library only provides the note objects. If a sync fails, the old list stays
and the page says so. A manual edit to
`filmes.txt` is replaced by the next sync: edit the note instead.
A movie is listed while it is neither in Plex nor watched. Unreleased ones keep their place in
the list with their release date, but do not take a slot in the current round. TMDb matches are saved in `playlist-data/filmes-tmdb.json`.
Films not originally in English show both names, English and original; the search box finds
either one, and the text of your note.

**On the home network**: run `page-server.ps1 -Setup` once (it asks for administrator rights) to open
the page from a phone, TV or another computer. Without a switch it shows the address; `-Remove` undoes
it. A task starts `page_server.py` at every sign-in, and a firewall rule on port 8090 lets in only the
local network. **Remove**, **Add a movie**, the review answers and the Star Wars marks work from there
too: the server saves them in `page-changes.json`, and the next hourly run applies them. When two
devices save at once, the changes are merged. There is no password, so anyone on that network can see
the page and change the lists, but only the page, its icons and that one file can be reached.

On this computer the page is one plain file and needs no server. To use it as an app, make a Windows shortcut to
`chrome.exe --app=file:///<path of this folder>/LIBRARY-MANAGER.html`: it opens in its own window.
For its own taskbar button and icon, the shortcut must be in the Start menu, and its
`System.AppUserModel.ID` property must match the ID Chrome gives that window (it starts with
`Chrome._` and comes from the page's path). Otherwise Windows groups it with Chrome.

**Remove** and **Add a movie** on the page also change the Keep note. The page writes them to
`playlist-data/page-changes.json`; the next hourly run applies them to Keep, empties the file and
rebuilds the page. Until then each change can be undone on the page. The browser (Chrome or Edge)
asks for that file once, and may ask again for permission to write it. Remove deletes the entry,
and any repeat of it, from the note. No history is kept: `keep-sync.json` only notes the time of
the last change applied.

IMDb scores come from OMDb; both Rotten Tomatoes scores, critics and public, come from Plex's
metadata service through the server's own Plex token. The site's icons are kept in the private
`playlist-data/icons`; a missing one shows as text. Put a free key from omdbapi.com in
`omdbApiKey` in the private config; without it the page simply has no scores. They are saved in
`playlist-data/ratings.json` and asked for again after 30 days, or after 7 while a title has been out
for less than 90 days. A title whose request fails waits 1 day, then 2, 4 and so on up to 30, without
holding up the others. Three failures in a row stop the requests until the next run; so does a refused
key or a used-up daily limit. Rotten Tomatoes has no scores for single episodes.
Each score opens its page on that site; without an exact Rotten Tomatoes address, a search.

**Shows to consider** comes from the Keep note "Séries": candidates, not a download list, so the
order means nothing. **Remove** on a card deletes the show from the note on the next hourly sync.
A show that is in Plex is deleted from the note on the next daily sync, unless its match was only
a guess (a shared or partial name). Nothing else in the note is ever changed. `playlist-series.ps1`
gathers for each show whether it is finished, canceled or has a new season (TMDb), its scores,
hours to watch, trailer, and recent headlines (Google News, a few shows per run, about once a day
each). A change such as a new season date or a cancellation is listed on top for 45 days. Shows
already in Plex are only named. When several shows share a name, add the year in the note.
The next episode to watch comes from the user's Plex account, which remembers watched episodes
of shows no longer on the server. That record can have gaps, so it is the episode after the
furthest watched one. Search looks for that episode, or its whole season when it opens one that is
fully out. The files are `series.txt`, `series-tmdb.json`, `series-news.json` and
`series-watched.json` in `playlist-data/`.

**Add shows to continue the cycle** appears above them while the current cycle is short. It names
exactly as many shows as there are places only a new show can fill: vacant ones, and shows that ran
out with no standby. A show waiting for a missing episode is not counted. The picks come from the
shows to consider that have an unwatched episode out. They are ranked by average score (IMDb and
both Rotten Tomatoes scores), plus up to 10 points for how recently they were added to the list;
shows without scores come last. Each pick is a different type of show (animation, comedy, crime and
so on); a type repeats only when the list has no other left. `keep_sync.py` copies the dates from the Keep note to
`series-added.json`; without them the scores alone decide.

**Daily review** goes through the shows of the JustWatch list "haven't started" (890 at first), one
random title at a time and 30 a day, to keep or remove each; **Continue reviewing** goes on with 30
more. "Not sure" brings a show back after
all others; "Consider next" keeps it and adds it to the shows to consider, without changing the
Keep note. Answers travel in `page-changes.json` and are kept for good in `review.json`. Each run
prepares up to 30 more shows, 90 at most, so TMDb and OMDb are asked about few shows at a time.

Of every 30, at random places, 20 come from that list, 5 are Brazilian and 5 come from the most popular
titles on JustWatch in Brazil (`justwatch.com/br/series` and `/br/filmes`). The page does not say which.
The popular ones are drawn from the 100 most popular ones still open, out of the top 300, and leave out anything on
your JustWatch lists or marked seen or disliked there, in Plex, in the Keep notes, or already answered.
`justwatch_sync.py` saves them in `justwatch-popular-shows.json` and `justwatch-popular-movies.json`.

The Brazilian ones are drawn at random from the 500 most popular titles produced in Brazil, with the same
exclusions, saved in `justwatch-brazil-shows.json` and `justwatch-brazil-movies.json`. Those made together
with other countries count only when their original language is Portuguese (TMDb). When no title of one
kind is ready, one from your own list takes its place.

Nothing you already watched is shown, whatever its kind: watched in the Plex library, marked seen on
JustWatch, or remembered by your Plex account, also for titles no longer on this server. One watched
episode is enough for a show. The account is asked about each prepared title before it is first shown and
then about once a day; while it does not answer, titles not checked yet wait.

Keeping one does not add it to JustWatch. A removed title is never shown again: once it is off
JustWatch, its answer stays in `review.json` as `gone`.

The review has two tabs, **Shows** and **Movies**, each with its own 30 a day. Movies come from the
JustWatch watchlist (4225 at first) and work the same way, with their own files:
`justwatch-movies.json`, `review-movies.json` and `justwatch-movies-sync.json`. Instead of "Consider
next" they have "Add to downloads", which adds the movie at the end of the Keep note "Filmes", like
**Add last**. JustWatch pages through about 2000 titles at most, so the movies are read by release
year; the few without a year are not listed. Movies need the automatic sync below: the script to
paste by hand only knows the shows.

JustWatch has no public access to lists, so the user pastes `justwatch-export.js` in the browser
console of the signed-in list (`justwatch.com/br/lists/tv-show-tracking`). It saves
`justwatch-list.json` in Downloads, which the next hourly run imports (`justwatch-import.ps1`).

After `justwatch-sync.ps1 -Setup` once, none of that is needed: `justwatch_sync.py` runs before the
manager, removes the marked shows from JustWatch on the next hourly run after the answer, and
copies the list, at least once a day. The first time it removes a single show and goes on only
after the list confirms it. The setup opens a browser window of its own: sign in to JustWatch there
and close it (its profile is `playlist-data\justwatch-browser`; never share it). The sign-in stays in Windows Credential Manager as
`plex-balancer-justwatch`; `justwatch-sync.json` notes the last sync and any error.

Episodes watched on Plex are marked as seen on JustWatch too, so its "continue watching" page follows
along. The manager saves them in `watched-episodes.json`, also after their file is deleted, and
`justwatch-sync.ps1 -Watched` marks the new ones right after it, in the same hourly run. Shows are
matched by TMDb id. Each episode is marked once and none is ever unmarked, so what you change by hand
on JustWatch stays. `justwatch-watched.json` notes what is done, what JustWatch does not have (looked
for again daily) and any error, which also becomes a playlist notification. Add `-Preview` to only
see what would be marked.

Without that setup, or while it fails, **Copy JustWatch cleanup** on the page copies the same script with the shows marked for removal:
it asks how many to remove, stops at the first unexpected answer, and saves a fresh list. A
removal stays under "Waiting to leave JustWatch" until a new list confirms it.

**Star Wars, in story order** shows where the user is, what is next, what is coming, and every
canon movie and series by era. It needs no Keep note. `star-wars-order.json` holds the starting
order; edit it to change that. Each hourly run (`playlist-starwars.ps1`):

- reads watched movies and episodes from Plex and the Plex account. **Mark watched** covers what
  was seen elsewhere; a mark on a show counts for what was out that day, so a new season opens
  the show again. Marks travel in `page-changes.json`.
- looks on TMDb for new Lucasfilm titles and places each by its year in Wookieepedia's timeline
  of canon media (read every three days). LEGO, Visions and documentaries are left out. A Star
  Wars title with no known year waits under "Coming to the saga".

Marks and titles found later are kept in `playlist-data/star-wars.json`; the other two
`star-wars-*.json` files there are rebuilt when missing.

The page groups movies into **rounds of five**, matching how they are downloaded to control
storage. Any wanted movie that reaches Plex fills a slot, and after five the next round starts
(`playlist-data/movie-round.json`). Open slots follow the note's order, so moving an entry down
in Keep skips it for now.
A traffic light says whether to start a round: green when the drives with library folders have
at least `movieRoundMinFreeGB` (250) free together, red below that, amber once a round has
started. It applies only to movies.
A title that fits several films is shown as "not matched on TMDb" until you add a year or
put the right `TmdbId` in that file.

If an episode was watched where Plex cannot see it (for example on another device, before
its file was retired), add a durable override to the private config so the generator keeps
it out of the checklist:

```json
"manuallyWatchedEpisodes": [
  { "show": "Penn & Teller: Fool Us", "season": 11, "episode": 6, "tmdbId": "tmdb://5983791" }
]
```

`tmdbId` is the TMDb episode id and is what matches the released episode. `show` is
required; `season` and `episode` only make the entry readable. These entries are treated
exactly like a watch observed in Plex. Move logs never add an
entry; they only prevent a false one. Right after a move Plex may briefly not list the
file, so an episode is left out while the file the balancer moved still exists at its new
path (`file-moved-*` notice). Deferring is
not deletion — no media or source-playlist entry is touched, and the slot is not
filled by another show. On every later run the manager checks deferred identities
against Plex first; when a refresh makes one reappear, it is restored to its saved
slot and the ledger row moves to the resolved-history section. Only an *ambiguous*
identity match (more than one library item with the same identity) pauses writes,
because choosing an arbitrary edition would be unsafe. The original manual
playlist is never written.

Every apply saves intent and snapshots BEFORE any mutation and verifies the full
result afterward. Plex only adds at the end of a playlist, so each new item is moved to
its place before the next is added: a new cycle never stands after the last film meanwhile.
If Plex returns success for an ineffective item move, the
manager can rebuild references inside the SAME managed playlist ID, using the
saved ordered URI. This does not delete media or the playlist itself. A partial
update can be retried from saved intent with `-Apply -RecoverOnly`.

The managed playlist can be edited by the manager or manually as needed. Manual
additions, removals, or reordering do not block manager applies; the manager
reconciles the managed copy to its saved intended order, so moving episodes by hand
does not persist (nor is it needed to fix their order). A manual change that
should persist must also be reflected in the manager's saved inputs. A concurrency
check still prevents overwriting edits made while an apply is in progress. The
original manual playlist is read-only throughout.

## Tests

`tests\playlist-preview.ps1` tests real round-planning functions against synthetic
metadata: roster size and uniqueness, alphabetical order, numeric episode order,
round advancement, shortage stopping, movie-slot limits, watched episodes,
specials and duplicate media versions. It does not connect to Plex or the internet.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Run-Tests.ps1 -Suite playlist-preview
powershell -NoProfile -ExecutionPolicy Bypass -File .\Run-Tests.ps1 -Suite playlist-manager
```

The manager suite covers roster/standby swaps, missing-episode gating, manual
anchors, numeric/alphabetical ordering, bounded and stable random movies, group
spacing, manual movie-removal replacement and saved-queue hole prevention,
original/media write guards, atomic persistence and the real sync algorithm
against a fake Plex backend (including missing-item restoration, idempotency,
ineffective moves and server refusal). It does not test a real disk
failure or claim a live TMDb run without credentials.
