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
    def ask(operation, query, variables):
        if operation == 'GetTVShowTracking':
            rows, start = sorted(account), int(variables['cursor'] or 0)
            edges = [{'node': {'id': i, 'watchlistEntryV2': None, 'tvShowTrackingEntry': {'createdAt': 'x'}, 'content': {'title': 'S\u00e9rie ' + i, 'externalIds': None}}} for i in rows[start:start + 20]]
            if broken.get('short'): edges = edges[:5]
            return {'tvShowTracking': {'totalCount': len(rows), 'pageInfo': {'endCursor': str(start + 20), 'hasNextPage': start + 20 < len(rows)}, 'edges': edges}}
        show = variables['input']['id']
        sent.append((operation, show, variables['input']['state']))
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
    result['interval'] = run() == (0, '')
    save('review.json', dict(Choices=[choice(1, 'keep', 1), choice(2, 'remove', 2), choice(3, 'remove', 3), choice(4, 'remove', 4), choice(5, 'later', 5), choice(6, 'remove', 6), choice(99, 'remove', 7)]))
    page((3, 'keep'), (4, 'clear'), (7, 'remove'))
    code, out = run('--preview')
    result['preview'] = code == 0 and not sent and '2 marked, 1 would be removed' in out
    broken['lies'] = True
    code, out = run()
    result['unconfirmed'] = code == 1 and removed() == ['ts2'] and 'still on JustWatch' in out and not load('justwatch-sync.json').get('Proven')
    broken.clear()
    result['backs_off'] = run() == (0, '') and not sent
    code, out = run('--force')
    result['first_one'] = code == 0 and removed() == ['ts2'] and load('justwatch-sync.json')['Proven'] and 'ts2' not in account
    code, out = run()
    result['only_marked'] = removed() == ['ts6'] and all(state is False for _, _, state in sent) and {'ts1', 'ts3', 'ts4', 'ts5', 'ts7'} <= account
    result['both_lists'] = [o for o, _, _ in sent] == ['SetInWatchlist', 'setInTvShowTracking']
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
    def refused(): raise RuntimeError('JustWatch no longer accepts the saved sign-in: run justwatch-sync.ps1 -Setup again')
    code, out = run('--force', connect=refused)
    result['sign_in'] = code == 1 and '-Setup' in load('justwatch-sync.json')['Error']
print(json.dumps(result))
