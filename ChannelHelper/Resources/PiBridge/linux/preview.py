#!/usr/bin/python3 -I
"""Issue temporary media links via a private user socket, serve only on loopback."""

import json
import os
import re
import secrets
import socket
import socketserver
import stat
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = 18943
CONTROL = Path(f'/run/user/{os.getuid()}/pi-preview/control')
CONFIG = Path.home() / '.config/pi-preview/roots.txt'
TYPES = {
    '.mp4': 'video/mp4', '.webm': 'video/webm', '.pdf': 'application/pdf',
    '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
    '.webp': 'image/webp', '.gif': 'image/gif',
}
# Only the control thread adds or expires grants. HTTP threads only look them up.
grants = {}


def allowed(path):
    if path.suffix.lower() not in TYPES:
        return False
    # Only private clipboard uploads, never arbitrary files under /tmp.
    if path.parent == Path(f'/tmp/pi-clipboard-{os.getuid()}'):
        folder = path.parent.lstat()
        info = path.lstat()
        return (
            re.fullmatch(r'tmp[a-zA-Z0-9_-]+\.png', path.name) is not None
            and stat.S_ISDIR(folder.st_mode) and stat.S_IMODE(folder.st_mode) == 0o700
            and stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
            and info.st_uid == folder.st_uid == os.getuid() and info.st_nlink == 1
        )
    for line in CONFIG.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        root = Path(line).expanduser()
        if root.is_absolute() and root == root.resolve() and path.is_relative_to(root):
            return True
    return False


class Issuer(socketserver.StreamRequestHandler):
    def handle(self):
        now = time.monotonic()
        for key, (expiry, *_) in list(grants.items()):
            if expiry <= now:
                del grants[key]
        result = []
        for label, name in json.loads(self.rfile.readline()):
            try:
                path = Path(name).resolve(strict=True)
                if not allowed(path):
                    continue
                info = path.stat()
                if not stat.S_ISREG(info.st_mode) or not os.access(path, os.R_OK):
                    continue
            except (OSError, RuntimeError, ValueError):
                continue
            key = '/' + secrets.token_urlsafe(24) + path.suffix.lower()
            grants[key] = (now + 86400, path, info)
            result.append({'path': label, 'url': f'http://127.0.0.1:{PORT}{key}'})
        self.wfile.write(json.dumps(result).encode())


class Media(BaseHTTPRequestHandler):
    timeout = 30

    def log_message(self, *args):
        pass  # Never put access tokens in the journal.

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        if self.path == '/':
            payload = b'Pi media preview is ready. Use /preview in Pi.'
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Content-Length', str(len(payload)))
            self.end_headers()
            if self.command == 'GET':
                self.wfile.write(payload)
            return
        grant = grants.get(self.path)
        if not grant or grant[0] <= time.monotonic():
            return self.send_error(404)
        _, path, info = grant
        try:
            if path.resolve(strict=True) != path or not allowed(path):
                return self.send_error(404)
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except (OSError, RuntimeError):
            return self.send_error(404)
        with os.fdopen(fd, 'rb') as stream:
            current = os.fstat(fd)
            if not os.path.samestat(info, current) or info.st_ctime_ns != current.st_ctime_ns:
                return self.send_error(404)
            try:
                self.serve_file(stream, info.st_size, TYPES[path.suffix.lower()])
            except (ConnectionError, TimeoutError):
                pass  # Browser cancelled a seek.

    def serve_file(self, stream, size, mime):
        start, end = 0, size - 1
        match = re.fullmatch(r'bytes=([0-9]{0,20})-([0-9]{0,20})', self.headers.get('Range', ''))
        if match:
            left, right = match.groups()
            if left:
                start = int(left)
                if right:
                    end = min(end, int(right))
            else:
                start = max(0, size - int(right or 0))
            if start > end:
                self.send_response(416)
                self.send_header('Content-Range', f'bytes */{size}')
                self.end_headers()
                return
        self.send_response(206 if match else 200)
        if match:
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Cache-Control', 'private, no-store')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Content-Type', mime)
        count = end - start + 1
        self.send_header('Content-Length', str(count))
        self.end_headers()
        if self.command == 'GET' and count:
            self.connection.sendfile(stream, start, count)


if __name__ == '__main__':
    if sys.argv[1:] == ['--serve']:
        with ThreadingHTTPServer(('127.0.0.1', PORT), Media) as http:
            CONTROL.unlink(missing_ok=True)
            with socketserver.UnixStreamServer(str(CONTROL), Issuer) as issuer:
                threading.Thread(target=issuer.serve_forever, daemon=True).start()
                http.serve_forever()
    else:
        files = [(p, str(Path(p).absolute())) for p in sys.argv[1:]]
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(8)
            client.connect(str(CONTROL))
            client.sendall(json.dumps(files).encode() + b'\n')
            sys.stdout.buffer.write(client.makefile('rb').read())
