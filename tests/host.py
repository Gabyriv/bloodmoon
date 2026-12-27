"""Exercise the CLI and AppKit library against private, authenticated loopback endpoints."""

import base64
from concurrent.futures import ThreadPoolExecutor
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
        mode = getattr(self.server, "library", None)
        if isinstance(mode, str) and mode.startswith("read-"):
            # Both authenticated reads must arrive before either can finish.
            self.server.readers.wait(timeout=4)
            if mode == "read-disconnect" and url.path == "/applist":
                self.close_connection = True
                return
            if mode in ("read-apps-http", "read-info-http"):
                fail = "/serverinfo" if mode == "read-info-http" else "/applist"
                if url.path == fail:
                    self.send_error(503)
                else:
                    self.connection.settimeout(4)
                    if not self.rfile.read(1):
                        self.server.aborted.set()
                return
        if url.path == "/pair" and getattr(self.server, "wait_for_pin", False):
            self.connection.settimeout(5)
            self.server.cancelled = not self.rfile.read(1)
            return
        if (url.path == "/resume" and getattr(self.server, "library", None) == "wake-retry"
                and sum(path == "/resume" for path, _ in self.server.seen) == 1):
            self.close_connection = True  # Lose the first recovery response.
            return
        if url.path == "/applist":
            xml = "<App><AppTitle>Desktop</AppTitle><ID>42</ID></App>"
            if getattr(self.server, "library", False):
                # A numeric title must not collide with the GUI's selection by ID.
                xml += "<App><AppTitle>42</AppTitle><ID>99</ID></App>"
                if self.server.library in ("replaced", "adapt-replaced") and len(self.server.seen) > 2:
                    xml = xml.replace("Desktop", "Different App")
        elif url.path in ("/launch", "/resume") and getattr(self.server, "library", None) == "peer":
            tag = "resume" if url.path == "/resume" else "gamesession"
            xml = f"<{tag}>1</{tag}><sessionUrl0>rtsp://unused.invalid:48010</sessionUrl0>"
        elif url.path == "/serverinfo":
            game = self.server.running
            # The two library reads can arrive in either order. Only the
            # status check during resume should see the session end.
            if (mode in ("stale", "wake-idle")
                    and sum(path == "/serverinfo" for path, _ in self.server.seen) > 1):
                game = 0
            state = getattr(self.server, "state", "BUSY" if game else "FREE")
            xml = (f"<state>SUNSHINE_SERVER_{state}</state><currentgame>{game}</currentgame>"
                   f"<PairStatus>1</PairStatus><HttpsPort>{self.server.https_port}</HttpsPort>"
                   "<appversion>7.1.431.0</appversion>"
                   f"<ServerCodecModeSupport>{getattr(self.server, 'codecs', 1)}</ServerCodecModeSupport>")
        else:
            xml = ""  # Stop at the launch boundary without starting an RTSP connection.
        if mode == "read-revoked" and url.path == "/serverinfo":
            xml = "<PairStatus>0</PairStatus>"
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
    # The ad hoc CLI and test GUI have different code identities. Give
    # each its own real Keychain item so no cross-app approval is needed.
    gui_state = state / "gui"
    gui_state.mkdir(mode=0o700)

    def cli(command, *args, success=False, port=http_port):
        server.seen, plain.seen = [], []
        result = subprocess.run(
            [".build/bloodmoon", command, f"127.0.0.1:{port}", *args],
            env={**os.environ, "BLOODMOON_STATE_DIR": str(state)},
            capture_output=True, text=True, timeout=15)
        assert (result.returncode == 0) == success, f"{command}: unexpected exit {result.returncode}"
        return result

    def gui(mode, running=0, name="127.0.0.1", loads=1):
        server.seen, plain.seen = [], []
        server.library, server.running = mode, running
        if mode.startswith("read-"):
            server.readers = threading.Barrier(2)
            server.aborted = threading.Event()
        plain.wait_for_pin = mode == "cancel"
        result = subprocess.run(
            [".build/library-test", mode, f"{name}:{http_port}"],
            env={**os.environ, "BLOODMOON_STATE_DIR": str(gui_state)},
            capture_output=True, text=True, timeout=20)
        assert result.returncode == 0, f"{mode}: {result.stderr}"
        assert "pairing PIN:" not in result.stderr
        if mode in ("read-apps-http", "read-info-http"):
            assert "HTTP 503" in result.stderr and server.aborted.wait(timeout=2)
        plain.wait_for_pin = server.library = False
        paths = [path for path, _ in server.seen]
        # Accept either completion order for each initial library load.
        # Subsequent launch and resume validation must stay in order.
        if paths and mode != "peer":
            for index in range(0, loads * 2, 2):
                assert sorted(paths[index:index + 2]) == ["/applist", "/serverinfo"]
                paths[index:index + 2] = ["/serverinfo", "/applist"]
        return paths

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
    gui_profile = gui_state / profile.name
    cli("list")
    assert not server.seen and not plain.seen
    cli("pair")
    assert [path for path, _ in plain.seen][:2] == ["/serverinfo", "/pair"]
    certificate = bytes.fromhex(plain.seen[1][1]["clientcert"][0])
    assert b"4096 bit" in openssl("x509", "-text", "-noout", data=certificate)
    assert not profile.exists()  # The fixture declined pairing.
    assert not gui("sidebar") and not plain.seen and not any(gui_state.iterdir())
    assert not gui("rows") and not plain.seen and not any(gui_state.iterdir())
    assert not gui("cancel") and plain.cancelled and not gui_profile.exists()
    assert [path for path, _ in plain.seen] == ["/serverinfo", "/pair", "/unpair"]
    for invalid in ({"id": "1234567890ABCDEG"}, {"pin": "AA=="}, {"httpsPort": "65536"}):
        profile.write_bytes(plistlib.dumps(record | invalid))
        profile.chmod(0o600)
        assert "Invalid host pin, port or client ID" in cli("list").stderr
        assert not server.seen and not plain.seen
    missing_key = plistlib.dumps(record | {"key": "invalid"})
    profile.write_bytes(missing_key)
    assert "Invalid client certificate" in cli("list").stderr
    assert profile.read_bytes() == missing_key and not server.seen
    legacy = plistlib.dumps(record, fmt=plistlib.FMT_BINARY)
    profile.write_bytes(legacy)
    subprocess.run([".build/state-test", f"127.0.0.1:{http_port}"], check=True, timeout=10,
                   env={**os.environ, "BLOODMOON_STATE_DIR": str(state)})
    assert not profile.exists()
    profile.write_bytes(legacy)
    profile.chmod(0o600)
    assert "Refusing to overwrite" in cli("pair").stderr
    assert not server.seen and not plain.seen
    # Two first opens must converge on one locator without corrupting it.
    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(lambda _: cli("list", success=True), range(2)))
    assert all("42\tDesktop" in r.stdout for r in results)
    locator = profile.read_bytes()
    migrated = plistlib.loads(locator)
    assert set(migrated) == {"version", "credential"} and migrated["version"] == 2
    assert profile.stat().st_mode & 0o777 == 0o600
    assert cli("forget").returncode == 2 and profile.read_bytes() == locator
    # Even an exact copy cannot address a different endpoint's Keychain item.
    wrong = state / f"127.0.0.1-{server.server_port}.plist"
    wrong.write_bytes(locator)
    wrong.chmod(0o600)
    assert "missing from Keychain" in cli("list", port=server.server_port).stderr and not server.seen
    wrong.unlink()
    # A stale locator must fail before any network access.
    profile.write_bytes(plistlib.dumps(migrated | {"credential": "00000000-0000-4000-8000-000000000000"}))
    try:
        assert "missing from Keychain" in cli("list").stderr and not server.seen
    finally:
        profile.write_bytes(locator)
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
    cli("resume", "Desktop", "--view-only", "--mute", "--stats", "--seconds", "15")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["localAudioPlayMode"] == ["1"]
    for flag in [("--codec", "hevc"), ("--codec", "av1"), ("--hdr",)]:
        result = cli("resume", *flag)
        assert "codec" in result.stderr or "HDR" in result.stderr
        assert not any(path in ("/resume", "/launch") for path, _ in server.seen)
    server.codecs = 0x30101  # AV1 Main8/Main10, HEVC Main and H.264
    cli("resume", "--resolution", "720p", "--fps", "120", "--bandwidth", "10")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["mode"] == ["1280x720x120"]
    cli("resume", "--resolution", "auto", "--fps", "120", "--bandwidth", "10")
    assert server.seen[-1][0] == "/resume" and server.seen[-1][1]["mode"] == ["1920x1080x120"]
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
    gui_profile.write_bytes(plistlib.dumps(record))
    gui_profile.chmod(0o600)
    assert gui("busy", 11) == library
    for mode in ("read-both", "read-disconnect", "read-apps-http", "read-info-http", "read-revoked"):
        assert gui(mode) == library and not plain.seen
        assert len({query["uuid"][0] for _, query in server.seen}) == 2
    assert set(plistlib.loads(gui_profile.read_bytes())) == {"version", "credential"}
    for order, value in [("quit-stop-first", 1), ("quit-save-first", 0)]:
        assert gui(order) == library
        options = plistlib.loads(gui_profile.read_bytes())["settings"]
        assert options["relative"] == options["hostAudio"] == value
    assert gui("closing-quit", 42) == library
    # Each of the nine streams refreshes the app list only after its teardown.
    assert gui("closing", 42, loads=10) == library * 10
    assert not gui("changed-pairing") and not plain.seen
    assert gui("stale", 42) == validated
    assert gui("replaced") == library + ["/applist"]
    assert gui("wake-cancel", 42) == library
    assert gui("wake-idle", 42) == validated
    assert gui("wake-retry", 42) == library + ["/applist", "/serverinfo", "/resume"] * 2
    assert gui("quality") == validated + ["/launch"]
    assert server.seen[-1][1]["mode"] == ["3840x2160x120"]
    assert gui("restored", loads=2) == library + library
    assert gui("adapt-cancel", 42) == library
    assert gui("adapt-close", 42, loads=2) == library + library
    assert gui("adapt-sleep-close", 42, loads=2) == library + library
    assert gui("adapt-sleep", 42) == validated + ["/resume"]
    assert gui("adapt-sleep-early-wake", 42) == validated + ["/resume"]
    assert gui("adapt-replaced", 42) == library + ["/applist"]
    assert gui("adapt-resume", 42) == validated + ["/resume"]
    assert server.seen[-1][1]["mode"] == ["3840x2160x120"]
    saved = plistlib.loads(gui_profile.read_bytes())
    assert saved["settings"] == {"height": 2160, "fps": 120, "codec": 0, "mbps": 0, "bandwidth": 10, "adapt": 1, "upscale": 0,
                                 "sharpen": 1, "hdr": 0, "hostAudio": 1, "viewOnly": 1, "relative": 1}
    # Auto follows the retry budget, including after sleep. A new session
    # starts with the saved link speed again. Input stays view-only.
    assert gui("auto", 42) == validated + ["/resume"]
    assert server.seen[-1][1]["mode"] == ["1920x1080x120"]
    auto = plistlib.loads(gui_profile.read_bytes())["settings"]
    assert auto["height"] == 0 and auto["adapt"] == 1 and auto["bandwidth"] == 10
    for mode in ("adapt-auto", "adapt-sleep-auto"):
        assert gui(mode, 42) == validated + ["/resume"]
        assert server.seen[-1][1]["mode"] == ["1280x720x120"]
        assert plistlib.loads(gui_profile.read_bytes())["settings"] == auto
    assert gui("active", 42) == validated + ["/resume"]
    assert server.seen[-1][1]["mode"] == ["1920x1080x120"]
    # Malformed video settings must not disable view-only.
    saved["settings"]["codec"] = ["invalid"]
    gui_profile.write_bytes(plistlib.dumps(saved))
    for mode, running, path in [("idle", 0, "/launch"), ("active", 42, "/resume")]:
        assert gui(mode, running) == validated + [path]
        assert server.seen[-1][1]["appid"] == ["42"]
        assert server.seen[-1][1]["mode"] == ["1920x1080x60"]
        assert server.seen[-1][1]["localAudioPlayMode"] == ["1"]
    assert not gui("forget") and not gui_profile.exists() and not plain.seen
    # Use a DNS name for a listener bound only to IPv4. The handoff to
    # Moonlight must use the actual TLS peer on both launch and resume.
    named = gui_state / f"localhost-{http_port}.plist"
    named.write_bytes(plistlib.dumps(record))
    named.chmod(0o600)
    for running, path in [(0, "/launch"), (42, "/resume")]:
        assert gui("peer", running, "localhost") == ["/applist", "/serverinfo", path]
    assert not gui("forget", name="localhost") and not named.exists()
    cli("forget", "--confirm", success=True)
    assert not profile.exists() and not server.seen and not plain.seen
    profile.write_bytes(locator)
    profile.chmod(0o600)
    assert "missing from Keychain" in cli("list").stderr and not server.seen
    record["pin"] = base64.b64encode(bytes(32)).decode()
    profile.write_bytes(plistlib.dumps(record))
    assert "/applist failed" in cli("list").stderr
    assert not server.seen and not plain.seen  # A bad pin must fail without HTTP fallback.
    gui_profile.write_bytes(plistlib.dumps(record))
    gui_profile.chmod(0o600)
    assert not gui("identity") and not plain.seen
    assert not gui("forget") and not gui_profile.exists()
    cli("forget", "--confirm", success=True)
    assert not profile.exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Sunshine) as server:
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
                try:
                    run(state, server, plain)
                finally:
                    # A test failure must not strand the fixture credentials.
                    for folder, name in [(state, "127.0.0.1"), (state / "gui", "127.0.0.1"),
                                         (state / "gui", "localhost")]:
                        if (folder / f"{name}-{plain.server_port}.plist").is_file():
                            host = f"{name}:{plain.server_port}"
                            cmd = ([".build/bloodmoon", "forget", host, "--confirm"] if folder == state else
                                   [".build/library-test", "forget", host])
                            subprocess.run(cmd, env={**os.environ, "BLOODMOON_STATE_DIR": str(folder)},
                                           capture_output=True, timeout=15, check=True)
        print("PASS: CLI and AppKit Keychain migration, per-host settings, forgetting, wake recovery, pairing, cancel, mutual TLS, launch, resume, stale sessions and pin mismatch")
