"""Sync a Google Keep checklist with playlist-data/filmes.txt. Run through keep-sync.ps1.

Ticks entries whose movie is in Plex (or was watched there) and repeated movies, keeping
the highest copy, then writes the unticked entries in the note's order. It deletes or adds an
entry only when the user pressed Remove or Add on the page.

Notes travel through keep.google.com in a hidden browser with its own profile, signed in once by
hand. gkeepapi only provides the note objects; it never signs in. Google can change Keep and break this.

The note "S\u00e9ries" (shows the user is only considering) is copied to series.txt. It only
loses shows that are in Plex, unless the match is a guess, and shows removed on the page.
"""
import argparse, contextlib, datetime, json, os, re, subprocess, sys, unicodedata, uuid

KEEP_URL = 'https://keep.google.com/'
closing = contextlib.ExitStack()


def plain(text):
    text = ''.join(c for c in unicodedata.normalize('NFD', text) if not unicodedata.combining(c))
    return ' '.join(re.findall(r'\w+', text.replace("'", '').replace('\u2019', '').lower()))


def clean(text):
    return ' '.join(re.sub('[\u200b\u200e\u200f\ufeff]', '', text).split())


def plan(entries, records):
    """Return (kept, in_plex, repeated) as positions in entries."""
    known = {r['Text']: r for r in records}
    kept, in_plex, repeated, seen, names = [], [], [], set(), set()
    for i, text in enumerate(entries):
        if not text:
            continue
        record = known.get(text, {})
        film = record.get('TmdbId')
        if film and (record.get('File') or record.get('Watched')):
            in_plex.append(i)
            continue
        # The same film can be written two ways; the same text is always a repeat.
        keys = {'text:' + (plain(text) or text)} | ({'tmdb:' + film} if film else set())
        # Without a year, a title TMDb could not settle repeats the same title listed above.
        if keys & seen or (not film and plain(text) in names):
            repeated.append(i)
        else:
            kept.append(i)
        seen |= keys
        names.add(plain(re.sub(r'[\s(]+(19|20)\d\d\)?$', '', text)))
    return kept, in_plex, repeated


def read_json(path, default):
    try:
        with open(path, encoding='utf-8-sig') as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def write_text(path, text):
    tmp = f'{path}.{uuid.uuid4().hex}.tmp'
    with open(tmp, 'w', encoding='utf-8', newline='\n') as f:
        f.write(text)
    os.replace(tmp, path)


def browser_path():
    """Chrome, or else Edge. The same one every time, since they cannot share a profile."""
    for base in ('PROGRAMFILES', 'PROGRAMFILES(X86)', 'LOCALAPPDATA'):
        path = os.path.join(os.environ.get(base, ''), 'Google', 'Chrome', 'Application', 'chrome.exe')
        if os.path.isfile(path):
            return path
    for base in ('PROGRAMFILES(X86)', 'PROGRAMFILES'):
        path = os.path.join(os.environ.get(base, ''), 'Microsoft', 'Edge', 'Application', 'msedge.exe')
        if os.path.isfile(path):
            return path
    raise RuntimeError('neither Chrome nor Edge was found')


def connect(data):
    """Open Keep in the hidden browser and read the notes through the page's own connection."""
    import gkeepapi
    from playwright.sync_api import sync_playwright
    profile = os.path.join(data, 'keep-browser')
    if not os.path.isdir(profile):
        raise RuntimeError('no Keep browser yet: run keep-sync.ps1 -Setup')
    play = closing.enter_context(sync_playwright())
    browser = play.chromium.launch_persistent_context(profile, executable_path=browser_path(), headless=True)
    closing.callback(browser.close)
    page = browser.pages[0] if browser.pages else browser.new_page()
    seen = []
    page.on('request', lambda r: seen.append(r) if r.method == 'POST' and re.search(r'/notes/v1/changes\b', r.url) else None)
    page.goto(KEEP_URL, wait_until='domcontentloaded', timeout=60000)
    for _ in range(90):
        if seen or not page.url.startswith(KEEP_URL):
            break
        page.wait_for_timeout(500)
    if not page.url.startswith(KEEP_URL):
        raise RuntimeError('BadAuthentication')
    if not seen:
        raise RuntimeError('Keep opened but did not load its notes; its page may have changed')
    first = seen[0]
    headers = {k: v for k, v in first.all_headers().items() if not k.startswith(':') and k.lower() not in ('content-length', 'cookie', 'accept-encoding')}
    about = json.loads(first.post_data)['requestHeader']

    # The page asks for a newer format without the entries of a checklist; gkeepapi knows the older one.
    def send(url, method, json):
        answer = browser.request.post(first.url, headers=headers, data={**json, 'requestHeader': {**about, 'capabilities': json['requestHeader']['capabilities']}})
        if answer.status in (401, 403):
            raise RuntimeError('BadAuthentication')
        if not answer.ok:
            raise RuntimeError(f'Keep answered {answer.status}')
        return answer.json()

    keep = gkeepapi.Keep()
    keep._keep_api.send = send
    keep.sync()
    return keep


