# Uses gkeepapi's real note objects offline; only the connection to Google is faked.
import contextlib, io, json, os, sys, tempfile
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import gkeepapi, keep_sync

result = {}
with tempfile.TemporaryDirectory() as data:
    def path(name): return os.path.join(data, name)
    def lines(): return open(path('filmes.txt'), encoding='utf-8').read().splitlines()
    keep = gkeepapi.Keep()
    syncs = []
    keep.sync = lambda *a: syncs.append(1)
    hope = '\ud638\ud504 2026'
    texts = ['Zulu 1964', hope, 'In Plex 2020', 'Alpha', 'Seen 2001', 'Hope / Hopeu 2026', 'alpha', 'Unmatched', 'zulu', 'Last One']
    note = keep.createList('Filmes', [(t, False) for t in texts] + [('Old one', True)])
    keep.createList('Outra', [('Alpha', False)])
    shows = keep.createList('S\u00e9ries', [('Dark', False), ('Dark', False), ('Severance 2022', False), ('Seen show', True)])
    json.dump([
        dict(Text='In Plex 2020', TmdbId='1', File='a.mkv', Watched=False),
        dict(Text='Seen 2001', TmdbId='2', File='', Watched=True),
        dict(Text=hope, TmdbId='3', File='', Watched=False),
        dict(Text='Hope / Hopeu 2026', TmdbId='3', File='', Watched=False),
        dict(Text='Unmatched', TmdbId='', File='', Watched=False)], open(path('filmes-tmdb.json'), 'w', encoding='utf-8-sig'))
    def run(*extra):
        out = io.TextIOWrapper(io.BytesIO(), encoding='utf-8')
        with contextlib.redirect_stdout(out):
            code = keep_sync.main(['--data', data, *extra], lambda: keep)
        out.flush()
        return code, out.buffer.getvalue().decode('utf-8')
    code, out = run('--preview')
    result['preview'] = code == 0 and '2 ticked as in Plex, 3 ticked as repeated' in out and not syncs and len(note.checked) == 1 and not os.path.exists(path('filmes.txt'))
    code, out = run()
    result['order'] = code == 0 and lines() == ['Zulu 1964', hope, 'Alpha', 'Unmatched', 'Last One']
    result['ticks'] = sorted(i.text for i in note.checked) == sorted(['In Plex 2020', 'Seen 2001', 'Hope / Hopeu 2026', 'alpha', 'zulu', 'Old one']) and len(syncs) == 1
    def shows_list(): return open(path('series.txt'), encoding='utf-8').read().splitlines()
    result['shows'] = shows_list() == ['Dark', 'Severance 2022'] and len(shows.items) == 4 and len(shows.checked) == 1
    dates = json.load(open(path('series-added.json'), encoding='utf-8'))
    result['shows_dated'] = [d['Text'] for d in dates] == ['Dark', 'Severance 2022'] and all(d['Added'] == shows.items[0].timestamps.created.date().isoformat() for d in dates)
    result['nothing_else'] = len(note.items) == 11
    result['interval'] = run() == (0, '')
    note.add('New at the end', False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    run('--force')
    result['added'] = lines()[-1] == 'New at the end'
    answers = [dict(at='2026-01-01T10:00:03.000Z', id='ts1', choice='keep', title='S\u00e9rie')]
    def save(*changes):
        with open(path('page-changes.json'), 'w', encoding='utf-8') as f: json.dump(dict(app='plex-balancer', changes=list(changes), shows=answers), f)
    def waiting(): return json.load(open(path('page-changes.json'), encoding='utf-8'))['changes']
    remove = dict(at='2026-01-01T10:00:00.000Z', action='remove', text=hope)
    top = dict(at='2026-01-01T10:00:01.000Z', action='add', text='First Film 2020', place='top')
    end = dict(at='2026-01-01T10:00:02.000Z', action='add', text='Last Film 2021', place='end')
    save(remove, top, end)
    old = lines()
    code, out = run('--preview')
    texts = [keep_sync.clean(i.text) for i in note.unchecked]
    result['page'] = code == 0 and 'removed on the page: ' + hope in out and lines() == old and len(waiting()) == 3
    note.unchecked[0].delete(); note.unchecked[-1].delete(); note.add(hope, False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    code, out = run()
    result['page_applied'] = code == 0 and lines() == ['First Film 2020'] + [t for t in old if t != hope] + ['Last Film 2021']
    result['review_kept'] = json.load(open(path('page-changes.json'), encoding='utf-8'))['shows'] == answers
    result['page_no_history'] = waiting() == [] and sorted(json.load(open(path('keep-sync.json')))) == ['Error', 'LastAttempt', 'LastSuccess', 'SyncedChange']
    json.dump([dict(Text='Dark', TmdbId='70'), dict(Text='Dark 2017', TmdbId='70'), dict(Text='Severance 2022', TmdbId='95')], open(path('series-tmdb.json'), 'w', encoding='utf-8-sig'))
    shows.add('Dark 2017', False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    movies = lines()
    drop = dict(at='2026-01-01T10:00:04.000Z', action='remove', list='shows', text='Dark')
    late = dict(at='2026-01-01T10:00:05.000Z', action='add', text='Late Film 2022', place='end')
    save(drop, late)
    shows.title = 'Other'
    run()
    result['show_waits'] = waiting() == [drop, late] and lines() == movies + ['Late Film 2022']
    shows.title = 'S\u00e9ries'
    count = len(syncs)
    code, out = run()
    result['show_removed'] = code == 0 and shows_list() == ['Severance 2022'] and [i.text for i in shows.unchecked] == ['Severance 2022'] and len(shows.checked) == 1 and len(syncs) > count and waiting() == [] and lines() == movies + ['Late Film 2022']
    for i in list(shows.unchecked): i.delete()
    for text in ('Dark', 'Severance 2022'): shows.add(text, False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    run('--force')
    note.add(hope, False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    save(remove, top, end)
    run('--force')
    result['page_once'] = lines()[-1] == hope and lines().count('First Film 2020') == 1
    open(path('page-changes.json'), 'w').write('{broken')
    code, out = run()
    result['page_damaged'] = code == 1 and lines()[-1] == hope
    save()
    shows.trash()
    code, out = run('--force')
    result['shows_missing'] = 'shows were not read' in out and shows_list() == ['Dark', 'Severance 2022'] and 'ShowsError' in json.load(open(path('keep-sync.json')))
    before = lines()
    for i in note.unchecked[1:]: i.checked = True
    code, out = run('--force')
    result['short'] = code == 1 and lines() == before and 'nothing was changed' in out
    keep.createNote('series', '- Dark\n\n* Severance 2022\nThe Office 2001')
    note.unchecked[0].checked = False
    os.remove(path('filmes.txt'))
    code, out = run('--force')
    result['shows_text'] = code == 0 and shows_list() == ['Dark', 'Severance 2022', 'The Office 2001'] and 'ShowsError' not in json.load(open(path('keep-sync.json')))
    series = keep.createList('S\u00e9ries', [(t, False) for t in ('Dark', 'Dark 2017', 'Guess', 'Wanted', 'Unknown')] + [('Old show', True)])
    for n in keep.all():
        if n.title == 'series': n.trash()
    json.dump([dict(Text='Dark', TmdbId='70', InPlex=True, Shared=False), dict(Text='Dark 2017', TmdbId='70', InPlex=True, Shared=False), dict(Text='Guess', TmdbId='71', InPlex=True, Shared=True),
        dict(Text='Wanted', TmdbId='72', InPlex=False, Shared=False)], open(path('series-tmdb.json'), 'w', encoding='utf-8-sig'))
    count, old = len(syncs), shows_list()
    code, out = run('--preview')
    result['show_owned_preview'] = code == 0 and 'show in Plex, removed from the note: Dark' in out and len(syncs) == count and shows_list() == old
    for i in list(series.unchecked): i.delete()
    for t in ('Dark', 'Dark 2017', 'Guess', 'Wanted', 'Unknown'): series.add(t, False, gkeepapi.node.NewListItemPlacementValue.Bottom)
    code, out = run('--force')
    left = ['Guess', 'Wanted', 'Unknown']
    result['show_owned'] = code == 0 and [i.text for i in series.unchecked] == left == shows_list() and len(series.checked) == 1 and len(syncs) > count
    series.trash()
    plain_note = keep.createNote('series', '- Dark\n\n* Wanted\nUnknown')
    run('--force')
    result['show_owned_text'] = plain_note.text == '\n* Wanted\nUnknown' and shows_list() == ['Wanted', 'Unknown']
    before = lines()
    def refused(): raise RuntimeError('BadAuthentication')
    with contextlib.redirect_stdout(io.TextIOWrapper(io.BytesIO(), encoding='utf-8')): keep_sync.main(['--data', data, '--force'], refused)
    result['sign_in'] = '-Setup' in json.load(open(path('keep-sync.json')))['Error']
    def broken(): raise RuntimeError('offline')
    with contextlib.redirect_stdout(io.TextIOWrapper(io.BytesIO(), encoding='utf-8')):
        code = keep_sync.main(['--data', data, '--force'], broken)
    status = json.load(open(path('keep-sync.json')))
    result['failure'] = code == 1 and lines() == before and 'offline' in status['Error'] and bool(status['LastSuccess'])
print(json.dumps(result))
