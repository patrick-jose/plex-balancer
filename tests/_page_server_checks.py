# Starts page_server.py on a free port of this PC and opens the page in separate browser profiles.
import datetime, http.client, json, os, sys, threading
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import keep_sync, page_server
from playwright.sync_api import sync_playwright

tmp = sys.argv[1]
data = os.path.join(tmp, 'playlist-data')
changes = os.path.join(data, 'page-changes.json')
EMPTY = dict(app='plex-balancer', changes=[], shows=[], movies=[dict(at='2026-01-01T09:00:00.000Z', id='tm1', choice='keep')], starwars=[])


def save(value):
    with open(changes, 'w', encoding='utf-8') as f:
        json.dump(value, f)


def saved(kind='changes'):
    with open(changes, encoding='utf-8') as f:
        return json.load(f)[kind]


save(EMPTY)
with open(os.path.join(data, 'icons', 'critics-fresh.svg'), 'w') as f: f.write('<svg xmlns="http://www.w3.org/2000/svg"/>')
with open(os.path.join(data, 'state.json'), 'w') as f: f.write('{}')
server = page_server.Server(('127.0.0.1', 0), os.path.join(tmp, 'LIBRARY-MISSING.html'), data)
port = server.server_port
threading.Thread(target=server.serve_forever, daemon=True).start()
own = f'127.0.0.1:{port}'


def ask(method, path, body=None, **headers):
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
    c.request(method, path, body, {'Host': own, **{k.replace('_', '-'): v for k, v in headers.items()}})
    r = c.getresponse()
    r.read()
    c.close()
    return r.status, r.headers.get('ETag')


def put(value, **headers):
    body = value if isinstance(value, str) else json.dumps(value)
    return ask('PUT', '/changes', body, **{'Origin': 'http://' + own, 'If_Match': ask('GET', '/changes')[1], **headers})[0]


result = {}
result['served'] = [ask('GET', p)[0] for p in ('/', '/LIBRARY-MISSING.html', '/playlist-data/icons/critics-fresh.svg', '/changes')] == [200] * 4
result['private'] = all(ask('GET', p)[0] == 404 for p in ('/playlist-data/state.json', '/config.json', '/playlist-data/icons/../state.json', '/playlist-data/icons/..%5cstate.json', '/playlist-data/', '//config.json'))
result['foreign'] = (ask('GET', '/changes', Host='evil.example')[0], put(EMPTY, Origin='http://evil.example'), put(EMPTY, Origin='null')) == (403, 403, 403)
soon = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=1)).strftime('%Y-%m-%dT%H:%M:%S.000Z')
bad = ['{broken', '[]', dict(EMPTY, app='other'), dict(EMPTY, other=[]), dict(EMPTY, changes=[dict(at=soon, action='add', text='x')]),
       dict(EMPTY, changes=[dict(at='2026-01-01T11:00:00.000Z', action='add', text='x' * 501)]), dict(EMPTY, shows=[dict(at='2026-01-01T11:00:00.000Z', choice='keep')])]
result['refused'] = [put(b) for b in bad] == [400] * len(bad) and put('x', Content_Length='99999999') == 413 and saved('movies') == EMPTY['movies']
result['outdated'] = put(EMPTY, If_Match='"old"') == 412

with sync_playwright() as play:
    browser = play.chromium.launch(executable_path=keep_sync.browser_path(), headless=True)
    errors = []

    def device():
        page = browser.new_context().new_page()
        page.on('pageerror', lambda e: errors.append(str(e)))
        page.goto(f'http://{own}/')
        settle(page)
        return page

    def settle(page):
        page.wait_for_load_state('networkidle')
        page.wait_for_timeout(300)

    def drop(page, name):
        page.locator(f'[data-note="{name}"]:not(.gone) .drop, .cards [aria-label="Remove: {name}"]').first.click()
        settle(page)

    def texts(): return sorted(c['text'] for c in saved())
    def gone(page, name): return page.locator(f'[data-note="{name}"].gone').count() == 1

    pc, phone = device(), device()
    drop(pc, 'Alpha')
    drop(phone, 'Bravo')
    result['both'] = texts() == ['Alpha', 'Bravo']
    phone.locator('#pending [aria-label="Undo: Bravo"]').click()
    settle(phone)
    result['undo'] = texts() == ['Alpha'] and gone(phone, 'Alpha') and not gone(phone, 'Bravo')
    drop(phone, 'Charlie')
    pc.reload()
    settle(pc)
    result['seen'] = gone(pc, 'Charlie') and gone(pc, 'Alpha') and not gone(pc, 'Bravo')

    for page, choice in ((pc, 'keep'), (phone, 'remove')):
        page.locator(f'#review [data-review]:not([hidden]) [data-choice={choice}]').click()
        settle(page)
    answers = saved('shows')
    # Both started on the same card, so the later answer counts; the next card adds a second title.
    pc.reload()
    settle(pc)
    pc.locator('#review [data-review]:not([hidden]) [data-choice=keep]').click()
    settle(pc)
    result['review'] = [a['choice'] for a in answers] == ['remove'] and [a['choice'] for a in saved('shows')] == ['remove', 'keep']
    result['untouched'] = saved('movies') == EMPTY['movies']

    # A clock a year ahead, then one a year behind.
    fine = True
    for years in (1, -1):
        page = browser.new_context().new_page()
        page.add_init_script(f'const real = Date.now; Date.now = () => real() + {years} * 31536000000; const D = Date; Date = class extends D {{ constructor(...a) {{ super(...(a.length ? a : [D.now()])); }} }};')
        page.goto(f'http://{own}/')
        settle(page)
        name = f'Clock {years}'
        page.fill('#add', name)
        page.click('#adder [value=end]')
        settle(page)
        found = [c for c in saved() if c['text'] == name]
        off = abs((datetime.datetime.fromisoformat(found[0]['at'].replace('Z', '+00:00')) - datetime.datetime.now(datetime.timezone.utc)).total_seconds()) if found else 999
        fine = fine and len(found) == 1 and off < 60
    result['clock'] = fine

    phone.context.set_offline(True)
    phone.locator('.cards [aria-label="Remove: Delta"]').click()
    phone.wait_for_timeout(500)
    waited = 'Delta' not in texts() and phone.locator('#unsaved').is_visible()
    phone.context.set_offline(False)
    phone.locator('#unsaved button').click()
    settle(phone)
    result['offline'] = waited and 'Delta' in texts() and not phone.locator('#unsaved').is_visible()

    # keep_sync.py empties the list; a page still open must not write it back.
    save(dict(EMPTY, shows=saved('shows')))
    drop(phone, 'Bravo')
    result['applied'] = texts() == ['Bravo']
    result['errors'] = not errors
    browser.close()
server.shutdown()
print(json.dumps(result))