def setup(data):
    profile = os.path.join(data, 'keep-browser')
    print('A separate browser window opens. Sign in to Google there, wait until your notes show, then close it.\n'
          'Its sign-in stays in playlist-data\\keep-browser on this PC: never share or copy that folder.', flush=True)
    subprocess.run([browser_path(), f'--user-data-dir={os.path.abspath(profile)}', '--no-first-run', '--no-default-browser-check',
                    '--disable-background-mode', KEEP_URL])
    keep = connect(data)
    print(f'Done: Keep opened correctly with {len(keep.all())} notes. The next hourly run syncs, then once a day.')


def page_changes(data):
    """Changes made on the page and still waiting, oldest first, and the file's text.

    The page may write back changes that were just applied, so those up to SyncedChange are skipped.
    """
    try:
        with open(os.path.join(data, 'page-changes.json'), encoding='utf-8-sig') as f:
            text = f.read()
    except FileNotFoundError:
        return [], None
    saved = json.loads(text)
    synced = read_json(os.path.join(data, 'keep-sync.json'), {}).get('SyncedChange', '')
    changes = [c for c in saved['changes'] if c.get('action') in ('add', 'remove') and clean(str(c.get('text', ''))) and str(c.get('at', '')) > synced]
    return sorted(changes, key=lambda c: c['at']), text


def clear_changes(data, text, synced):
    """Drop the changes up to synced, unless the page wrote to the file meanwhile. The daily review's answers stay."""
    path = os.path.join(data, 'page-changes.json')
    with open(path, encoding='utf-8-sig') as f:
        if f.read() != text:
            return
    saved = json.loads(text)
    left = [c for c in saved['changes'] if str(c.get('at', '')) > synced]
    write_text(path, json.dumps({**saved, 'changes': left}, ensure_ascii=False, indent=2) + '\n')


def apply_changes(note, changes, records):
    from gkeepapi.node import NewListItemPlacementValue as Place
    done = []
    for change in changes:
        known = {r['Text']: r.get('TmdbId') for r in records}
        text = clean(str(change['text']))
        film = known.get(text)
        same = [i for i in note.unchecked if clean(i.text) == text or (film and known.get(clean(i.text)) == film)]
        if change['action'] == 'remove':
            # Every copy goes, or a repeat lower down would take its place.
            for item in same:
                item.delete()
            done.append(f'  removed on the page: {text}')
        elif not same:
            note.add(text, False, Place.Top if change.get('place') == 'top' else Place.Bottom)
            done.append(f'  added on the page: {text}')
    return done


def sync(data, title, preview, open_keep):
    list_path = os.path.join(data, 'filmes.txt')
    records = read_json(os.path.join(data, 'filmes-tmdb.json'), [])
    changes, text = page_changes(data)
    keep = open_keep()
    notes = [n for n in keep.all() if n.title.strip() == title and not n.trashed and not n.archived and hasattr(n, 'unchecked')]
    if len(notes) != 1:
        raise RuntimeError(f"expected one checklist titled '{title}' in Keep, found {len(notes)}")
    found = sum(1 for i in notes[0].unchecked if clean(i.text))
    try:
        with open(list_path, encoding='utf-8-sig') as f:
            old = [line.strip() for line in f if line.strip()]
    except FileNotFoundError:
        old = []
    # A half-read note must neither shrink the list nor cause any ticks.
    if found * 2 < len(old):
        raise RuntimeError(f'Keep returned only {found} entries for a list of {len(old)}; nothing was changed')
    asked = apply_changes(notes[0], [c for c in changes if c.get('list') != 'shows'], records)
    items = [i for i in notes[0].unchecked if clean(i.text)]
    entries = [clean(i.text) for i in items]
    kept, in_plex, repeated = plan(entries, records)
    rows = [entries[i] for i in kept]
    if not preview:
        for i in in_plex + repeated:
            items[i].checked = True
        if in_plex or repeated or asked:
            keep.sync()
        if rows != old:
            write_text(list_path, '\n'.join(rows) + '\n')
    lines = [f"Keep {'preview' if preview else 'synced'}: {len(rows)} wanted, {len(in_plex)} ticked as in Plex, {len(repeated)} ticked as repeated, "
             f"{len(set(rows) - set(old))} added, {len(set(old) - set(rows))} removed."]
    lines += asked + [f'  in Plex: {entries[i]}' for i in in_plex] + [f'  repeated: {entries[i]}' for i in repeated]
    return lines, changes, text


