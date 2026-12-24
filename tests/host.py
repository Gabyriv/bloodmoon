"""Exercise Bloodmoon's CLI against a private, authenticated loopback endpoint."""

import base64
import hashlib
import http.server
import os
from contextlib import contextmanager
from pathlib import Path
import plistlib
import ssl
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit


class Sunshine(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Never record launch keys or the client certificate.

    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            pass  # The pin mismatch test closes before sending a request.

    def do_GET(self):
        url = urlsplit(self.path)
        self.server.seen.append((url.path, parse_qs(url.query)))
        if url.path == "/applist":
            xml = "<App><AppTitle>Desktop</AppTitle><ID>42</ID></App>"
        elif url.path == "/serverinfo":
            game = self.server.running
            state = "BUSY" if game else "FREE"
            xml = (f"<state>SUNSHINE_SERVER_{state}</state><currentgame>{game}</currentgame>"
                   f"<PairStatus>1</PairStatus><HttpsPort>{self.server.https_port}</HttpsPort>"
                   "<appversion>7.1.431.0</appversion>"
                   "<ServerCodecModeSupport>1</ServerCodecModeSupport>")
        else:
            xml = ""  # Stop at the launch boundary without starting an RTSP connection.
        code = 200 if xml else 503
        body = f'<root status_code="{code}">{xml}</root>'.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def openssl(*args, data=None):
    return subprocess.run(["openssl", *args], input=data, check=True, capture_output=True).stdout


@contextmanager
def serving(server):
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield
    finally:
        server.shutdown()


def run(state, server, plain):
    http_port = plain.server_port
    def cli(command, *args, success=False):
        server.seen, plain.seen = [], []
        result = subprocess.run(
            [".build/bloodmoon", command, f"127.0.0.1:{http_port}", *args],
            env={**os.environ, "BLOODMOON_STATE_DIR": str(state)},
            capture_output=True, text=True, timeout=15)
        assert (result.returncode == 0) == success, f"{command}: unexpected exit {result.returncode}"
        return result

    key, cert = state / "client.key", state / "client.crt"
    openssl("req", "-x509", "-newkey", "rsa:4096", "-nodes", "-subj", "/CN=Test Client",
            "-keyout", key, "-out", cert, "-days", "1")
    server.context.load_verify_locations(cafile=str(cert))
    public = openssl("x509", "-in", state / "server.crt", "-pubkey", "-noout")
    der = openssl("pkey", "-pubin", "-outform", "DER", data=public)
    pin = base64.b64encode(hashlib.sha256(der).digest()).decode()
    record = dict(id="1234567890ABCDEF", cert=cert.read_text(), key=key.read_text(),
                  pin=pin, httpsPort=str(server.server_port))
    profile = state / f"127.0.0.1-{http_port}.plist"
    cli("list")
    assert not server.seen and not plain.seen
    cli("pair")
    assert [path for path, _ in plain.seen][:2] == ["/serverinfo", "/pair"]
    certificate = bytes.fromhex(plain.seen[1][1]["clientcert"][0])
    assert b"4096 bit" in openssl("x509", "-text", "-noout", data=certificate)
    assert not profile.exists()  # The fixture declined pairing.
    profile.write_bytes(plistlib.dumps(record, fmt=plistlib.FMT_BINARY))
    profile.chmod(0o600)
    assert "Refusing to overwrite" in cli("pair").stderr
    assert not server.seen and not plain.seen
    assert "42\tDesktop" in cli("list", success=True).stdout
    server.running = 11
    cli("stream", "Desktop")
    assert [path for path, _ in server.seen] == ["/applist", "/serverinfo"]
    server.running = 0
    assert "No app is running" in cli("resume", "--seconds", "15").stderr
    assert [path for path, _ in server.seen] == ["/applist", "/serverinfo"]
    for game, command, name, path in [(0, "stream", "Desktop", "/launch"), (42, "stream", "42", "/resume"),
                                      (42, "resume", "Desktop", "/resume")]:
        server.running = game
        result = cli(command, name)
        assert "XML status 503" in result.stderr and server.seen[-1][0] == path
        args = server.seen[-1][1]
        assert args["mode"] == ["1920x1080x60"] and args["appid"] == ["42"]
        assert args["localAudioPlayMode"] == ["0"] and args["surroundAudioInfo"] == ["196610"]
        assert args["corever"] == ["1"] and len(bytes.fromhex(args["rikey"][0])) == 16
        assert args["rikey"][0] not in result.stderr + result.stdout
    cli("resume", "Desktop", "--view-only", "--mute", "--seconds", "15")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["localAudioPlayMode"] == ["1"]
    record["pin"] = base64.b64encode(bytes(32)).decode()
    profile.write_bytes(plistlib.dumps(record))
    assert "/applist failed" in cli("list").stderr
    assert not server.seen and not plain.seen  # A bad pin must fail without HTTP fallback.


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, http.server.HTTPServer(("127.0.0.1", 0), Sunshine) as server:
        state = Path(directory)
        openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Test Sunshine",
                "-keyout", state / "server.key", "-out", state / "server.crt", "-days", "1")
        server.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.context.load_cert_chain(state / "server.crt", state / "server.key")
        server.context.verify_mode = ssl.CERT_REQUIRED
        server.socket = server.context.wrap_socket(server.socket, server_side=True)
        with http.server.HTTPServer(("127.0.0.1", 0), Sunshine) as plain:
            server.https_port = plain.https_port = server.server_port
            server.running = plain.running = 0
            with serving(server), serving(plain):
                run(state, server, plain)
        print("PASS: refused pairing, mutual TLS, app selection, launch, resume, busy host and pin mismatch")
