# Shows LIBRARY-MANAGER.html to the other devices on the home network and saves their changes.
# Started by the scheduled task that page-server.ps1 -Setup creates.
#
# Only the page, its score icons and page-changes.json can be requested. This folder also holds
# config files with tokens, so never replace this with a server that shares the whole folder.
#
# The only file it writes is page-changes.json, the one the page itself writes on this computer.
# There is no password: every device on the network may do that, but other websites may not.
import argparse
import datetime
import email.utils
import gzip
import hashlib
import ipaddress
import json
import os
import re
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ICON = re.compile(r'/playlist-data/icons/([a-z0-9-]+\.svg)')
CHANGES = '/playlist-data/page-changes.json'
LIMIT = 2_000_000
writing = threading.Lock()


def retry(work):
    # The hourly run and the browser replace these files, which blocks them for a moment.
    for attempt in range(10):
        try:
            return work()
        except PermissionError:
            if attempt == 9:
                raise
            time.sleep(0.1)


def is_text(value, longest=300):
    return isinstance(value, str) and 0 < len(value.strip()) and len(value) <= longest and value.isprintable()


def problem(saved):
    """Why this is not a valid page-changes.json, or an empty string."""
    kinds = {
        'changes': {'action': lambda v: v in ('add', 'remove'), 'text': is_text, 'place': lambda v: v in ('top', 'end'),
                    'list': lambda v: v == 'shows', 'by': lambda v: v == 'review'},
        'starwars': {'id': is_text, 'watched': lambda v: isinstance(v, bool)},
    }
    kinds['shows'] = kinds['movies'] = {'id': is_text, 'title': is_text, 'choice': lambda v: v in ('keep', 'remove', 'later', 'clear'),
                                        'next': lambda v: isinstance(v, bool)}
    optional = {'place', 'list', 'by'}
    if not isinstance(saved, dict) or saved.get('app') != 'plex-balancer' or set(saved) != {'app', *kinds}:
        return 'not a changes file'
    # A time in the future would make the sync skip everything that follows it.
    latest = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=5)
    for kind, fields in kinds.items():
        if not isinstance(saved[kind], list):
            return kind + ' is not a list'
        for event in saved[kind]:
            if not isinstance(event, dict) or set(event) - optional - {'at', *fields} or {'at', *fields} - optional - set(event):
                return 'unexpected fields in ' + kind
            if not isinstance(event['at'], str) or not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z', event['at'], re.ASCII):
                return 'bad time in ' + kind
            try:
                if datetime.datetime.fromisoformat(event['at']) > latest:
                    return 'time in the future in ' + kind
            except ValueError:
                return 'bad time in ' + kind
            for name, valid in fields.items():
                if name in event and not (isinstance(event[name], (str, bool)) and valid(event[name])):
                    return f'bad {name} in {kind}'
    return ''


class Handler(BaseHTTPRequestHandler):
    timeout = 30

    def trusted(self):
        # Another website could point its own name at this computer; real visits use the
        # address, or the name of the computer.
        host = self.headers.get('Host', '')
        name = re.sub(r':\d+$', '', host).strip('[]').lower()
        try:
            ipaddress.ip_address(name)
        except ValueError:
            if '.' in name.removesuffix('.local'):
                return False
        return self.headers.get('Origin') in (None, 'http://' + host)

    def changes(self):
        try:
            return retry((self.server.root / 'playlist-data' / 'page-changes.json').read_bytes)
        except FileNotFoundError:
            return b''

    def version(self, body):
        return '"' + hashlib.sha256(body).hexdigest() + '"'

    def reply(self, code, body=b'', headers=()):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def do_POST(self):
        if self.path != CHANGES:
            return self.send_error(404)
        if not self.trusted():
            return self.send_error(403)
        # Together with If-Match, a type that a form on another website cannot send.
        if self.headers.get('Content-Type', '').split(';')[0].strip() != 'application/json':
            return self.send_error(415)
        length = self.headers.get('Content-Length', '')
        if not re.fullmatch('[0-9]{1,9}', length):
            return self.send_error(411)
        if int(length) > LIMIT:
            return self.send_error(413)
        body = self.rfile.read(int(length))
        if not self.headers.get('If-Match'):
            return self.send_error(428)
        try:
            wrong = problem(json.loads(body.decode('utf-8')))
        except (ValueError, RecursionError):
            wrong = 'not JSON'
        if wrong:
            return self.send_error(400, wrong)
        path = self.server.root / 'playlist-data' / 'page-changes.json'
        tmp = path.with_name(f'{path.name}.{uuid.uuid4().hex}.tmp')
        try:
            with writing:
                # Someone else saved since this page read the file: it must merge again.
                if self.version(self.changes()) != self.headers['If-Match']:
                    return self.reply(412)
                tmp.write_bytes(body)
                retry(lambda: os.replace(tmp, path))
        except OSError:
            return self.send_error(503)
        finally:
            tmp.unlink(missing_ok=True)
        self.reply(204)

    def find(self):
        path = self.path.split('?', 1)[0]
        if path in ('/', '/LIBRARY-MANAGER.html'):
            return self.server.root / 'LIBRARY-MANAGER.html', 'text/html; charset=utf-8', 'no-cache'
        icon = ICON.fullmatch(path)
        if icon:
            return self.server.root / 'playlist-data' / 'icons' / icon[1], 'image/svg+xml', 'max-age=86400'
        return None

    def do_GET(self):
        if not self.trusted():
            return self.send_error(403)
        if self.path == CHANGES:
            try:
                body = self.changes()
            except OSError:
                return self.send_error(503)
            return self.reply(200, body, [('ETag', self.version(body)), ('X-Now', str(int(time.time() * 1000)))])
        found = self.find()
        if not found:
            return self.send_error(404)
        file, kind, cache = found
        # The hourly run replaces the page, so it can be briefly unavailable.
        for attempt in range(5):
            try:
                changed = file.stat().st_mtime
                body = file.read_bytes()
                break
            except OSError:
                if not file.exists() and attempt == 4:
                    return self.send_error(404)
                time.sleep(0.2)
        else:
            return self.send_error(503)
        zipped = 'gzip' in self.headers.get('Accept-Encoding', '')
        if zipped:
            body = gzip.compress(body, 5)
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', cache)
        # An open page compares this with its own, to know when there is a new one.
        self.send_header('Last-Modified', email.utils.formatdate(changed, usegmt=True))
        self.send_header('Vary', 'Accept-Encoding')
        self.send_header('X-Content-Type-Options', 'nosniff')
        if zipped:
            self.send_header('Content-Encoding', 'gzip')
        self.end_headers()
        if self.command == 'GET':
            self.wfile.write(body)

    do_HEAD = do_GET

    def log_message(self, *args):
        pass  # pythonw has no console to write to


class Server(ThreadingHTTPServer):
    # On Windows, address reuse would let two servers share the port.
    allow_reuse_address = False
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # a device that disconnects midway is not a problem


if __name__ == '__main__':
    options = argparse.ArgumentParser()
    options.add_argument('--root', type=Path, default=Path(__file__).resolve().parent)
    options.add_argument('--bind', default='0.0.0.0')
    options.add_argument('--port', type=int, default=8090)
    chosen = options.parse_args()
    server = Server((chosen.bind, chosen.port), Handler)
    server.root = chosen.root
    server.serve_forever()