def sync_shows(keep, data, preview, changes=()):
    """Copy the unticked shows to series.txt. The note loses shows removed on the page or already in Plex."""
    notes = [n for n in keep.all() if plain(n.title) == 'series' and not n.trashed and not n.archived]
    if len(notes) != 1:
        raise RuntimeError(f"expected one note titled 'S\u00e9ries' in Keep, found {len(notes)}")
    note = notes[0]
    def name(line):
        return clean(re.sub(r'^\s*[-*\u2022]\s+', '', line))
    texts = [i.text for i in note.unchecked] if hasattr(note, 'unchecked') else note.text.splitlines()
    rows = list(dict.fromkeys(t for t in map(name, texts) if t))
    # When each show was written in the note; a plain text note does not know.
    added = {}
    for item in getattr(note, 'unchecked', []):
        day = item.timestamps.created.date().isoformat()
        added[name(item.text)] = min(day, added.get(name(item.text), day))
    path = os.path.join(data, 'series.txt')
    try:
        with open(path, encoding='utf-8-sig') as f:
            old = [line.strip() for line in f if line.strip()]
    except FileNotFoundError:
        old = []
    if len(rows) * 2 < len(old):
        raise RuntimeError(f'Keep returned only {len(rows)} shows for a list of {len(old)}; the old list was kept')
    records = read_json(os.path.join(data, 'series-tmdb.json'), [])
    known = {r['Text']: r.get('TmdbId') for r in records}
    # A guessed match may be another show, so it never costs the user an entry.
    owned = {r['Text'] for r in records if r.get('InPlex') and not r.get('Shared')}
    asked = {clean(str(c['text'])) for c in changes if c['action'] == 'remove'}
    ids = {known[t] for t in asked if known.get(t)}
    # Every line for the same show goes, or it would come right back.
    removed = [t for t in rows if t in asked or known.get(t) in ids]
    in_plex = [t for t in rows if t in owned and t not in removed]
    gone = removed + in_plex
    if gone:
        rows = [t for t in rows if t not in gone]
        if hasattr(note, 'unchecked'):
            for item in list(note.unchecked):
                if name(item.text) in gone:
                    item.delete()
        else:
            note.text = '\n'.join(t for t in texts if name(t) not in gone)
        if not preview:
            keep.sync()
    if rows != old and not preview:
        write_text(path, '\n'.join(rows) + '\n')
    if not preview:
        write_text(os.path.join(data, 'series-added.json'), json.dumps([dict(Text=t, Added=added[t]) for t in rows if t in added], indent=1))
    return '\n'.join([f'  shows to consider: {len(rows)}'] + [f'  show removed on the page: {t}' for t in removed]
                     + [f'  show in Plex, removed from the note: {t}' for t in in_plex])


def main(argv=None, open_keep=None):
    p = argparse.ArgumentParser()
    p.add_argument('--data', required=True)
    p.add_argument('--title', default='Filmes')
    p.add_argument('--setup', action='store_true')
    p.add_argument('--force', action='store_true')
    p.add_argument('--preview', action='store_true')
    a = p.parse_args(argv)
    sys.stdout.reconfigure(encoding='utf-8')
    if a.setup:
        try:
            setup(a.data)
            # Forget earlier failures so the next watcher run syncs straight away.
            with contextlib.suppress(FileNotFoundError):
                os.remove(os.path.join(a.data, 'keep-sync.json'))
            return 0
        except Exception as e:
            print(f'Setup failed: {type(e).__name__}: {e}')
            return 1
    status_path = os.path.join(a.data, 'keep-sync.json')
    status = read_json(status_path, {})
    now = datetime.datetime.now().replace(microsecond=0)
    try:
        waiting = bool(page_changes(a.data)[0])
    except (ValueError, KeyError, TypeError, AttributeError):
        waiting = True  # Damaged: let the sync below report it.
    if not a.force and not a.preview and not waiting and status.get('LastAttempt'):
        # Daily when it works, every few hours while it fails.
        wait = 4 if status.get('Error') else 20
        if now - datetime.datetime.fromisoformat(status['LastAttempt']) < datetime.timedelta(hours=wait):
            return 0
    status['LastAttempt'] = now.isoformat()
    synced = ''
    try:
        opened = []
        def open_once():
            opened.append(open_keep() if open_keep else connect(a.data))
            return opened[0]
        lines, changes, text = sync(a.data, a.title, a.preview, open_once)
        print('\n'.join(lines))
        status.update(LastSuccess=now.isoformat(), Error='')
        status.pop('ShowsError', None)
        synced = changes[-1]['at'] if changes else ''
        show_changes = [c for c in changes if c.get('list') == 'shows']
        # The movies are already synced: a problem with this note must not fail them.
        try:
            print(sync_shows(opened[0], a.data, a.preview, show_changes))
        except Exception as e:
            status['ShowsError'] = f'{type(e).__name__}: {e}'[:300]
            print('  shows were not read: ' + status['ShowsError'])
            if show_changes:
                # Keep these waiting, with whatever was changed after them.
                synced = max([c['at'] for c in changes if c['at'] < show_changes[0]['at']], default='')
        if synced:
            # The page drops its waiting changes up to here once it is rebuilt.
            status['SyncedChange'] = synced
        code = 0
    except Exception as e:
        status['Error'] = f'{type(e).__name__}: {e}'[:300]
        if 'BadAuthentication' in status['Error']:
            status['Error'] = 'The hidden browser is signed out of Google: run keep-sync.ps1 -Setup again'
        print('Keep sync failed: ' + status['Error'])
        code = 1
    if not a.preview:
        write_text(status_path, json.dumps(status, indent=2))
        if synced:
            clear_changes(a.data, text, synced)
    return code


if __name__ == '__main__':
    with closing:
        code = main()
    sys.exit(code)
