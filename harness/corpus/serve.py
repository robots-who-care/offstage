"""Replays the recorded corpus on one local port, using virtual hosts.

    python3 -I serve.py --data data --port 18770 [--ready-file path]

A recorded host H is served as http://H.localhost:PORT (the macOS resolver and
every engine under test resolve *.localhost to loopback, so no hosts file or CA
is needed). Text bodies are rewritten when served, so the port is never baked
into the recording: every https://H, //H and JSON-escaped form of a recorded
host becomes http://H.localhost:PORT. Everything else in a body is untouched,
scripts included.

What replay changes, on purpose:
  - Subresource Integrity attributes and <meta> CSP tags are removed from HTML,
    and CSP / HSTS / COOP / COEP / CORP / Set-Cookie headers are not replayed,
    because rewriting the bodies and the origin would make them refuse to load.
  - CORS is permissive: any request Origin is echoed back.
  - A request nothing was recorded for gets 404 (GET) or 204 (other methods) and
    is counted. The count is at GET /__corpus/stats on any host name.
"""
import argparse
import json
import os
import re
import socket
import sys
import threading
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

REWRITTEN_TYPES = re.compile(r"^(text/|application/(x-)?javascript|application/json|application/ld\+json|"
                             r"application/manifest\+json|application/xml|application/.*\+(json|xml)|image/svg\+xml)")
SRI_ATTRIBUTE = re.compile(r'\s+integrity\s*=\s*("[^"]*"|\'[^\']*\'|[^\s>]+)', re.I)
CSP_META = re.compile(r'<meta[^>]+http-equiv\s*=\s*["\']?content-security-policy[^>]*>', re.I)
LOOPBACK_SUFFIX = ".localhost"


