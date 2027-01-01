"""Two-origin fixture server for the Offstage harness. Python stdlib only.

Run through serve.zsh. Serves pages/ on two origins that differ only in host
name (127.0.0.1 and localhost), so they are cross-origin and cookie-isolated.
"""
import base64
import collections
import hashlib
import hmac
import json
import secrets
import select
import socket
import struct
import sys
import time
import wave
import io
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, urlparse

PAGES = Path(__file__).resolve().parent / "pages"
CREDS = Path(__file__).resolve().parent / "creds.json"
MARKS = []  # (tag, name, value) rows from /api/mark, so a page can leave a trace that survives navigation
MARKS_LOCK = threading.Lock()
TOKEN = "tok_offstage_fixture_0001"
SESSION = "sess_offstage_fixture_0001"
MIME = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
        ".css": "text/css; charset=utf-8", ".json": "application/json"}


def totp_code(spec, at):
    """The RFC 6238 code of a creds.json `totp` entry ({secret, algorithm, digits, period}) at the Unix time `at`."""
    secret = spec["secret"].upper().replace(" ", "")
    key = base64.b32decode(secret + "=" * (-len(secret) % 8))
    counter = int(at // int(spec.get("period", 30)))
    digest = hmac.new(key, counter.to_bytes(8, "big"), getattr(hashlib, spec.get("algorithm", "SHA1").lower())).digest()
    offset = digest[-1] & 0x0F
    number = int.from_bytes(digest[offset:offset + 4], "big") & 0x7FFFFFFF
    return str(number % 10 ** int(spec.get("digits", 6))).zfill(int(spec.get("digits", 6)))


class OpenRequests:
    """Every request's start and end as the server saw them, for the settle measurement (ofs-1t4.4): the
    engine's in-flight count must never read 0 while this server holds a request open. Paths only, no
    queries. A delayed or held request whose client closes the connection first (a page that navigated
    away; WebKit drops the connection) ends then, marked "abandoned". /api/open-requests reads it and is
    not itself recorded."""

    def __init__(self, limit=20000):
        self.lock = threading.Lock()
        self.events = collections.deque(maxlen=limit)  # (epoch ms, +1 or -1, method, path)
        self.open = 0
        self.dropped = 0

    def change(self, delta, method, path, abandoned=False):
        with self.lock:
            self.open += delta
            if len(self.events) == self.events.maxlen:
                self.dropped += 1
            self.events.append((round(time.time() * 1000, 1), delta, method, path, abandoned))

    def report(self, since=None):
        with self.lock:
            events = [e for e in self.events if since is None or e[0] >= since]
            rows = []
            for t, d, m, p, abandoned in events:
                row = {"t": t, "d": d, "method": m, "path": p}
                if abandoned:
                    row["abandoned"] = True
                rows.append(row)
            return {"open": self.open, "dropped": self.dropped, "events": rows}

    def clear(self):
        with self.lock:
            self.events.clear()
            self.dropped = 0


OPEN_REQUESTS = OpenRequests()


def tone_wav() -> bytes:
    """One second of a quiet 440 Hz tone, so audio playback has real media."""
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(8000)
        frames = b"".join(struct.pack("<h", int(2000 * ((i * 440 // 8) % 2 * 2 - 1))) for i in range(8000))
        out.writeframes(frames)
    return buffer.getvalue()


# Spike 7's fake cookie login (pages/cookie-login.html). One login sets the same session id in
# a session-only cookie (fx_session) and a 30-day cookie (fx_persist), so one login shows which
# kind survives each unload tier. Logout and rotation invalidate ids on the server, as real
# sites do, so a stale cookie in another session reads as signed out.
AUTH_SESSIONS = {}  # session id -> {"user": str, "generation": int}
AUTH_LOCK = threading.Lock()
AUTH_COOKIES = {"fx_session": "", "fx_persist": "; Max-Age=2592000"}


def auth_cookie_headers(session_id):
    """Set-Cookie headers for both cookies; an empty id expires them."""
    headers = []
    for name, lifetime in AUTH_COOKIES.items():
        lifetime = "; Max-Age=0" if not session_id else lifetime
        headers.append(("Set-Cookie", f"{name}={session_id}; Path=/; HttpOnly; SameSite=Lax{lifetime}"))
    return headers


def handle_auth(handler, route, body):
    """/auth/whoami and /auth/reset (GET); /auth/login, /auth/logout, /auth/rotate (POST, so a
    body, possibly empty). A GET has body None."""
    if (body is None) != (route in ("/auth/whoami", "/auth/reset")):
        return handler.send_json(405, {"ok": False, "error": "wrong method"})
    cookies = handler.cookies()
    with AUTH_LOCK:
        valid = {name: cookies.get(name) in AUTH_SESSIONS for name in AUTH_COOKIES}
        current = next((cookies[name] for name in AUTH_COOKIES if valid[name]), None)
        if route == "/auth/whoami":
            record = AUTH_SESSIONS.get(current, {})
            present = {name: name in cookies for name in AUTH_COOKIES}
            return handler.send_json(200, {"signedIn": current is not None, "user": record.get("user"),
                                           "generation": record.get("generation"), "valid": valid, "present": present})
        if route == "/auth/reset":
            AUTH_SESSIONS.clear()
            return handler.send_json(200, {"reset": True})
        if route == "/auth/login":
            creds = json.loads(body or b"{}")
            if creds.get("username") != "fixture-user" or creds.get("password") != "correct horse":
                return handler.send_json(401, {"ok": False})
            session_id = secrets.token_hex(12)
            AUTH_SESSIONS[session_id] = {"user": "fixture-user", "generation": 1}
            return handler.send_json(200, {"ok": True, "generation": 1}, auth_cookie_headers(session_id))
        if route == "/auth/logout":
            for name in AUTH_COOKIES:
                AUTH_SESSIONS.pop(cookies.get(name), None)
            return handler.send_json(200, {"ok": True}, auth_cookie_headers(""))
        if route == "/auth/rotate" and current:
            record = AUTH_SESSIONS.pop(current)
            session_id = secrets.token_hex(12)
            AUTH_SESSIONS[session_id] = {"user": record["user"], "generation": record["generation"] + 1}
            return handler.send_json(200, {"ok": True, "generation": record["generation"] + 1},
                                     auth_cookie_headers(session_id))
    return handler.send_json(401 if route == "/auth/rotate" else 404, {"ok": False})


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    origins: list = []

    def log_message(self, *args):
        pass

    def send_body(self, status, body, ctype, headers=()):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, status, payload, headers=()):
        self.send_body(status, json.dumps(payload).encode(), "application/json", headers)

    def cookies(self):
        pairs = (p.strip().partition("=") for p in self.headers.get("Cookie", "").split(";") if p.strip())
        return {k: v for k, _, v in pairs}

    def authorized(self):
        bearer = self.headers.get("Authorization", "") == f"Bearer {TOKEN}"
        return bearer or self.cookies().get("sid") == SESSION

    def tracked(self, method, handler):
        """Runs one request's handler between its start and end in the open-request log."""
        path = urlparse(self.path).path
        if path.startswith("/api/open-requests"):
            return handler()
        self.abandoned = False
        OPEN_REQUESTS.change(+1, method, path)
        try:
            return handler()
        finally:
            OPEN_REQUESTS.change(-1, method, path, self.abandoned)

    def wait_unless_abandoned(self, seconds):
        """Sleeps up to `seconds` and returns False, or returns True as soon as the client closes the
        connection: it gave the request up, so the request ends there and gets no answer."""
        deadline = time.monotonic() + seconds
        while (remaining := deadline - time.monotonic()) > 0:
            readable, _, _ = select.select([self.connection], [], [], remaining)
            if not readable:
                break
            try:
                closed = self.connection.recv(1, socket.MSG_PEEK) == b""
            except OSError:
                closed = True
            if closed:
                self.abandoned = True
                self.close_connection = True
                return True
            # Bytes from the client (its next request): stop watching and sleep the rest.
            time.sleep(max(0.0, deadline - time.monotonic()))
            break
        return False

    def do_GET(self):
        return self.tracked("GET", self.route_get)

    def do_POST(self):
        return self.tracked("POST", self.route_post)

    def route_get(self):
        url = urlparse(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        route = url.path
        if route == "/fixture-config.js":
            config = {"origins": self.origins, "self": f"http://{self.headers.get('Host')}"}
            return self.send_body(200, f"window.__fixtureConfig = {json.dumps(config)};".encode(), MIME[".js"])
        if route.startswith("/auth/"):
            return handle_auth(self, route, None)
        if route == "/api/token":
            return self.send_json(200, {"token": TOKEN, "issued_for": self.headers.get("Host"), "expires_in": 3600})
        if route == "/api/whoami":
            if not self.authorized():
                return self.send_json(401, {"error": "unauthorized"})
            return self.send_json(200, {"user": "fixture-user", "host": self.headers.get("Host")})
        if route == "/api/bearer-echo":
            # The requests tool's header replay (ofs-5uz.35): answers only the fixture bearer token, and echoes it with no
            # token name or scheme word before it, so only the reply's own redaction of the replayed value can hide it.
            if self.headers.get("Authorization", "") != f"Bearer {TOKEN}":
                return self.send_json(401, {"error": "unauthorized"})
            echo = f"fx-bearer-echo seen credentials: {TOKEN}; client: {self.headers.get('X-Fx-Client', 'none')}"
            return self.send_body(200, echo.encode(), "text/plain; charset=utf-8")
        if route == "/api/mark":
            return self.record_mark(query)
        if route == "/api/marks-clear":
            with MARKS_LOCK:
                MARKS[:] = [m for m in MARKS if m["tag"] != query.get("tag", "")]
            return self.send_body(204, b"", "text/plain")
        if route == "/api/marks":
            with MARKS_LOCK:
                rows = [m for m in MARKS if m["tag"] == query.get("tag", "")]
            return self.send_json(200, rows)
        if route == "/api/open-requests":
            since = float(query["since"]) if query.get("since") else None
            return self.send_json(200, OPEN_REQUESTS.report(since))
        if route == "/api/hold":
            # A long poll: answers after ?ms= (default 30 s, at most 120 s), so a settle wait reaches its cap and
            # says why. Holds one handler thread for that long, or until the client gives up.
            if self.wait_unless_abandoned(min(int(query.get("ms", "30000")), 120000) / 1000):
                return None
            return self.send_json(200, {"held_ms": int(query.get("ms", "30000"))})
        if route == "/api/delay":
            if self.wait_unless_abandoned(int(query.get("ms", "500")) / 1000):
                return None
            return self.send_json(200, {"delayed_ms": int(query.get("ms", "500")), "tag": query.get("tag")})
        if route == "/api/set-cookie":
            cookie = f"{query.get('name', 'fixture')}={query.get('value', '1')}; Path=/; SameSite=Lax"
            if query.get("max_age", "").isdigit():  # a persistent cookie; without it, a session cookie
                cookie += f"; Max-Age={query['max_age']}"
            return self.send_json(200, {"set": cookie}, [("Set-Cookie", cookie)])
        if route == "/api/cookies":
            return self.send_json(200, {"cookies": self.cookies()})
        if route == "/download/report.txt":
            return self.send_body(200, b"offstage fixture download\n", "text/plain",
                                  [("Content-Disposition", 'attachment; filename="fixture-report.txt"')])
        if route == "/media/tone.wav":
            return self.send_body(200, tone_wav(), "audio/wav")
        if route == "/oauth/authorize":
            target = f"{query.get('redirect_uri', '/')}?code=authcode_fixture_1&state={query.get('state', '')}"
            return self.send_body(302, b"", "text/plain", [("Location", target)])
        if route == "/redirect":
            return self.send_redirect_hop(query)
        return self.serve_page(route)

    def send_redirect_hop(self, query):
        """/redirect?hops=N&to=/path answers 302 to itself with N-1 hops left, then to /path."""
        hops = int(query.get("hops", "1"))
        destination = query.get("to", "/nav-target.html")
        target = destination if hops <= 1 else f"/redirect?hops={hops - 1}&to={quote(destination, safe='')}"
        self.send_body(302, b"", "text/plain", [("Location", target)])

    def record_mark(self, query):
        with MARKS_LOCK:
            MARKS.append({"tag": query.get("tag", ""), "name": query.get("name", ""), "value": query.get("v", ""),
                          "t": round(time.time() * 1000)})
        self.send_body(204, b"", "text/plain")

    def route_post(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length else b""
        if urlparse(self.path).path == "/api/open-requests/clear":
            # POST only, so no page load or prefetch can empty the log by accident.
            OPEN_REQUESTS.clear()
            return self.send_json(200, {"cleared": True})
        if urlparse(self.path).path.startswith("/auth/"):
            return handle_auth(self, urlparse(self.path).path, body)
        if urlparse(self.path).path == "/api/mark":
            query = {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()}
            return self.record_mark(query)
        if urlparse(self.path).path == "/api/sign-in":
            return self.check_sign_in(body)
        if urlparse(self.path).path == "/api/totp-check":
            return self.check_totp(body)
        if urlparse(self.path).path == "/api/login":
            creds = json.loads(body or b"{}")
            if creds.get("username") == "fixture-user" and creds.get("password") == "correct horse":
                cookies = [("Set-Cookie", f"sid={SESSION}; Path=/; HttpOnly; SameSite=Lax"),
                           ("Set-Cookie", "logged_in=1; Path=/; SameSite=Lax")]
                return self.send_json(200, {"ok": True, "token": TOKEN}, cookies)
            return self.send_json(401, {"ok": False})
        self.send_json(404, {"error": "not found"})

    def check_sign_in(self, body):
        """/api/sign-in, POST JSON {username, password}, for sign-in.html (ofs-57v.8): the id of the creds.json item whose
        username and password both match, as the fixture provider names it (fixture/<id>), or null for other values (a
        provider whose items are not in creds.json, such as an attended 1Password run's); 400 when either is empty. The
        values are compared, never echoed or logged."""
        try:
            sent = json.loads(body or b"{}")
        except ValueError:
            return self.send_json(400, {"ok": False})
        username, password = str(sent.get("username") or ""), str(sent.get("password") or "")
        if not username or not password:
            return self.send_json(400, {"ok": False})
        try:
            items = json.loads(CREDS.read_text()).get("items", [])
        except (OSError, ValueError):
            items = []
        match = next((item.get("id") for item in items
                      if item.get("username") == username and item.get("password") == password), None)
        return self.send_json(200, {"ok": True, "item": f"fixture/{match}" if match else None})

    def check_totp(self, body):
        """/api/totp-check, POST JSON {code}, for totp-single.html, totp-six-box.html (ofs-57v.9) and totp-split.html
        (ofs-m0j): {"ok": true} when the code is the creds.json item `totp`'s code for this period or a neighboring one (the
        fixture provider's clock and this one agree to the second; a neighbor covers a code that rolled over while it was
        typed), else {"ok": false}. 400 for no code. The code is compared, never echoed or logged."""
        try:
            code = str(json.loads(body or b"{}").get("code") or "")
            items = json.loads(CREDS.read_text()).get("items", [])
        except (OSError, ValueError):
            return self.send_json(400, {"ok": False})
        item = next((entry for entry in items if entry.get("id") == "totp" and entry.get("totp")), None)
        if not code or item is None:
            return self.send_json(400, {"ok": False})
        now = time.time()
        period = int(item["totp"].get("period", 30))
        right = any(hmac.compare_digest(totp_code(item["totp"], now + step * period), code) for step in (-1, 0, 1))
        return self.send_json(200, {"ok": right})

    def serve_page(self, route):
        name = "index.html" if route == "/" else route.lstrip("/")
        path = (PAGES / name).resolve()
        if PAGES not in path.parents or not path.is_file():
            return self.send_body(404, b"not found", "text/plain")
        self.send_body(200, path.read_bytes(), MIME.get(path.suffix, "application/octet-stream"))


def main():
    ports = [int(sys.argv[1]), int(sys.argv[2])]
    Handler.origins = [f"http://127.0.0.1:{ports[0]}", f"http://localhost:{ports[1]}"]
    servers = [ThreadingHTTPServer(("127.0.0.1", port), Handler) for port in ports]
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print("ready", flush=True)
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
