#!/usr/bin/env python3
"""Literal-loopback media server for the libmpv prefetch handoff fixture.

Serves the two synthetic episodes in --root with byte ranges on 127.0.0.1 only. Every request for the second
episode waits --open-delay seconds before answering, so a cold open is visibly slow and a reused prefetch is not.
/ep3.mkv serves the second episode without the delay, for the modes that end without a handoff. /gone.mkv is a
truncated source: it advertises the whole of long.mkv but sends only its first half, then refuses every range at or
past that cut (503), like a link that stops serving mid-episode. Prints "PORT <n>" first, then one "REQUEST" line per
request, a probe's /mark-<what> marker included.
"""
import argparse
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EPISODES = {"/ep1.mkv": "ep1.mkv", "/ep2.mkv": "ep2.mkv", "/ep3.mkv": "ep2.mkv", "/gone.mkv": "long.mkv"}
TRUNCATED = "/gone.mkv"


def handler(root, delayed_path, delay, started):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            return

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            requested = self.headers.get("Range", "")
            print(f"REQUEST t={time.monotonic() - started:.3f} path={self.path} range={requested or '-'}", flush=True)
            name = EPISODES.get(path)
            if name is None:
                self.send_error(404)
                return
            if path == delayed_path:
                time.sleep(delay)
            with open(os.path.join(root, name), "rb") as media:
                body = media.read()
            first, last = 0, len(body) - 1
            if requested.startswith("bytes="):
                start_text, _, end_text = requested[6:].partition("-")
                first = int(start_text) if start_text else 0
                last = min(int(end_text), last) if end_text else last
            cut = len(body) // 2
            if path == TRUNCATED and first >= cut:
                self.send_response(503)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if first > last:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(body)}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            chunk = body[first:last + 1]
            self.send_response(206 if requested else 200)
            self.send_header("Content-Type", "video/x-matroska")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(len(chunk)))
            if requested:
                self.send_header("Content-Range", f"bytes {first}-{last}/{len(body)}")
            self.end_headers()
            try:
                if path == TRUNCATED:
                    # The advertised length stays whole; the bytes stop at the cut and the connection closes.
                    self.wfile.write(chunk[:cut - first])
                    self.wfile.flush()
                    self.close_connection = True
                    return
                self.wfile.write(chunk)
            except (BrokenPipeError, ConnectionResetError):
                return

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--open-delay", type=float, default=2.0)
    parser.add_argument("--delayed-path", default="/ep2.mkv")
    args = parser.parse_args()
    started = time.monotonic()
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler(args.root, args.delayed_path, args.open_delay, started))
    server.daemon_threads = True
    print(f"PORT {server.server_address[1]}", flush=True)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        sys.stdin.read()
    finally:
        server.shutdown()


if __name__ == "__main__":
    main()