class Corpus:
    """The manifest, a lookup by (method, host, path+query), and the rewriting of served bodies."""

    def __init__(self, data_dir: Path):
        self.data_dir = data_dir
        manifest = json.loads((data_dir / "manifest.json").read_text())
        self.manifest = manifest
        self.hosts = set(manifest["hosts"])
        self.exact = {}
        self.by_path = {}
        for entry in manifest["entries"]:
            self.exact[(entry["m"], entry["h"], entry["u"])] = entry
            self.by_path[(entry["m"], entry["h"], entry["u"].split("?")[0])] = entry
        alternatives = "|".join(re.escape(h) for h in sorted(self.hosts, key=len, reverse=True))
        self.host_pattern = re.compile(
            r"(?P<scheme>https?:)?(?P<sep>(?:\\{0,2}/){2}|\\u002[fF]\\u002[fF])(?P<host>" + alternatives + r")"
            r"(?::443)?(?![A-Za-z0-9\-_]|\.[A-Za-z0-9])")
        # Hosts that only ever received beacons (no response body captured) are also rewritten
        # when they appear as a bare quoted host, since analytics code often builds the URL as
        # "https://" + host. Real page hosts are not, so hostname comparisons stay intact.
        with_body = {e["h"] for e in manifest["entries"] if "b" in e}
        beacon_hosts = sorted(self.hosts - with_body, key=len, reverse=True)
        self.bare_pattern = re.compile(
            r"(?<![A-Za-z0-9.\-])(?P<host>" + "|".join(re.escape(h) for h in beacon_hosts) + r")"
            r"(?![A-Za-z0-9\-_]|\.[A-Za-z0-9])") if beacon_hosts else None
        # Code also builds them as "https://" + subdomain + ".parent.tld/": a quoted ".parent.tld".
        parents = sorted({h.split(".", 1)[1] for h in beacon_hosts if h.count(".") >= 2}, key=len, reverse=True)
        self.parent_pattern = re.compile(
            r"(?<=[\"'])(?P<parent>\." + "|\\.".join(re.escape(p) for p in parents) + r")(?=[/\"':])") if parents else None
        self._cache = {}
        self._lock = threading.Lock()

    def lookup(self, method: str, host: str, target: str):
        """Exact path+query first, then the same path with any query (cache busters, nonces)."""
        entry = self.exact.get((method, host, target))
        if entry is None:
            entry = self.by_path.get((method, host, target.split("?")[0]))
        return entry

    def blob(self, entry) -> bytes:
        digest = entry.get("b")
        if digest is None:
            return b""
        return (self.data_dir / "blobs" / digest[:2] / digest).read_bytes()

    def rewrite_text(self, text: str, port: int) -> str:
        def replace(match):
            scheme = "http:" if match.group("scheme") else ""
            return f"{scheme}{match.group('sep')}{match.group('host')}{LOOPBACK_SUFFIX}:{port}"
        text = self.host_pattern.sub(replace, text)
        if self.bare_pattern:
            text = self.bare_pattern.sub(lambda m: f"{m.group('host')}{LOOPBACK_SUFFIX}:{port}", text)
        if self.parent_pattern:
            text = self.parent_pattern.sub(lambda m: f"{m.group('parent')}{LOOPBACK_SUFFIX}:{port}", text)
        return text

    def body_for(self, entry, port: int) -> bytes:
        """The entry's body, rewritten for `port` when it is text; memoized per (blob, port)."""
        content_type = (entry.get("t") or "").lower()
        raw = self.blob(entry)
        if "b" not in entry or not REWRITTEN_TYPES.match(content_type):
            return raw
        key = (entry.get("b"), port, "html" in content_type)
        with self._lock:
            cached = self._cache.get(key)
        if cached is not None:
            return cached
        text = self.rewrite_text(raw.decode("latin-1"), port)
        if "html" in content_type:
            text = CSP_META.sub("", SRI_ATTRIBUTE.sub("", text))
        body = text.encode("latin-1")
        with self._lock:
            self._cache[key] = body
        return body

    def location_for(self, entry, port: int) -> str:
        return self.rewrite_text(entry.get("location", ""), port)

    def page_urls(self, port: int):
        return [{"id": p["id"], "url": self.rewrite_text(p["url"], port)} for p in self.manifest["pages"]]


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.requests = 0
        self.served = 0
        self.misses = Counter()
        self.unknown_hosts = Counter()

    def to_json(self):
        with self.lock:
            return {"requests": self.requests, "served": self.served,
                    "missCount": sum(self.misses.values()), "misses": self.misses.most_common(60),
                    "unknownHostRequests": sum(self.unknown_hosts.values()),
                    "unknownHosts": self.unknown_hosts.most_common(20)}


