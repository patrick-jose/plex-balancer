"""Remove the shows marked in the daily review from JustWatch and copy its list. Run through justwatch-sync.ps1.

Only shows whose stored answer is "remove", with no newer answer waiting on the page, are
removed. Nothing is ever added. JustWatch has no public access to lists: this repeats the
website's own requests, so JustWatch can break it.
"""
import argparse, datetime, json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
from keep_sync import read_json, write_text

SERVICE = 'plex-balancer-justwatch'
MARK = 'plex-balancer-justwatch-signin'
PER_RUN = 100
WATCHLIST = 'mutation SetInWatchlist($input: SetInTitleListInput!) { setInWatchlistV2(input: $input) { title { id watchlistEntryV2 { createdAt } } } }'
TRACKING = ('mutation setInTvShowTracking($input: SetInTitleListInput!) { setInTvShowTracking(input: $input) '
            '{ title { id ... on Show { tvShowTrackingEntry { createdAt } watchlistEntryV2 { createdAt } } } } }')
LIST = '''query GetTVShowTracking($country: Country!, $language: Language!, $viewType: TvShowTrackingType!, $sortBy: TvShowTrackingSorting! = LAST_ADDED, $cursor: String, $first: Int!, $filter: TitleFilter) {
  tvShowTracking(after: $cursor, country: $country, filter: $filter, sortBy: $sortBy, first: $first, viewType: $viewType) {
    totalCount
    pageInfo { endCursor hasNextPage }
    edges { node { __typename ... on Show {
      id
      watchlistEntryV2 { createdAt }
      tvShowTrackingEntry { createdAt }
      content(country: $country, language: $language) { title originalTitle originalReleaseYear fullPath externalIds { imdbId tmdbId } }
    } } }
  }
}'''


def request(url, body, headers):
    """Send it and return the JSON answer. Errors never carry the address or the sign-in."""
    try:
        with urllib.request.urlopen(urllib.request.Request(url, body, headers), timeout=30) as answer:
            return json.load(answer)
    except urllib.error.HTTPError as e:
        try:
            reason = json.load(e)['error']['message']
        except Exception:
            reason = ''
        raise RuntimeError(f'{urllib.parse.urlsplit(url).hostname} answered {e.code} {reason}'.strip()) from None
    except urllib.error.URLError as e:
        raise RuntimeError(f'{urllib.parse.urlsplit(url).hostname} could not be reached') from None


def connect(account=None):
    """Return ask(operation, query, variables), signed in with the saved account."""
    import keyring
    if account is None:
        saved = keyring.get_password(SERVICE, 'account')
        if not saved:
            raise RuntimeError('no saved JustWatch sign-in: run justwatch-sync.ps1 -Setup')
        account = json.loads(saved)
    form = urllib.parse.urlencode({'grant_type': 'refresh_token', 'refresh_token': account['refresh']}).encode()
    try:
        fresh = request('https://securetoken.googleapis.com/v1/token?key=' + account['key'], form, {'Content-Type': 'application/x-www-form-urlencoded'})
    except RuntimeError as e:
        if re.search('TOKEN|USER_', str(e)):
            raise RuntimeError('JustWatch no longer accepts the saved sign-in: run justwatch-sync.ps1 -Setup again') from None
        raise
    if fresh['refresh_token'] != account['refresh']:
        account['refresh'] = fresh['refresh_token']
        keyring.set_password(SERVICE, 'account', json.dumps(account))
    headers = {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + fresh['id_token'], 'User-Agent': 'Mozilla/5.0'}

    def ask(operation, query, variables):
        body = json.dumps({'operationName': operation, 'query': query, 'variables': variables}).encode()
        answer = request('https://apis.justwatch.com/graphql', body, headers)
        if answer.get('errors'):
            raise RuntimeError('JustWatch: ' + answer['errors'][0]['message'])
        return answer['data']
    return ask


