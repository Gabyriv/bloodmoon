"""Exercise the CLI and AppKit library against private, authenticated loopback endpoints."""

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
        if url.path == "/pair" and getattr(self.server, "wait_for_pin", False):
            self.connection.settimeout(5)
            self.server.cancelled = not self.rfile.read(1)
            return
        if url.path == "/applist":
            xml = "<App><AppTitle>Desktop</AppTitle><ID>42</ID></App>"
            if getattr(self.server, "library", False):
                # A numeric title must not collide with the GUI's selection by ID.
                xml += "<App><AppTitle>42</AppTitle><ID>99</ID></App>"
                if self.server.library == "stale":
                    self.server.running = 0
                if self.server.library == "replaced" and len(self.server.seen) > 2:
                    xml = xml.replace("Desktop", "Different App")
        elif url.path == "/serverinfo":
            game = self.server.running
            state = getattr(self.server, "state", "BUSY" if game else "FREE")
            xml = (f"<state>SUNSHINE_SERVER_{state}</state><currentgame>{game}</currentgame>"
                   f"<PairStatus>1</PairStatus><HttpsPort>{self.server.https_port}</HttpsPort>"
                   "<appversion>7.1.431.0</appversion>"
                   f"<ServerCodecModeSupport>{getattr(self.server, 'codecs', 1)}</ServerCodecModeSupport>")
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

    def gui(mode, running=0):
        server.seen, plain.seen = [], []
        server.library, server.running = mode, running
        plain.wait_for_pin = mode == "cancel"
        result = subprocess.run(
            [".build/library-test", mode, f"127.0.0.1:{http_port}"],
            env={**os.environ, "BLOODMOON_STATE_DIR": str(state)},
            capture_output=True, text=True, timeout=20)
        assert result.returncode == 0, f"{mode}: {result.stderr}"
        assert "pairing PIN:" not in result.stderr
        plain.wait_for_pin = server.library = False
        return [path for path, _ in server.seen]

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
    assert not gui("cancel") and plain.cancelled and not profile.exists()
    assert [path for path, _ in plain.seen] == ["/serverinfo", "/pair", "/unpair"]
    for invalid in ({"id": "1234567890ABCDEG"}, {"pin": "AA=="}, {"httpsPort": "65536"}):
        profile.write_bytes(plistlib.dumps(record | invalid))
        profile.chmod(0o600)
        assert "Invalid host pin, port or client ID" in cli("list").stderr
        assert not server.seen and not plain.seen
    profile.write_bytes(plistlib.dumps(record, fmt=plistlib.FMT_BINARY))
    profile.chmod(0o600)
    assert "Refusing to overwrite" in cli("pair").stderr
    assert not server.seen and not plain.seen
    assert "42\tDesktop" in cli("list", success=True).stdout
    server.library = True
    assert "Ambiguous" in cli("stream", "42").stderr
    assert [path for path, _ in server.seen] == ["/applist"]
    server.library = False
    server.running = 0
    for invalid in ("BUSY", "UNKNOWN"):
        server.state = invalid
        assert "Unknown Sunshine session" in cli("stream", "Desktop").stderr
        assert [path for path, _ in server.seen] == ["/applist", "/serverinfo"]
    del server.state
    server.codecs = "0001"
    assert "valid video capabilities" in cli("stream").stderr
    assert [path for path, _ in server.seen] == ["/applist", "/serverinfo"]
    server.codecs = 1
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
        assert args["hdrMode"] == ["0"]
        assert args["localAudioPlayMode"] == ["0"] and args["surroundAudioInfo"] == ["196610"]
        assert args["corever"] == ["1"] and len(bytes.fromhex(args["rikey"][0])) == 16
        assert args["rikey"][0] not in result.stderr + result.stdout
    cli("resume", "Desktop", "--view-only", "--mute", "--seconds", "15")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["localAudioPlayMode"] == ["1"]
    for flag in [("--codec", "hevc"), ("--codec", "av1"), ("--hdr",)]:
        result = cli("resume", *flag)
        assert "codec" in result.stderr or "HDR" in result.stderr
        assert not any(path in ("/resume", "/launch") for path, _ in server.seen)
    server.codecs = 0x30101  # AV1 Main8/Main10, HEVC Main and H.264
    cli("resume", "--resolution", "4k", "--fps", "120", "--bitrate", "89")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["mode"] == ["3840x2160x120"]
    server.running = 0
    result = cli("stream", "--codec", "av1", "--hdr", "--resolution", "4k", "--fps", "120")
    if server.seen:
        assert server.seen[-1][0] == "/launch" and server.seen[-1][1]["hdrMode"] == ["1"]
    else:  # Macs without hardware AV1 decode or an HDR display reject this locally.
        assert "hardware" in result.stderr or "HDR needs" in result.stderr
    server.codecs = 1
    library = ["/serverinfo", "/applist"]
    validated = library + ["/applist", "/serverinfo"]
    assert gui("busy", 11) == library
    assert gui("stale", 42) == validated
    assert gui("replaced") == library + ["/applist"]
    assert gui("quality") == validated + ["/launch"]
    assert server.seen[-1][1]["mode"] == ["3840x2160x120"]
    for mode, running, path in [("idle", 0, "/launch"), ("active", 42, "/resume")]:
        assert gui(mode, running) == validated + [path]
        assert server.seen[-1][1]["appid"] == ["42"]
        assert server.seen[-1][1]["localAudioPlayMode"] == ["1"]
    record["pin"] = base64.b64encode(bytes(32)).decode()
    profile.write_bytes(plistlib.dumps(record))
    assert "/applist failed" in cli("list").stderr
    assert not server.seen and not plain.seen  # A bad pin must fail without HTTP fallback.
    assert not gui("identity") and not plain.seen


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
        print("PASS: CLI and AppKit pairing, cancel, mutual TLS, launch, resume, stale sessions and pin mismatch")