def make_handler(corpus: Corpus, stats: Stats):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "OffstageCorpus"

        def log_message(self, *_):
            pass

        def _virtual_host(self):
            host_header = self.headers.get("Host", "")
            name = host_header.rsplit(":", 1)[0] if not host_header.startswith("[") else host_header
            if name.endswith(LOOPBACK_SUFFIX):
                return name[: -len(LOOPBACK_SUFFIX)]
            return None

        def _send(self, status, body=b"", headers=None, head_only=False):
            self.send_response(status)
            origin = self.headers.get("Origin")
            if origin:
                self.send_header("Access-Control-Allow-Origin", origin)
                self.send_header("Access-Control-Allow-Credentials", "true")
                self.send_header("Access-Control-Allow-Headers", self.headers.get("Access-Control-Request-Headers", "*"))
                self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
                self.send_header("Access-Control-Expose-Headers", "*")
            for name, value in (headers or {}).items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head_only:
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def _serve_range(self, body: bytes, headers: dict):
            match = re.match(r"bytes=(\d*)-(\d*)$", self.headers.get("Range", ""))
            if not match or not (match.group(1) or match.group(2)):
                return False
            size = len(body)
            if match.group(1):
                start = int(match.group(1)); end = int(match.group(2)) if match.group(2) else size - 1
            else:
                start = max(0, size - int(match.group(2))); end = size - 1
            end = min(end, size - 1)
            headers = {**headers, "Content-Range": f"bytes {start}-{end}/{size}", "Accept-Ranges": "bytes"}
            self._send(206, body[start:end + 1], headers)
            return True

        def _handle(self, method: str):
            port = self.server.server_port
            if self.path.startswith("/__corpus/"):
                return self._handle_control(method)
            # Drain a request body so keep-alive connections stay in sync.
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            with stats.lock:
                stats.requests += 1
            if method == "OPTIONS":
                return self._send(204, headers={"Access-Control-Max-Age": "600"})
            host = self._virtual_host()
            lookup_method = "GET" if method == "HEAD" else method
            if host is None or host not in corpus.hosts:
                with stats.lock:
                    stats.unknown_hosts[self.headers.get("Host", "?")] += 1
                return self._send(404, b"not in corpus", head_only=method == "HEAD")
            entry = corpus.lookup(lookup_method, host, self.path)
            if entry is None:
                with stats.lock:
                    stats.misses[f"{method} {host}{self.path[:120]}"] += 1
                return self._send(404 if method in ("GET", "HEAD") else 204, b"", head_only=True)
            with stats.lock:
                stats.served += 1
            headers = {}
            if entry.get("t"): headers["Content-Type"] = entry["t"]
            if entry.get("content-language"): headers["Content-Language"] = entry["content-language"]
            if entry.get("x-content-type-options"): headers["X-Content-Type-Options"] = entry["x-content-type-options"]
            if 300 <= entry["s"] < 400:
                headers["Location"] = corpus.location_for(entry, port)
                return self._send(entry["s"], b"", headers, head_only=True)
            body = corpus.body_for(entry, port)
            headers["Cache-Control"] = "no-store"
            if method == "GET" and self.headers.get("Range") and entry["s"] == 200 and self._serve_range(body, headers):
                return
            self._send(entry["s"], body, headers, head_only=method == "HEAD")

        def _handle_control(self, method: str):
            route = urlsplit(self.path).path
            if route == "/__corpus/stats":
                body = json.dumps(stats.to_json()).encode()
            elif route == "/__corpus/pages":
                body = json.dumps(corpus.page_urls(self.server.server_port)).encode()
            elif route == "/__corpus/blank":
                # An empty page the app bench opens where spike 2 opened about:blank (navigate
                # takes only http and https). Not counted in the stats.
                body = b"<!doctype html><title>blank</title>"
                return self._send(200, body, {"Content-Type": "text/html; charset=utf-8"}, head_only=method == "HEAD")
            else:
                return self._send(404, b"unknown control path")
            self._send(200, body, {"Content-Type": "application/json"}, head_only=method == "HEAD")

        def do_GET(self): self._handle("GET")
        def do_HEAD(self): self._handle("HEAD")
        def do_POST(self): self._handle("POST")
        def do_PUT(self): self._handle("PUT")
        def do_DELETE(self): self._handle("DELETE")
        def do_OPTIONS(self): self._handle("OPTIONS")

    return Handler


class V4Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128
    allow_reuse_address = True


class V6Server(V4Server):
    address_family = socket.AF_INET6


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", default=str(Path(__file__).resolve().parent / "data"))
    parser.add_argument("--port", type=int, default=18770)
    parser.add_argument("--ready-file")
    options = parser.parse_args()
    corpus = Corpus(Path(options.data))
    handler = make_handler(corpus, Stats())
    # *.localhost resolves to ::1 and 127.0.0.1; serve both, on loopback only.
    servers = [V4Server(("127.0.0.1", options.port), handler)]
    try:
        servers.append(V6Server(("::1", options.port), handler))
    except OSError as error:
        print(f"corpus: no IPv6 loopback listener ({error})", file=sys.stderr)
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    if options.ready_file:
        Path(options.ready_file).write_text(str(os.getpid()))
    print(f"corpus: serving {len(corpus.exact)} responses on port {options.port}", flush=True)
    try:
        servers[0].serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
