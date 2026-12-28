# A fake JustWatch account; nothing reaches the internet or the saved sign-in.
import contextlib, io, json, os, sys, tempfile
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import justwatch_sync

result = {}
with tempfile.TemporaryDirectory() as data:
    def path(name): return os.path.join(data, name)
    def save(name, value):
        with open(path(name), 'w', encoding='utf-8') as f: json.dump(value, f)
    def load(name): return json.load(open(path(name), encoding='utf-8'))
    account, sent, broken = {f'ts{n}' for n in range(1, 61)}, [], {}
    films = {f'tm{n}': 1950 + n % 70 for n in range(1, 241)}
    justwatch_sync.PAGES_END = 150
    episodes, asked = {}, []
    def ask(operation, query, variables):
        if operation == 'GetPopularTitles' and variables['filter'].get('searchQuery'):
            asked.append(variables['filter']['searchQuery'])
            return {'popularTitles': {'edges': [{'node': {'id': i, 'content': {'title': 'Same name', 'externalIds': {'tmdbId': t}}}} for i, t in (('ts900', '1'), ('ts901', '77'), ('ts902', '78'))]}}
        if operation == 'GetMarkAsSeenTitleSeasons':
            show = variables['nodeId']
            asked.append(show)
            if broken.get('show') == show: raise RuntimeError('trouble with this show')
            return {'node': {'id': show, 'seasons': [{'id': 'x', 'episodes': [
                {'id': i, 'seenlistEntry': {'createdAt': 'x'} if on else None, 'content': {'title': t, 'seasonNumber': 1, 'episodeNumber': n}}
                for i, (s, n, t, on) in episodes.items() if s == show]}]}}
        if operation == 'SetInSeenlistBatch':
            items = variables['input']['items']
            sent.extend((operation, x['id'], x['state']) for x in items)
            if not broken.get('unseen'):
                for x in items: episodes[x['id']][3] = x['state']
            return {'setInSeenlistBatch': {'titles': [{'id': x['id'], 'seenlistEntry': {'createdAt': 'x'} if episodes[x['id']][3] else None} for x in items]}}
        if operation == 'GetPopularTitles':
            home = 'productionCountries' in variables['filter']
            assert not home or variables['filter']['productionCountries'] == ['BR']
            if broken.get('popular') and not home: raise RuntimeError('no popular titles today')
            kind, start = variables['filter']['objectTypes'][0], int(variables['after'] or 0)
            def node(n):
                own = {1: {'watchlistEntryV2': {'createdAt': 'x'}}, 2: {'dislikelistEntry': {'createdAt': 'x'}}, 3: {'seenlistEntry': {'createdAt': 'x'}} if kind == 'MOVIE' else {'seenState': {'seenEpisodeCount': 4}}}
                return {'node': {'id': f"{'tm' if kind == 'MOVIE' else 'ts'}{9000 + n}", 'content': {'title': f'Hit {n}', 'productionCountries': ['BR', 'US'] if n == 5 else ['BR']}, **own.get(n, {})}}
            return {'popularTitles': {'pageInfo': {'endCursor': str(start + 100), 'hasNextPage': True}, 'edges': [node(n) for n in range(start + 1, start + 101)]}}
        if operation == 'GetTitleListV2':
            years = variables['filter'].get('releaseYear')
            rows, start = sorted(i for i, y in films.items() if not years or years['min'] <= y <= years['max']), int(variables['after'] or 0)
            assert variables['filter']['objectTypes'] == ['MOVIE'] and start <= justwatch_sync.PAGES_END
            end = start + variables['first']
            return {'titleListV2': {'totalCount': len(rows), 'pageInfo': {'endCursor': str(end), 'hasNextPage': end < len(rows)},
                                    'edges': [{'node': {'id': i, 'seenlistEntry': {'createdAt': 'x'} if i == 'tm9' else None, 'content': {'title': 'Film ' + i, 'originalReleaseYear': films[i]}}} for i in rows[start:end]]}}
        if operation == 'GetTVShowTracking':
            rows, start = sorted(account), int(variables['cursor'] or 0)
            edges = [{'node': {'id': i, 'watchlistEntryV2': None, 'tvShowTrackingEntry': {'createdAt': 'x'}, 'content': {'title': 'S\u00e9rie ' + i, 'externalIds': None}}} for i in rows[start:start + 20]]
            if broken.get('short'): edges = edges[:5]
            return {'tvShowTracking': {'totalCount': len(rows), 'pageInfo': {'endCursor': str(start + 20), 'hasNextPage': start + 20 < len(rows)}, 'edges': edges}}
        show = variables['input']['id']
        sent.append((operation, show, variables['input']['state']))
        if show.startswith('tm'):
            if not broken.get('film'): films.pop(show, None)
            return {'setInWatchlistV2': {'title': {'id': show, 'watchlistEntryV2': None}}}
        if operation == 'SetInWatchlist': return {'setInWatchlistV2': {'title': {'id': show, 'watchlistEntryV2': None}}}
        if broken.get('stuck') == show: return {'setInTvShowTracking': {'title': {'id': show, 'tvShowTrackingEntry': {'createdAt': 'x'}}}}
        if operation == 'setInTvShowTracking' and not broken.get('lies'): account.discard(show)
        return {'setInTvShowTracking': {'title': {'id': show, 'tvShowTrackingEntry': None, 'watchlistEntryV2': None}}}
    def run(*extra, connect=lambda: ask):
        sent.clear()
        out = io.TextIOWrapper(io.BytesIO(), encoding='utf-8')
        with contextlib.redirect_stdout(out): code = justwatch_sync.main(['--data', data, *extra], connect, 0)
        out.flush()
        return code, out.buffer.getvalue().decode('utf-8')
    def removed(): return [s for o, s, _ in sent if o == 'setInTvShowTracking']
    def choice(n, answer, second): return dict(Id=f'ts{n}', Title=f'Show {n}', Choice=answer, At=f'2026-01-01T10:00:{second:02}.000Z')
    def page(*events): save('page-changes.json', dict(app='plex-balancer', changes=[], shows=[dict(id=f'ts{n}', choice=c, at=f'2026-01-01T11:00:{i:02}.000Z') for i, (n, c) in enumerate(events)]))

    code, out = run()
    result['copies'] = code == 0 and len(load('justwatch.json')['shows']) == 60 and not sent and load('justwatch.json')['shows'][0]['title'].startswith('S\u00e9rie')
    result['films'] = len(load('justwatch-movies.json')['movies']) == 240 and 'movies' in out
    result['popular'] = all([t['id'] for t in load(f'justwatch-popular-{kind}.json')[kind]] == [f'{p}{9000 + n}' for n in range(4, 301)] for kind, p in (('shows', 'ts'), ('movies', 'tm')))
    brazil = {kind: load(f'justwatch-brazil-{kind}.json')[kind] for kind in ('shows', 'movies')}
    result['brazil'] = all(len(found) == 497 and [t['id'][2:] for t in found if t['shared']] == ['9005'] for found in brazil.values())
    result['seen'] = [m['id'] for m in load('justwatch-movies.json')['movies'] if m['seen']] == ['tm9'] and not any(s['seen'] for s in load('justwatch.json')['shows'])
    result['interval'] = run() == (0, '')
    broken['popular'] = True
    before = load('justwatch-popular-shows.json')
    code, out = run('--force')
    result['popular_fails'] = code == 0 and 'popular shows were not updated' in out and load('justwatch-popular-shows.json') == before and not load('justwatch-sync.json')['Error']
    broken.clear()
    save('review.json', dict(Choices=[choice(1, 'keep', 1), choice(2, 'remove', 2), choice(3, 'remove', 3), choice(4, 'remove', 4), choice(5, 'later', 5), choice(6, 'remove', 6), choice(99, 'remove', 7), choice(8, 'gone', 8)]))
    page((3, 'keep'), (4, 'clear'), (7, 'remove'))
    code, out = run('--preview')
    result['preview'] = code == 0 and not sent and '3 marked, 1 would be removed' in out
    broken['lies'] = True
    code, out = run()
    result['unconfirmed'] = code == 1 and removed() == ['ts2'] and 'still on JustWatch' in out and not load('justwatch-sync.json').get('Proven')
    broken.clear()
    result['backs_off'] = run() == (0, '') and not sent
    code, out = run('--force')
    result['first_one'] = code == 0 and removed() == ['ts2'] and load('justwatch-sync.json')['Proven'] and 'ts2' not in account
    code, out = run()
    # ts7 was answered on the page only: the manager has not stored it yet.
    result['next_run'] = 'ts7' in removed() and 'ts7' not in account
    result['only_marked'] = removed() == ['ts6', 'ts7'] and all(state is False for _, _, state in sent) and {'ts1', 'ts3', 'ts4', 'ts5', 'ts8'} <= account
    result['both_lists'] = [o for o, _, _ in sent] == ['SetInWatchlist', 'setInTvShowTracking'] * 2
    result['confirmed'] = 'ts6' not in {s['id'] for s in load('justwatch.json')['shows']}
    save('review.json', dict(Choices=[choice(n, 'remove', n) for n in (10, 11, 12)]))
    broken['stuck'] = 'ts11'
    code, out = run()
    result['stops'] = code == 1 and removed() == ['ts10', 'ts11'] and 'ts12' in account and 'ts10' not in {s['id'] for s in load('justwatch.json')['shows']}
    broken.clear()
    open(path('page-changes.json'), 'w').write('{broken')
    code, out = run('--force')
    result['damaged'] = code == 1 and not sent
    page()
    save('review.json', dict(Choices=[]))
    before = load('justwatch.json')
    broken['short'] = True
    code, out = run('--force')
    result['short'] = code == 1 and load('justwatch.json') == before
    broken.clear()
    for n in range(20, 61): account.discard(f'ts{n}')
    code, out = run('--force')
    result['shrunk'] = code == 1 and load('justwatch.json') == before
    save('review-movies.json', dict(Applied='2026-01-01T10:30:00.000Z', Choices=[dict(Id=f'tm{n}', Title=f'Film {n}', Choice=c, At=f'2026-01-01T10:00:{n:02}.000Z') for n, c in ((1, 'remove'), (2, 'keep'), (3, 'remove'), (4, 'remove'))]))
    save('page-changes.json', dict(app='plex-balancer', changes=[], shows=[], movies=[
        dict(id='tm4', choice='keep', at='2026-01-01T11:00:00.000Z'), dict(id='tm5', choice='remove', at='2026-01-01T09:00:00.000Z'), dict(id='tm6', choice='remove', at='2026-01-01T11:00:01.000Z')]))
    code, out = run()
    result['film_first'] = sent == [('SetInWatchlist', 'tm1', False)] and 'tm1' not in films and load('justwatch-movies-sync.json')['Proven']
    code, out = run()
    # tm5 was handled before (older than Applied) and has no stored answer any more.
    result['film_marked'] = sent == [('SetInWatchlist', 'tm3', False), ('SetInWatchlist', 'tm6', False)] and {'tm2', 'tm4', 'tm5'} <= set(films) and len(load('justwatch-movies.json')['movies']) == 237
    def refused(): raise RuntimeError('JustWatch no longer accepts the saved sign-in: run justwatch-sync.ps1 -Setup again')
    code, out = run('--force', connect=refused)
    result['sign_in'] = code == 1 and '-Setup' in load('justwatch-movies-sync.json')['Error'] and '-Setup' in load('justwatch-sync.json')['Error']
    def watched(*rows): save('watched-episodes.json', [dict(Id=f'plex://episode/{i}', Show='Same name', ShowTmdb=show, Season=1, Episode=n, Title=t) for i, show, n, t in rows])
    def seen_now(): return {i for i, e in episodes.items() if e[3]}
    episodes.update(a1=['ts901', 1, 'One', True], a2=['ts901', 2, 'Two (1)', False], a3=['ts901', 3, 'Four', False], a4=['ts901', 4, 'Three', False], a5=['ts901', 5, 'Five', False], b1=['ts902', 1, 'Other', False])
    rows = [('1', '77', 1, 'One'), ('2', '77', 2, 'Two'), ('3', '77', 3, 'Three'), ('9', '77', 9, 'Not there'), ('x', '999', 1, 'No such show')]
    result['watched_none'] = run('--watched') == (0, '') and not sent and not asked
    watched(*rows)
    code, out = run('--watched', '--preview')
    result['watched_preview'] = code == 0 and not sent and out.count('would mark') == 2 and not load('justwatch-watched.json')['Done']
    code, out = run('--watched')
    # The right show by TMDb id, only unseen episodes, and by title where the numbers differ.
    result['watched_marked'] = code == 0 and sent == [('SetInSeenlistBatch', 'a2', True), ('SetInSeenlistBatch', 'a4', True)] and seen_now() == {'a1', 'a2', 'a4'}
    result['watched_absent'] = out.count('not on JustWatch') == 2
    asked.clear()
    result['watched_quiet'] = run('--watched') == (0, '') and not sent and not asked
    episodes['a2'][3] = False
    watched(*rows, ('5', '77', 5, 'Five'))
    run('--watched')
    result['watched_once'] = sent == [('SetInSeenlistBatch', 'a5', True)] and not episodes['a2'][3]
    episodes['a6'] = ['ts901', 6, 'Six', False]
    watched(('6', '77', 6, 'Six'), ('b', '78', 1, 'Other'))
    broken['show'] = 'ts901'
    code, out = run('--watched')
    result['watched_trouble'] = code == 1 and 'b1' in seen_now() and 'trouble' in load('justwatch-watched.json')['Error'] and run('--watched') == (0, '')
    broken.clear()
    broken['unseen'] = True
    code, out = run('--watched', '--force')
    result['watched_unconfirmed'] = code == 1 and 'plex://episode/6' not in load('justwatch-watched.json')['Done']
    broken.clear()
    code, out = run('--watched', '--force')
    result['watched_retry'] = code == 0 and 'a6' in seen_now() and not load('justwatch-watched.json')['Error']
print(json.dumps(result))
