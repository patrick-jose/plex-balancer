"""Sync a Google Keep checklist with playlist-data/filmes.txt. Run through keep-sync.ps1.

Ticks entries whose movie is in Plex (or was watched there) and repeated movies, keeping
the highest copy, then writes the unticked entries in the note's order. It deletes or adds an
entry only when the user pressed Remove or Add on the page. gkeepapi is unofficial: Google can break it.

The note "S\u00e9ries" (shows the user is only considering) is copied to series.txt. It only
loses shows that are in Plex, unless the match is a guess, and shows removed on the page.
"""
import argparse, contextlib, datetime, getpass, json, os, re, sys, unicodedata, uuid

SERVICE = 'plex-balancer-keep'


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


def connect():
    import gkeepapi, keyring
    saved = keyring.get_password(SERVICE, 'account')
    if not saved:
        raise RuntimeError('no saved Google token: run keep-sync.ps1 -Setup')
    account = json.loads(saved)
    keep = gkeepapi.Keep()
    keep.authenticate(account['email'], account['token'], device_id=account['device'])
    return keep


def setup():
    import gpsoauth, keyring
    print('This saves a Google token in Windows Credential Manager on this PC.\n'
          'It gives broad access to your Google account. Never share it or paste it in a chat.\n'
          'To revoke it: myaccount.google.com > Security > Your devices, sign the new device out.\n\n'
          '1. Open a private browser window at https://accounts.google.com/EmbeddedSetup\n'
          '2. Sign in and click "I agree". The page may then load forever: that is normal.\n'
          '3. Press F12 > Application > Cookies > accounts.google.com, copy the value of oauth_token.\n'
          '   It works once and expires within minutes.\n')
    email = input('Google e-mail: ').strip()
    cookie = getpass.getpass('oauth_token (hidden while you paste): ').strip()
    device = uuid.uuid4().hex[:16]
    answer = gpsoauth.exchange_token(email, cookie, device)
    if 'Token' not in answer:
        raise RuntimeError(f"Google refused the token ({answer.get('Error', 'unknown reason')}); get a new oauth_token and retry")
    keyring.set_password(SERVICE, 'account', json.dumps({'email': email, 'token': answer['Token'], 'device': device}))
    connect()
    print('Done: Keep opened correctly. The next hourly run syncs, then once a day.')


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


def main(argv=None, open_keep=connect):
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
            setup()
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
            opened.append(open_keep())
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
            status['Error'] = 'Google no longer accepts the saved sign-in: run keep-sync.ps1 -Setup again'
        print('Keep sync failed: ' + status['Error'])
        code = 1
    if not a.preview:
        write_text(status_path, json.dumps(status, indent=2))
        if synced:
            clear_changes(a.data, text, synced)
    return code


if __name__ == '__main__':
    sys.exit(main())
