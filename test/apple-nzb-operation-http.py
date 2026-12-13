"""Synthetic loopback control server. Never fetches an NZB, provider, or media URL."""
import http.server
import json
import subprocess
import sys
import threading
import time

lock = threading.Lock()
creates = []
cancels = []
active = set()
retired = set()
# Engine failure bodies by scenario. Codes are the engine's fixed vocabulary; "echo" stands for any other text,
# which the client must drop.
engine_failures = {
    "indexer-refused": (502, {"error": "nzb_indexer_error", "indexerCode": 501}),
    "indexer-refused-legacy": (502, {"error": "nzb_indexer_error"}),
    "indexer-bad-code": (502, {"error": "nzb_indexer_error", "indexerCode": True}),
    "indexer-http": (502, {"error": "nzb_indexer_http_429"}),
    "segment-gap": (502, {"error": "nzb_segment_gap", "postHash": "b" * 64}),
    "conflict": (502, {"error": "missing_on_every_provider", "postHash": "b" * 64, "key": "conflict"}),
    "unknown-post": (502, {"error": "article_missing"}),
    "other-post": (502, {"error": "missing_on_every_provider", "postHash": "c" * 64}),
    "article-missing": (502, {"error": "article_missing", "postHash": "b" * 64}),
    "bare-timeout": (504, {}),
    "wrong-status": (400, {"error": "provider_timeout"}),
    "denied": (400, {"error": "invalid_request"}),
    "all-missing": (502, {"error": "missing_on_every_provider", "postHash": "b" * 64}),
    "provider-timeout": (504, {"error": "provider_timeout", "postHash": "b" * 64}),
    "echo": (502, {"error": "https://fixture.invalid/get?apikey=fixture-secret"}),
}
capabilities = {
    "version": 1, "raw": True, "multipartYenc": True, "checksumsRequired": True,
    "archives": ["rar4-store", "rar5-store", "7z-copy"],
    "operationCancellation": True, "operationIdFormat": "uuid", "segmentHealth": 1, "outcomes": {"version": 2},
    "selection": {"fileIdx": True, "fileMustInclude": True, "episode": True,
                  "fileIdxOrder": "nzb-media-or-archive-entry-order", "regexSyntax": "bare-or-js-ims"},
}


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, status, value=None):
        body = json.dumps(value).encode() if value is not None else b""
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if self.path == "/nzb/capabilities":
            self.reply(200, capabilities)
        elif self.path == "/__snapshot":
            with lock:
                snapshot = {"creates": creates[:], "cancels": cancels[:], "active": list(active)}
            self.reply(200, snapshot)
        else:
            self.reply(404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/nzb/operations/") and self.path.endswith("/cancel"):
            operation = self.path.split("/")[3]
            with lock:
                cancels.append(operation)
                retired.add(operation)
                active.discard(operation)
            self.reply(204)
            return
        if self.path != "/nzb/create":
            self.reply(404)
            return
        value = json.loads(body)
        operation = value.get("operationId", "legacy-" + str(time.monotonic_ns()))
        with lock:
            creates.append(value)
        scenario = value["nzbUrls"][0].split("/")[-1]
        if scenario.startswith("pair-"):
            # Two independent fixed outcomes. No credential from the request is echoed.
            first, second = scenario[5:].split("_")
            scenario = first if "@one.invalid:" in value["servers"][0] else second
        if scenario == "pending":
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                with lock:
                    if operation in retired:
                        break
                time.sleep(0.01)
        # "mapped": an anime pack whose file the add-on names but whose numbering disagrees with the
        # catalogue. The strict create (with VortX's episode) is unmatched; the add-on pattern alone opens.
        if scenario == "mapped":
            scenario = "mismatch" if "episode" in value else "ready"
        with lock:
            cancelled = operation in retired
            if not cancelled and scenario not in ("failure", "mismatch", "malformed") and scenario not in engine_failures:
                active.add(operation)
        if cancelled:
            self.reply(410, {"error": "operation_cancelled"})
        elif scenario == "failure":
            self.reply(503, {"error": "resource_limit"})
        elif scenario == "mismatch":
            self.reply(422, {"error": "selection_unmatched"})
        elif scenario == "malformed":
            self.reply(200, {"missing": "key"})
        elif scenario in engine_failures:
            self.reply(*engine_failures[scenario])
        elif scenario == "ready-memory":
            self.reply(200, {"key": "key-" + operation, "postHash": "d" * 64})
        elif scenario == "health-gap":
            result = {"key": operation.replace("-", "").lower()}
            if value.get("segmentHealth") is True:
                result["segmentHealth"] = {"missingParts": 1}
            self.reply(200, result)
        else:
            self.reply(200, {"key": "key-" + operation})

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
worker = threading.Thread(target=server.serve_forever, daemon=True)
worker.start()
try:
    result = subprocess.run([sys.argv[1], f"http://127.0.0.1:{server.server_port}"], timeout=45)
    sys.exit(result.returncode)
finally:
    server.shutdown()
    server.server_close()
    worker.join()
