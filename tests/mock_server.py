#!/usr/bin/env python3
"""Mock HDHomeRun tuner + SiliconDust API for fetch-guide.sh integration tests.

Routes (GET only):
  /discover.json          -> minimal SiliconDust-style discovery document
  /api/xmltv?...          -> minimal valid XMLTV guide (plain, --compressed handles it);
                             403 unless DeviceAuth matches the discover.json token
  /bad/...                -> 200 with garbage (the script's own sanity check must catch it)
  /err/...                -> 500
  /ctrl/...               -> 200 with ANSI escapes / control bytes (not XMLTV)
  /trunc/...              -> 200 with XMLTV cut off before </tv>
  /tailjunk/...           -> 200 with valid XMLTV whose </tv> is followed by junk
  /pad/...                -> 200 with valid XMLTV plus trailing whitespace after </tv>
  /mini/...               -> 200 with valid XMLTV on ONE line (5 channels, 7 programmes)
  /empty/...              -> 200 with <tv></tv> and NO programmes (completeness gate)
  /notv/...               -> 200 ending in </tv> but with no opening <tv tag
  /gz/...                 -> 200, gzip-encoded valid XMLTV, Content-Encoding: gzip
  /gztrunc/...            -> 200, gzip header only (cut-off stream; decode must fail)
  /bomb/...               -> 200, gzip-encoded XMLTV that decodes to ~512 KiB
  /slow/...               -> 200 after a 5 s delay; /slow/discover.json serves
                             discovery (interrupting the probe), other paths XMLTV
  /evilid/...             -> only for /discover.json: DeviceID holds a newline, an
                             ANSI escape and literal backslash escapes

Usage: python3 tests/mock_server.py [port] [host]   (defaults 8964, 127.0.0.1)
"""

import gzip
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

# The token has characters that must be URL-encoded (+ / =).
DEVICE_AUTH = "abc123+MOCK/AUTH=TOKEN0"
DISCOVER = json.dumps(
    {
        "DeviceID": "DEADBEEF0123",
        "DeviceAuth": DEVICE_AUTH,
        "FriendlyName": "mock-tuner",
    }
)
XMLTV = """<tv generator-info-name="mock-server">
  <channel id="2.1"><display-name>MOCK 2.1</display-name></channel>
  <programme start="20261009000000 +0000" stop="20261009010000 +0000" channel="2.1">
    <title>Mock Show A</title>
  </programme>
  <programme start="20261009010000 +0000" stop="20261009020000 +0000" channel="2.1">
    <title>Mock Show B</title>
  </programme>
</tv>
"""


MINI = (
    "<tv>"
    + "".join(f'<channel id="{i}"><display-name>c{i}</display-name></channel>' for i in range(5))
    + "".join(f'<programme start="1" stop="2" channel="0"><title>p{i}</title></programme>' for i in range(7))
    + "</tv>\n"
)

# Structurally complete endings that the completeness gate must still refuse:
# a valid-looking <tv> with no programmes, and a document that ends in </tv>
# but never opened <tv.
EMPTY = "<tv>\n</tv>\n"
NOTV = (
    '<programme start="1" stop="2" channel="0"><title>x</title></programme>\n'
    "</tv>\n"
)

# Complete XMLTV whose decoded size is far over any small MAX_FILESIZE, but
# whose gzip form is tiny: only a decoded-size check can reject it.
BOMB = (
    b"<tv>\n<programme start=\"1\" stop=\"2\" channel=\"0\"><title>"
    + b"x" * (512 * 1024)
    + b"</title></programme>\n</tv>\n"
)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        bad_xml = self.path.startswith("/bad")
        error = self.path.startswith("/err")
        ctrl = self.path.startswith("/ctrl")
        trunc = self.path.startswith("/trunc")
        tailjunk = self.path.startswith("/tailjunk")
        pad = self.path.startswith("/pad")
        mini = self.path.startswith("/mini")
        empty = self.path.startswith("/empty")
        notv = self.path.startswith("/notv")
        gz = url.path.startswith("/gz")
        gztrunc = url.path.startswith("/gztrunc")
        bomb = url.path.startswith("/bomb")
        slow = url.path.startswith("/slow")
        if url.path == "/api/xmltv" and parse_qs(url.query).get("DeviceAuth") != [
            DEVICE_AUTH
        ]:
            body = b"bad DeviceAuth\n"
            self.send_response(403)
        elif error:
            body = b"internal server error\n"
            self.send_response(500)
        elif ctrl:
            body = b"\x1b[31mEVIL\x1b[0m\x07\x00\r not xmltv\n"
            self.send_response(200)
        elif trunc:
            body = XMLTV.rsplit("</tv>", 1)[0].encode()
            self.send_response(200)
        elif tailjunk:
            body = (XMLTV + "junk after the closing tag\n").encode()
            self.send_response(200)
        elif pad:
            body = (XMLTV + " " * 300 + "\n").encode()
            self.send_response(200)
        elif mini:
            body = MINI.encode()
            self.send_response(200)
        elif empty:
            body = EMPTY.encode()
            self.send_response(200)
        elif notv:
            body = NOTV.encode()
            self.send_response(200)
        elif gztrunc:
            body = gzip.compress(XMLTV.encode())[:20]
            self.send_response(200)
        elif gz:
            body = XMLTV.encode()
            self.send_response(200)
        elif bomb:
            body = BOMB
            self.send_response(200)
        elif slow:
            # The delay applies before the body is written, so a client
            # interrupting the request never receives a response.
            body = DISCOVER.encode() if url.path.endswith("/discover.json") else XMLTV.encode()
            self.send_response(200)
        elif bad_xml:
            body = b"<html><body>garbage, not xmltv</body></html>\n"
            self.send_response(200)
        elif self.path.startswith("/evilid/discover.json"):
            doc = json.loads(DISCOVER)
            doc["DeviceID"] = (
                "FAKE\nFORGED LINE \x1b[31mred "
                "\\nFORGED2\\033[31m\\cEND"
            )
            body = json.dumps(doc).encode()
            self.send_response(200)
        elif self.path.split("?")[0] in ("/discover.json", "/api/xmltv"):
            body = (
                DISCOVER if self.path.startswith("/discover.json") else XMLTV
            ).encode()
            self.send_response(200)
        else:
            self.send_response(404)
            body = b"not found\n"
        if (gz and not gztrunc) or bomb:
            body = gzip.compress(body)
        if gz or gztrunc or bomb:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if slow:
            time.sleep(5)
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8964
    host = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1"
    server = ThreadingHTTPServer((host, port), Handler)
    sys.stderr.write(f"mock server ready on {host}:{port}\n")
    sys.stderr.flush()
    server.serve_forever()
