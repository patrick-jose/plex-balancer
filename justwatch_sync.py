"""Remove the shows and movies marked in the daily review from JustWatch, copy both lists, the most popular titles and the Brazilian ones. Run through justwatch-sync.ps1.

Only titles whose newest answer is "remove" are removed, on the first run after it. With --watched it instead marks the episodes watched on Plex as seen, and never
unmarks any. JustWatch has no public access to lists: this repeats the website's own requests, so JustWatch can break it.
"""
import argparse, datetime, json, os, re, subprocess, sys, time, urllib.error, urllib.parse, urllib.request
from keep_sync import browser_path, read_json, write_text

SERVICE = 'plex-balancer-justwatch'
SITE = 'https://www.justwatch.com/'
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
      seenState(country: $country) { seenEpisodeCount }
      watchlistEntryV2 { createdAt }
      tvShowTrackingEntry { createdAt }
      content(country: $country, language: $language) { title originalTitle originalReleaseYear fullPath externalIds { imdbId tmdbId } }
    } } }
  }
}'''

MOVIES = '''query GetTitleListV2($country: Country!, $language: Language!, $first: Int!, $after: String, $filter: TitleFilter) {
  titleListV2(after: $after, country: $country, filter: $filter, sortBy: LAST_ADDED, first: $first, titleListType: WATCHLIST) {
    totalCount
    pageInfo { endCursor hasNextPage }
    edges { node { __typename ... on Movie {
      id
      seenlistEntry { createdAt }
      content(country: $country, language: $language) { title originalTitle originalReleaseYear fullPath externalIds { imdbId tmdbId } }
    } } }
  }
}'''
# The same order as justwatch.com/br/filmes and /br/series. Signed in, it also tells what the user already knows.
POPULAR = '''query GetPopularTitles($country: Country!, $language: Language!, $first: Int!, $after: String, $filter: TitleFilter) {
  popularTitles(country: $country, filter: $filter, sortBy: POPULAR, first: $first, after: $after) {
    pageInfo { endCursor hasNextPage }
    edges { node { __typename id
      ... on Movie { seenlistEntry { createdAt } watchlistEntryV2 { createdAt } dislikelistEntry { createdAt } }
      ... on Show { seenState(country: $country) { seenEpisodeCount } tvShowTrackingEntry { createdAt } watchlistEntryV2 { createdAt } dislikelistEntry { createdAt } }
      ... on MovieOrShow { content(country: $country, language: $language) { title originalTitle originalReleaseYear fullPath productionCountries externalIds { imdbId tmdbId } } }
    } }
  }
}'''
POPULAR_PAGES, BRAZIL_PAGES = 3, 5  # Of 100 titles each.
# Each list has its own files, so trouble with one never holds back the other.
KINDS = {
    'shows': {'list': 'justwatch.json', 'review': 'review.json', 'status': 'justwatch-sync.json', 'id': r'ts\d+',
              'popular': 'justwatch-popular-shows.json', 'brazil': 'justwatch-brazil-shows.json', 'type': 'SHOW'},
    'movies': {'list': 'justwatch-movies.json', 'review': 'review-movies.json', 'status': 'justwatch-movies-sync.json', 'id': r'tm\d+',
               'popular': 'justwatch-popular-movies.json', 'brazil': 'justwatch-brazil-movies.json', 'type': 'MOVIE'}}
PAGES_END = 1900  # JustWatch refuses to page past about 2000 titles.
EPISODES = '''query GetMarkAsSeenTitleSeasons($nodeId: ID!, $country: Country!, $language: Language!) {
  node(id: $nodeId) { id ... on Show { seasons { id episodes {
    id seenlistEntry { createdAt } content(country: $country, language: $language) { title seasonNumber episodeNumber }
  } } } }
}'''
SEEN = '''mutation SetInSeenlistBatch($input: SetInSeenlistBatchInput!) {
  setInSeenlistBatch(input: $input) { titles { id ... on Episode { seenlistEntry { createdAt } } } }
}'''
# Written by playlist-manager.ps1, and what became of each episode in it.
WATCHED, WATCHED_STATUS = 'watched-episodes.json', 'justwatch-watched.json'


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


def sign_in(data):
    """Let the user sign in, in a browser window of its own, and return the sign-in the website keeps there."""
    profile = os.path.abspath(os.path.join(data, 'justwatch-browser'))
    print('A separate browser window opens. Sign in to JustWatch there, then close that window.\n'
          'Its sign-in stays in playlist-data\\justwatch-browser on this PC: never share or copy that folder.', flush=True)
    subprocess.run([browser_path(), f'--user-data-dir={profile}', '--no-first-run', '--no-default-browser-check', '--disable-background-mode', SITE + 'br'])
    return read_sign_in(profile)


def read_sign_in(profile):
    from playwright.sync_api import sync_playwright
    with sync_playwright() as play:
        browser = play.chromium.launch_persistent_context(profile, executable_path=browser_path(), headless=True)
        try:
            page = browser.pages[0] if browser.pages else browser.new_page()
            # Only the browser's own storage is needed, so an empty page stands in for the website.
            page.route('**/*', lambda route: route.fulfill(content_type='text/html', body=''))
            page.goto(SITE)
            user = page.evaluate('''async () => {
                const name = 'firebaseLocalStorageDb';
                if (!(await indexedDB.databases()).some(d => d.name === name)) return null;
                const wait = r => new Promise((done, failed) => { r.onsuccess = () => done(r.result); r.onerror = () => failed(r.error); });
                const db = await wait(indexedDB.open(name));
                if (!db.objectStoreNames.contains('firebaseLocalStorage')) return null;
                const all = await wait(db.transaction('firebaseLocalStorage').objectStore('firebaseLocalStorage').getAll());
                const user = all.find(s => String(s.fbase_key).startsWith('firebase:authUser:'));
                // JustWatch also gives visitors an account of their own, without any list.
                return user && { key: user.fbase_key.split(':')[2], refresh: user.value.stsTokenManager.refreshToken, visitor: !!user.value.isAnonymous };
            }''')
        finally:
            browser.close()
    if not user or user.pop('visitor'):
        raise RuntimeError('you were not signed in to JustWatch when the window closed. Nothing was saved')
    return user


def record(node):
    c = node['content']
    ids = c.get('externalIds') or {}
    return {'id': node['id'], 'title': c['title'], 'original': c.get('originalTitle') or '', 'year': c.get('originalReleaseYear') or 0,
            'path': c.get('fullPath') or '', 'tmdbId': ids.get('tmdbId') or '', 'imdbId': ids.get('imdbId') or ''}


def seen(node):
    return bool(node.get('seenlistEntry') or (node.get('seenState') or {}).get('seenEpisodeCount'))


def saved_list(kind, total, titles):
    if len(titles) < total - 5:
        raise RuntimeError(f'JustWatch gave only {len(titles)} of {total} {kind}')
    return {'app': 'plex-balancer-justwatch', 'at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'total': total, kind: list(titles.values())}


def read_movies(ask, pause):
    """The watchlist's movies, by ranges of release years small enough to page through."""
    def page(first, cursor='', years=None):
        filters = {'objectTypes': ['MOVIE'], 'includeTitlesWithoutUrl': True}
        if years:
            filters['releaseYear'] = {'min': years[0], 'max': years[1]}
        time.sleep(pause)
        return ask('GetTitleListV2', MOVIES, {'country': 'BR', 'language': 'en', 'first': first, 'after': cursor, 'filter': filters})['titleListV2']
    movies, ranges = {}, [(1800, 2100)]
    total = page(1)['totalCount']
    while ranges:
        low, high = ranges.pop()
        cursor, answer = '', page(100, '', (low, high))
        if answer['totalCount'] > PAGES_END and low < high:
            middle = (low + high) // 2
            ranges += [(low, middle), (middle + 1, high)]
            continue
        while True:
            for node in (edge['node'] for edge in answer['edges']):
                if node.get('id'):
                    movies[node['id']] = {**record(node), 'seen': seen(node)}
            if not answer['pageInfo']['hasNextPage']:
                break
            if answer['pageInfo']['endCursor'] in (None, '', cursor):
                raise RuntimeError('JustWatch stopped the list halfway')
            cursor = answer['pageInfo']['endCursor']
            answer = page(100, cursor, (low, high))
    # A movie without a release year is in no range: a few may be missing.
    return saved_list('movies', total, movies)


def read_shows(ask, pause):
    shows, cursor = {}, ''
    while True:
        page = ask('GetTVShowTracking', LIST, {'country': 'BR', 'language': 'en', 'viewType': 'NOT_STARTED', 'first': 20, 'cursor': cursor,
                                              'filter': {'includeTitlesWithoutUrl': True}})['tvShowTracking']
        for node in (edge['node'] for edge in page['edges']):
            if not node.get('id'):
                continue
            shows[node['id']] = {**record(node), 'seen': seen(node), 'watchlist': bool(node.get('watchlistEntryV2')), 'tracked': bool(node.get('tvShowTrackingEntry'))}
        if not page['pageInfo']['hasNextPage']:
            break
        if page['pageInfo']['endCursor'] in (None, '', cursor):
            raise RuntimeError('JustWatch stopped the list halfway')
        cursor = page['pageInfo']['endCursor']
        time.sleep(pause)
    return saved_list('shows', page['totalCount'], shows)


def read_popular(ask, kind, pause, brazil=False):
    """The most popular titles in Brazil, most popular first, without those seen, tracked, disliked or on the watchlist.
    With brazil, only titles produced there; "shared" marks those made with other countries, often not Brazilian at all."""
    titles, cursor, filters = {}, '', {'objectTypes': [KINDS[kind]['type']]}
    if brazil:
        filters['productionCountries'] = ['BR']
    for _ in range(BRAZIL_PAGES if brazil else POPULAR_PAGES):
        time.sleep(pause)
        page = ask('GetPopularTitles', POPULAR, {'country': 'BR', 'language': 'en', 'first': 100, 'after': cursor, 'filter': filters})['popularTitles']
        for node in (edge['node'] for edge in page['edges']):
            known = any(node.get(k) for k in ('watchlistEntryV2', 'dislikelistEntry', 'tvShowTrackingEntry'))
            if not known and not seen(node) and re.fullmatch(KINDS[kind]['id'], node.get('id') or ''):
                titles[node['id']] = record(node)
                if brazil:
                    titles[node['id']]['shared'] = len(node['content'].get('productionCountries') or []) > 1
        cursor = page['pageInfo']['endCursor']
        if not page['pageInfo']['hasNextPage'] or not cursor:
            break
    if not titles:
        raise RuntimeError(f"JustWatch gave no {'Brazilian' if brazil else 'popular'} titles")
    return {'app': 'plex-balancer-justwatch', kind: list(titles.values())}


def marked(data, kind):
    """Titles to remove: listed, and "remove" is the newest answer, stored already or still on the page."""
    files = KINDS[kind]
    listed = {s['id'] for s in read_json(os.path.join(data, files['list']), {}).get(kind, [])}
    # A damaged file could hide a change of mind, so its error stops the removal.
    waiting = read_json(os.path.join(data, 'page-changes.json'), {}).get(kind) or []
    review = read_json(os.path.join(data, files['review']), {})
    answers = {c['Id']: c for c in review.get('Choices') or []}
    # The manager stores the page's answers only after this sync, so the new ones are read here.
    for e in sorted(waiting, key=lambda e: str(e['at'])):
        since = answers[e['id']]['At'] if e['id'] in answers else review.get('Applied') or ''
        if str(e['at']) > str(since):
            answers[e['id']] = {'Id': e['id'], 'Title': e.get('title') or e['id'], 'Choice': e['choice'], 'At': e['at']}
    return sorted((c for c in answers.values() if c['Choice'] == 'remove' and c['Id'] in listed and re.fullmatch(files['id'], c['Id'])),
                  key=lambda c: str(c['At']))


def remove(ask, kind, show, pause):
    variables = {'input': {'id': show['Id'], 'state': False}}
    after = ask('SetInWatchlist', WATCHLIST, variables)['setInWatchlistV2']['title']
    if kind == 'shows':
        # A show is in the list when it is tracked or on the watchlist, so both must go.
        time.sleep(pause)
        after = ask('setInTvShowTracking', TRACKING, variables)['setInTvShowTracking']['title']
    if after['id'] != show['Id'] or after.get('tvShowTrackingEntry') or after.get('watchlistEntryV2'):
        raise RuntimeError(f"JustWatch did not remove {show['Title']}")
    time.sleep(pause)


def sync(data, kind, status, preview, ask, pause):
    path = os.path.join(data, KINDS[kind]['list'])
    old = read_json(path, {}).get(kind, [])
    todo = marked(data, kind)
    # The very first removal is a single title, confirmed by the list, before any others.
    batch = todo[:PER_RUN if status.get('Proven') else 1]
    if preview:
        return [f'JustWatch {kind} preview: {len(todo)} marked, {len(batch)} would be removed now.'] + ['  ' + c['Title'] for c in batch]
    gone, problem = [], None
    for show in batch:
        try:
            remove(ask, kind, show, pause)
            gone.append(show)
        except RuntimeError as e:
            problem = e
            break
    new = (read_movies if kind == 'movies' else read_shows)(ask, pause)
    ids = {s['id'] for s in new[kind]}
    back = [c['Title'] for c in gone if c['Id'] in ids]
    if back:
        raise RuntimeError('still on JustWatch after removal: ' + ', '.join(back[:3]))
    expected = len(old) - len(gone)
    if len(ids) * 2 < expected:
        raise RuntimeError(f'JustWatch lists only {len(ids)} {kind}, {expected} were expected; the old list was kept')
    write_text(path, json.dumps(new, ensure_ascii=False, indent=1))
    if gone:
        status['Proven'] = True
        status['Removed'] = status.get('Removed', 0) + len(gone)
    if problem:
        raise problem
    known = {s['id'] for s in old}
    lines = [f"JustWatch synced: {len(ids)} {kind}, {len(gone)} removed, {len(ids - known)} new, {len(todo) - len(gone)} still to remove."] + ['  removed: ' + c['Title'] for c in gone]
    # Only extras for the review: without a new list the older one stays in use.
    for extra, name in (('popular', 'popular'), ('brazil', 'Brazilian')):
        try:
            write_text(os.path.join(data, KINDS[kind][extra]), json.dumps(read_popular(ask, kind, pause, extra == 'brazil'), ensure_ascii=False, indent=1))
        except Exception as e:
            lines.append(f'The {name} {kind} were not updated: {e}'[:300])
    return lines


def plain(title):
    return re.sub(r'\W+', '', re.sub(r'\(\d+\)\s*$', '', title or '')).casefold()


def find_show(ask, tmdb, title):
    page = ask('GetPopularTitles', POPULAR, {'country': 'BR', 'language': 'en', 'first': 20, 'after': '',
                                             'filter': {'objectTypes': ['SHOW'], 'searchQuery': title, 'includeTitlesWithoutUrl': True}})['popularTitles']
    # The title only searches. The TMDb id decides, since many shows share a title.
    return next((edge['node']['id'] for edge in page['edges'] if edge['node'].get('id') and record(edge['node'])['tmdbId'] == tmdb), None)


def find_episode(listed, episode):
    """The episode with the same number, unless its title belongs to one other episode: some shows are numbered differently."""
    same = [e for e in listed if (e['content']['seasonNumber'], e['content']['episodeNumber']) == (episode['Season'], episode['Episode'])]
    title = plain(episode['Title'])
    if title and not any(plain(e['content']['title']) == title for e in same):
        named = [e for e in listed if plain(e['content']['title']) == title]
        if len(named) == 1:
            return named[0]
    return same[0] if len(same) == 1 else None


def mark_watched(data, status, preview, ask, pause, now):
    """Mark each episode watched on Plex once, so one unmarked on JustWatch by hand later stays unmarked."""
    done, shows, absent = set(status.get('Done', [])), status.setdefault('Shows', {}), status.setdefault('Absent', {})
    recent = (now - datetime.timedelta(hours=20)).isoformat()
    waiting = {}
    for e in read_json(os.path.join(data, WATCHED), []):
        # What JustWatch does not have yet is looked for again once a day.
        if e['Id'] not in done and absent.get(e['Id'], '') <= recent:
            waiting.setdefault(e['ShowTmdb'], []).append(e)
    lines, problems = [], []
    for tmdb, episodes in waiting.items():
        name = episodes[0]['Show']
        try:
            if tmdb not in shows:
                found = find_show(ask, tmdb, name)
                time.sleep(pause)
                if found:
                    shows[tmdb] = found
            listed = []
            if tmdb in shows:
                node = ask('GetMarkAsSeenTitleSeasons', EPISODES, {'nodeId': shows[tmdb], 'country': 'BR', 'language': 'en'})['node']
                listed = [e for season in (node or {}).get('seasons') or [] for e in season['episodes']]
                time.sleep(pause)
            pairs = [(e, find_episode(listed, e)) for e in episodes]
            new = {there['id']: e for e, there in pairs if there and not there.get('seenlistEntry')}
            if new and not preview:
                answer = ask('SetInSeenlistBatch', SEEN, {'input': {'items': [{'id': i, 'state': True} for i in new], 'country': 'BR'}})
                confirmed = {t['id'] for t in answer['setInSeenlistBatch']['titles'] if t.get('seenlistEntry')}
                if set(new) - confirmed:
                    raise RuntimeError(f'JustWatch did not mark every episode of {name}')
                time.sleep(pause)
            lines += [f"  {'would mark' if preview else 'marked'}: {name} S{e['Season']:02}E{e['Episode']:02} {e['Title']}" for e in new.values()]
            for e, there in pairs:
                if there:
                    done.add(e['Id'])
                    absent.pop(e['Id'], None)
                else:
                    if e['Id'] not in absent:
                        lines.append(f"  not on JustWatch: {name} S{e['Season']:02}E{e['Episode']:02} {e['Title']}")
                    absent[e['Id']] = now.isoformat()
        except RuntimeError as problem:
            # One show in trouble does not hold back the others, but without JustWatch there is no point in going on.
            problems.append(problem)
            if len(problems) == 3:
                break
    status['Done'] = sorted(done)
    return lines, problems[0] if problems else None


def run_watched(a, ask, pause):
    path = os.path.join(a.data, WATCHED_STATUS)
    now = datetime.datetime.now().replace(microsecond=0)
    status = {}
    try:
        status = read_json(path, {})
        if status.get('Error') and not a.force and not a.preview and now - datetime.datetime.fromisoformat(status['LastAttempt']) < datetime.timedelta(hours=4):
            return 0
        lines, problem = mark_watched(a.data, status, a.preview, ask, pause, now)
    except Exception as e:
        lines, problem = [], e
    if lines:
        print('\n'.join(['Watched episodes, preview:' if a.preview else 'Watched episodes:'] + lines))
    if problem:
        problem = (str(problem) if isinstance(problem, RuntimeError) else f'{type(problem).__name__}: {problem}')[:300]
        print('Marking watched episodes failed: ' + problem)
    if not a.preview:
        status.update(LastAttempt=now.isoformat(), Error=problem or '')
        write_text(path, json.dumps(status, indent=1))
    return 1 if problem else 0


def main(argv=None, open_justwatch=connect, pause=0.4):
    p = argparse.ArgumentParser()
    p.add_argument('--data', required=True)
    p.add_argument('--setup', action='store_true', help='opens a browser window to sign in')
    p.add_argument('--force', action='store_true')
    p.add_argument('--preview', action='store_true')
    p.add_argument('--watched', action='store_true', help='only marks the episodes watched on Plex')
    a = p.parse_args(argv)
    sys.stdout.reconfigure(encoding='utf-8')
    if a.setup:
        try:
            import keyring
            account = sign_in(a.data)

            total = open_justwatch(account)('GetTVShowTracking', LIST, {'country': 'BR', 'language': 'en', 'viewType': 'NOT_STARTED', 'first': 1, 'cursor': '',
                                                                       'filter': {'includeTitlesWithoutUrl': True}})['tvShowTracking']['totalCount']
            keyring.set_password(SERVICE, 'account', json.dumps(account))
            for files in KINDS.values():
                status_path = os.path.join(a.data, files['status'])
                status = read_json(status_path, {})
                write_text(status_path, json.dumps({k: status[k] for k in ('Proven', 'Removed') if k in status} | {'Error': ''}, indent=2))
            watched_path = os.path.join(a.data, WATCHED_STATUS)
            watched = read_json(watched_path, {})
            if watched:
                write_text(watched_path, json.dumps({**watched, 'Error': ''}, indent=1))
            print(f'Done: signed in to JustWatch, {total} shows not started. The hourly run does the rest.')
            return 0
        except Exception as e:
            print(f'Setup failed: {e}' if isinstance(e, RuntimeError) else f'Setup failed: {type(e).__name__}')
            return 1
    signed_in = []

    def ask(*query):
        # One sign-in serves both lists.
        if not signed_in:
            signed_in.append(open_justwatch())
        return signed_in[0](*query)
    if a.watched:
        return run_watched(a, ask, pause)
    return max([run(kind, a, ask, pause) for kind in KINDS])


def run(kind, a, ask, pause):
    status_path = os.path.join(a.data, KINDS[kind]['status'])
    status = read_json(status_path, {})
    now = datetime.datetime.now().replace(microsecond=0)
    try:
        waiting = bool(marked(a.data, kind))
    except (ValueError, KeyError, TypeError, AttributeError):
        waiting = True  # Damaged: let the sync below report it.
    if not a.force and not a.preview and status.get('LastAttempt'):
        # Every run while titles wait, daily otherwise, every few hours while it fails.
        wait = 4 if status.get('Error') else 0 if waiting else 20
        if now - datetime.datetime.fromisoformat(status['LastAttempt']) < datetime.timedelta(hours=wait):
            return 0
    status['LastAttempt'] = now.isoformat()
    code = 0
    try:
        print('\n'.join(sync(a.data, kind, status, a.preview, ask, pause)))
        status.update(LastSuccess=now.isoformat(), Error='')
    except Exception as e:
        status['Error'] = (str(e) if isinstance(e, RuntimeError) else f'{type(e).__name__}: {e}')[:300]
        print(f'JustWatch {kind} sync failed: ' + status['Error'])
        code = 1
    if not a.preview:
        write_text(status_path, json.dumps(status, indent=2))
    return code


if __name__ == '__main__':
    sys.exit(main())