def read_list(ask, pause):
    shows, cursor = {}, ''
    while True:
        page = ask('GetTVShowTracking', LIST, {'country': 'BR', 'language': 'en', 'viewType': 'NOT_STARTED', 'first': 20, 'cursor': cursor,
                                              'filter': {'includeTitlesWithoutUrl': True}})['tvShowTracking']
        for node in (edge['node'] for edge in page['edges']):
            if not node.get('id'):
                continue
            c = node['content']
            ids = c.get('externalIds') or {}
            shows[node['id']] = {
                'id': node['id'], 'title': c['title'], 'original': c.get('originalTitle') or '', 'year': c.get('originalReleaseYear') or 0,
                'path': c.get('fullPath') or '', 'tmdbId': ids.get('tmdbId') or '', 'imdbId': ids.get('imdbId') or '',
                'watchlist': bool(node.get('watchlistEntryV2')), 'tracked': bool(node.get('tvShowTrackingEntry'))}
        if not page['pageInfo']['hasNextPage']:
            break
        if page['pageInfo']['endCursor'] in (None, '', cursor):
            raise RuntimeError('JustWatch stopped the list halfway')
        cursor = page['pageInfo']['endCursor']
        time.sleep(pause)
    if len(shows) < page['totalCount'] - 5:
        raise RuntimeError(f"JustWatch gave only {len(shows)} of {page['totalCount']} shows")
    return {'app': 'plex-balancer-justwatch', 'at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'total': page['totalCount'], 'shows': list(shows.values())}


def marked(data):
    """Shows to remove: listed, answered "remove", and not answered otherwise since."""
    listed = {s['id'] for s in read_json(os.path.join(data, 'justwatch.json'), {}).get('shows', [])}
    # A damaged file could hide a change of mind, so its error stops the removal.
    waiting = read_json(os.path.join(data, 'page-changes.json'), {}).get('shows') or []
    newest = {}
    for e in sorted(waiting, key=lambda e: str(e['at'])):
        newest[e['id']] = e
    result = []
    for c in read_json(os.path.join(data, 'review.json'), {}).get('Choices') or []:
        later = newest.get(c['Id'])
        changed = later and str(later['at']) > str(c['At']) and later['choice'] != 'remove'
        if c['Choice'] == 'remove' and c['Id'] in listed and re.fullmatch(r'ts\d+', c['Id']) and not changed:
            result.append(c)
    return sorted(result, key=lambda c: c['At'])


def remove(ask, show, pause):
    variables = {'input': {'id': show['Id'], 'state': False}}
    # A show is in the list when it is tracked or on the watchlist, so both must go.
    ask('SetInWatchlist', WATCHLIST, variables)
    time.sleep(pause)
    after = ask('setInTvShowTracking', TRACKING, variables)['setInTvShowTracking']['title']
    if after['id'] != show['Id'] or after.get('tvShowTrackingEntry') or after.get('watchlistEntryV2'):
        raise RuntimeError(f"JustWatch did not remove {show['Title']}")
    time.sleep(pause)


def sync(data, status, preview, ask, pause):
    path = os.path.join(data, 'justwatch.json')
    old = read_json(path, {}).get('shows', [])
    todo = marked(data)
    # The very first removal is a single show, confirmed by the list, before any others.
    batch = todo[:PER_RUN if status.get('Proven') else 1]
    if preview:
        return [f'JustWatch preview: {len(todo)} marked, {len(batch)} would be removed now.'] + ['  ' + c['Title'] for c in batch]
    gone, problem = [], None
    for show in batch:
        try:
            remove(ask, show, pause)
            gone.append(show)
        except RuntimeError as e:
            problem = e
            break
    new = read_list(ask, pause)
    ids = {s['id'] for s in new['shows']}
    back = [c['Title'] for c in gone if c['Id'] in ids]
    if back:
        raise RuntimeError('still on JustWatch after removal: ' + ', '.join(back[:3]))
    expected = len(old) - len(gone)
    if len(ids) * 2 < expected:
        raise RuntimeError(f'JustWatch lists only {len(ids)} shows, {expected} were expected; the old list was kept')
    write_text(path, json.dumps(new, ensure_ascii=False, indent=1))
    if gone:
        status['Proven'] = True
        status['Removed'] = status.get('Removed', 0) + len(gone)
    if problem:
        raise problem
    known = {s['id'] for s in old}
    return [f"JustWatch synced: {len(ids)} shows, {len(gone)} removed, {len(ids - known)} new, {len(todo) - len(gone)} still to remove."] + ['  removed: ' + c['Title'] for c in gone]


def main(argv=None, open_justwatch=connect, pause=0.4):
    p = argparse.ArgumentParser()
    p.add_argument('--data', required=True)
    p.add_argument('--setup', action='store_true', help='reads the sign-in from standard input')
    p.add_argument('--force', action='store_true')
    p.add_argument('--preview', action='store_true')
    a = p.parse_args(argv)
    sys.stdout.reconfigure(encoding='utf-8')
    status_path = os.path.join(a.data, 'justwatch-sync.json')
    status = read_json(status_path, {})
    if a.setup:
        try:
            import keyring
            given = json.loads(sys.stdin.read().lstrip('\ufeff'))
            if given.get('app') != MARK or not given.get('key') or not given.get('refresh'):
                raise RuntimeError('that is not the sign-in copied by justwatch-signin.js')
            account = {'key': given['key'], 'refresh': given['refresh']}
            total = open_justwatch(account)('GetTVShowTracking', LIST, {'country': 'BR', 'language': 'en', 'viewType': 'NOT_STARTED', 'first': 1, 'cursor': '',
                                                                       'filter': {'includeTitlesWithoutUrl': True}})['tvShowTracking']['totalCount']
            keyring.set_password(SERVICE, 'account', json.dumps(account))
            write_text(status_path, json.dumps({k: status[k] for k in ('Proven', 'Removed') if k in status} | {'Error': ''}, indent=2))
            print(f'Done: signed in to JustWatch, {total} shows not started. The hourly run does the rest.')
            return 0
        except Exception as e:
            print(f'Setup failed: {e}' if isinstance(e, RuntimeError) else f'Setup failed: {type(e).__name__}')
            return 1
    now = datetime.datetime.now().replace(microsecond=0)
    try:
        waiting = bool(marked(a.data))
    except (ValueError, KeyError, TypeError, AttributeError):
        waiting = True  # Damaged: let the sync below report it.
    if not a.force and not a.preview and status.get('LastAttempt'):
        # Every run while shows wait, daily otherwise, every few hours while it fails.
        wait = 4 if status.get('Error') else 0 if waiting else 20
        if now - datetime.datetime.fromisoformat(status['LastAttempt']) < datetime.timedelta(hours=wait):
            return 0
    status['LastAttempt'] = now.isoformat()
    code = 0
    try:
        print('\n'.join(sync(a.data, status, a.preview, None if a.preview else open_justwatch(), pause)))
        status.update(LastSuccess=now.isoformat(), Error='')
    except Exception as e:
        status['Error'] = (str(e) if isinstance(e, RuntimeError) else f'{type(e).__name__}: {e}')[:300]
        print('JustWatch sync failed: ' + status['Error'])
        code = 1
    if not a.preview:
        write_text(status_path, json.dumps(status, indent=2))
    return code


if __name__ == '__main__':
    sys.exit(main())
