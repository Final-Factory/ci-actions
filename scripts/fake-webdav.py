#!/usr/bin/env python3
"""A fake of the shared compile cache server (see rust-cache/README), for test-rust-cache-real.sh.

It speaks what the real one does to sccache's WebDAV level and to rust-cache.sh: GET /v1/health, GET/HEAD/PUT under
/cache/<prefix>/..., POST /v1/token, and (standing in for the runner's OIDC endpoint) GET /oidc. Every request is
logged on arrival as "METHOD PATH auth=0|1 ua=<client>", where auth says whether it carried a bearer token. While
the stall file exists every request is held for a minute without an answer: a server that is up but stuck.

    fake-webdav.py --bind ADDR --root DIR --log FILE --stall-file FILE --port-file FILE
"""
import argparse
import http.server
import json
import os
import socketserver
import threading
import time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bind", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--stall-file", required=True)
    ap.add_argument("--port-file", required=True)
    a = ap.parse_args()
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def arrive(self):
            """Log the request, read its body, and hold it while the stall file exists. True: answer it."""
            n = int(self.headers.get("Content-Length") or 0)
            self.body = self.rfile.read(n) if n else b""
            ua = (self.headers.get("User-Agent") or "-").split("/")[0]
            with lock, open(a.log, "a") as f:
                f.write("%s %s auth=%d ua=%s\n" % (self.command, self.path, int("Authorization" in self.headers), ua))
            if os.path.exists(a.stall_file):
                time.sleep(60)
                self.close_connection = True
                return False
            return True

        def reply(self, code, body=b"", ctype="text/plain"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def file(self):
            p = self.path.split("?")[0]
            if not p.startswith("/cache/") or ".." in p:
                return None
            return os.path.join(a.root, p[len("/cache/"):])

        def do_GET(self):
            if not self.arrive():
                return
            p = self.path.split("?")[0]
            if p == "/v1/health":
                return self.reply(200, b"ok")
            if p == "/oidc":
                return self.reply(200, json.dumps({"count": 1, "value": "hdr.payload.sig"}).encode(), "application/json")
            f = self.file()
            if f and os.path.isfile(f):
                with open(f, "rb") as fh:
                    return self.reply(200, fh.read(), "application/octet-stream")
            self.reply(404)

        do_HEAD = do_GET

        def do_PUT(self):
            if not self.arrive():
                return
            f = self.file()
            if f is None or "Authorization" not in self.headers:
                return self.reply(403)
            os.makedirs(os.path.dirname(f), exist_ok=True)
            with open(f, "wb") as fh:
                fh.write(self.body)
            self.reply(201)

        def do_POST(self):
            if not self.arrive():
                return
            if self.path == "/v1/token":
                return self.reply(200, json.dumps({"token": "write-token-1", "expires_in": 10800}).encode(), "application/json")
            self.reply(404)

        def do_MKCOL(self):
            if self.arrive():
                self.reply(405)

        do_PROPFIND = do_MKCOL

    class Server(http.server.ThreadingHTTPServer):
        # HTTPServer.server_bind asks getfqdn for its address, a reverse lookup that can take seconds on a macOS
        # runner (w8297 CI: the port file not written within 5 s); the name is never used here.
        def server_bind(self):
            socketserver.TCPServer.server_bind(self)
            self.server_name, self.server_port = self.server_address[:2]

    srv = Server((a.bind, 0), Handler)
    srv.daemon_threads = True
    with open(a.port_file, "w") as f:
        f.write(str(srv.server_address[1]) + "\n")
    srv.serve_forever()


main()
