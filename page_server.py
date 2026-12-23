"""Serves the download page to the devices on the home network. Set up through page-server.ps1.

Only the page, its icons and the changes file can be reached, and only from local addresses.
There is no password: anyone on the network can add, remove and review, like on this PC.
"""
import argparse, datetime, hashlib, http.server, ipaddress, json, os, re, socket, threading, time, uuid

ROOT = os.path.dirname(os.path.abspath(__file__))
KINDS = ('changes', 'shows', 'movies', 'starwars')
AT = re.compile(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z')
ICON = re.compile(r'/playlist-data/icons/([\w-]+(?:\.[\w-]+)*\.(png|svg|ico|webp|jpg))')
TYPES = {'png': 'image/png', 'svg': 'image/svg+xml', 'ico': 'image/x-icon', 'webp': 'image/webp', 'jpg': 'image/jpeg'}
LIMIT = 2_000_000
lock = threading.Lock()


def patient(work):
    """The hourly run replaces these files; Windows refuses access for a moment meanwhile."""
    for attempt in range(15):
        try:
            return work()
        except PermissionError:
            if attempt == 14:
                raise
            time.sleep(0.2)


def read(path):
    def work():
        with open(path, 'rb') as f:
            return f.read()
    return patient(work)


def tag(raw):
    return '"' + hashlib.sha256(raw).hexdigest()[:32] + '"'


def entries(raw):
    try:
        saved = json.loads(raw.decode('utf-8-sig'))
        return {json.dumps(e, sort_keys=True) for kind in KINDS for e in saved.get(kind) or []}
    except (ValueError, AttributeError, TypeError):
        return set()


def acceptable(value, old):
    """Whether the page could have written this. A time in the future would hide every later answer."""
    if not isinstance(value, dict) or value.get('app') != 'plex-balancer' or set(value) - {'app', *KINDS}:
        return False
    latest = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=5)).strftime('%Y-%m-%dT%H:%M:%S.000Z')
    for kind in KINDS:
        rows = value.get(kind, [])
        if not isinstance(rows, list):
            return False
        for e in rows:
            if not isinstance(e, dict):
                return False
            if json.dumps(e, sort_keys=True) in old:
                continue
            if not AT.fullmatch(str(e.get('at'))) or e['at'] > latest:
                return False
            if not all(isinstance(v, (str, bool)) and len(str(v)) <= 500 for v in e.values()):
                return False
            if not e.get('text' if kind == 'changes' else 'id'):
                return False
    return True


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'plex-balancer'
    sys_version = ''
    timeout = 30

    def log_message(self, *args):
        pass

    def answer(self, status, body=b'', kind='text/plain; charset=utf-8', **headers):
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('X-Frame-Options', 'DENY')
        self.send_header('Referrer-Policy', 'no-referrer')
        headers.setdefault('Cache_Control', 'no-store')
        for name, value in headers.items():
            self.send_header(name.replace('_', '-'), value)
        if status >= 400:
            self.close_connection = True
            self.send_header('Connection', 'close')
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def allowed(self):
        who = ipaddress.ip_address(self.client_address[0])
        # Another website could point its own name at this PC, so only our own names are answered.
        name = re.sub(r':\d+$', '', self.headers.get('Host', '')).lower()
        mine = socket.gethostname().lower()
        try:
            known = bool(ipaddress.ip_address(name))
        except ValueError:
            known = name in ('localhost', mine) or name.startswith(mine + '.')
        if (who.is_private or who.is_loopback) and known:
            return True
        self.answer(403, b'Not allowed.')
        return False

    def do_GET(self):
        if not self.allowed():
            return
        path = self.path.split('?')[0]
        icon = ICON.fullmatch(path)
        try:
            if path in ('/', '/LIBRARY-MISSING.html'):
                self.answer(200, read(self.server.page), 'text/html; charset=utf-8')
            elif path == '/changes':
                raw = read(self.server.changes)
                self.answer(200, raw, 'application/json; charset=utf-8', ETag=tag(raw), X_Now=str(int(time.time() * 1000)))
            elif icon:
                self.answer(200, read(os.path.join(self.server.icons, icon[1])), TYPES[icon[2]], Cache_Control='max-age=86400')
            else:
                self.answer(404, b'Not found.')
        except FileNotFoundError:
            self.answer(404, b'Not found.')
        except PermissionError:
            self.answer(503, b'Busy, try again.')

    do_HEAD = do_GET

    def do_PUT(self):
        if not self.allowed():
            return
        # Only the page itself may write, never another website open in the same browser.
        if self.path != '/changes' or self.headers.get('Origin') != 'http://' + self.headers.get('Host', ''):
            return self.answer(403, b'Not allowed.')
        size = self.headers.get('Content-Length', '')
        if not size.isdigit() or int(size) > LIMIT:
            return self.answer(413, b'Too large.')
        body = self.rfile.read(int(size))
        with lock:
            try:
                old = read(self.server.changes)
            except FileNotFoundError:
                return self.answer(404, b'Not found.')
            # Someone else saved since this device last read the file: it merges and tries again.
            if self.headers.get('If-Match') != tag(old):
                return self.answer(412, b'Changed meanwhile.')
            try:
                value = json.loads(body)
            except ValueError:
                value = None
            if not acceptable(value, entries(old)):
                return self.answer(400, b'Not valid.')
            text = (json.dumps(value, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
            tmp = f'{self.server.changes}.{uuid.uuid4().hex}.tmp'
            try:
                with open(tmp, 'wb') as f:
                    f.write(text)
                patient(lambda: os.replace(tmp, self.server.changes))
            finally:
                if os.path.exists(tmp):
                    os.remove(tmp)
        self.answer(200)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    # On Windows, reuse would let a second copy listen on the same port.
    allow_reuse_address = False

    def __init__(self, address, page, data):
        super().__init__(address, Handler)
        self.page = page
        self.changes = os.path.join(data, 'page-changes.json')
        self.icons = os.path.join(data, 'icons')

    def handle_error(self, request, client_address):
        pass  # A phone that leaves the network halfway is not worth a message.


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--port', type=int, default=8787)
    p.add_argument('--address', default='0.0.0.0')
    p.add_argument('--page', default=os.path.join(ROOT, 'LIBRARY-MISSING.html'))
    p.add_argument('--data', default=os.path.join(ROOT, 'playlist-data'))
    a = p.parse_args()
    Server((a.address, a.port), a.page, a.data).serve_forever()
