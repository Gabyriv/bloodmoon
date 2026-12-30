"""Exercise the CLI and AppKit library against private, authenticated loopback endpoints."""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import os
from contextlib import contextmanager
from pathlib import Path
import plistlib
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit


READS = ["/applist", "/serverinfo"]


def ordered(seen):
    """The two reads of a load or an attempt overlap and arrive in either order. List each pair as in READS."""
    end = len(seen)
    while end > 1:
        pair = sorted(seen[end - 2:end], key=lambda request: request[0])
        if [path for path, _ in pair] == READS:
            seen[end - 2:end] = pair
            end -= 1
        end -= 1
    return seen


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
        if isinstance(mode, str) and mode.startswith("read-") and url.path in READS:
            # Both authenticated reads must arrive before either can finish.
            self.server.readers.wait(timeout=4)
            if mode in ("read-disconnect", "read-apps-http", "read-info-http"):
                fail = "/serverinfo" if mode == "read-info-http" else "/applist"
                if url.path != fail:
                    # Check that the client cancels the other read. Replying
                    # here races with that cancellation and can break the pipe.
                    self.connection.settimeout(4)
                    if not self.rfile.read(1):
                        self.server.aborted.set()
                elif mode == "read-disconnect":
                    self.close_connection = True
                else:
                    self.send_error(503)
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
            # Only the status check during resume should see the session end.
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


class Returning(Sunshine):
    """A host that takes its time, never replies to one request, or drops one."""

    def do_GET(self):
        path = urlsplit(self.path).path
        if path in READS and (self.server.hold in READS or self.server.lose in READS):
            self.server.readers.wait(timeout=4)  # Lose one read while the other has arrived too.
        if path in (self.server.hold, self.server.lose):
            self.server.seen.append((path, None))
            self.close_connection = True
            if path == self.server.lose:
                self.server.lose = None
            else:
                self.server.reached.set()
                self.connection.settimeout(20)
                self.rfile.read(1)
            return
        if path in READS:
            self.server.reading.append(path)
        elif self.server.reading:
            self.server.early = True  # No launch or resume may overlap a read.
        time.sleep(self.server.delay if self.server.slow in (None, path) else 0)
        if path in READS:
            self.server.reading.remove(path)
        super().do_GET()
        if path == "/serverinfo" and self.server.switch:
            self.server.running = self.server.switch  # Another client changes apps.


class Gate:
    """A loopback port in front of a host that can refuse, ignore or delay connections."""

    def __init__(self, host, address="127.0.0.1", port=0):
        self.host, self.listener, self.address, self.port = host, None, address, port
        self.delay, self.accepted, self.closing, self.then = 0, [], None, self.refuse
        self.answer()

    def refuse(self):
        listener, self.listener = self.listener, None
        if listener:
            listener.close()

    def ignore(self):
        # macOS drops a SYN sent to a port that is bound but not listening.
        self.refuse()
        self.listener = socket.socket(socket.AF_INET6 if ":" in self.address else socket.AF_INET)
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind((self.address, self.port))
        self.port = self.listener.getsockname()[1]

    def answer(self):
        if not self.listener:
            self.ignore()
        self.listener.settimeout(0.02)
        self.listener.listen()
        threading.Thread(target=self.accept, args=(self.listener,), daemon=True).start()

    def accept(self, listener):
        while listener is self.listener:
            try:
                client, _ = listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            self.accepted.append(time.monotonic())
            if len(self.accepted) == self.closing:
                self.then()
            threading.Thread(target=self.carry, args=(client,), daemon=True).start()

    def carry(self, client):
        with client, socket.create_connection(self.host.server_address) as server:
            hello = client.recv(65536)
            if self.delay:
                self.host.reached.set()
                time.sleep(self.delay)
            try:
                server.sendall(hello)
            except OSError:
                return
            back = threading.Thread(target=self.pump, args=(server, client), daemon=True)
            back.start()
            self.pump(client, server)
            back.join()

    @staticmethod
    def pump(source, sink):
        try:
            while data := source.recv(65536):
                sink.sendall(data)
            sink.shutdown(socket.SHUT_WR)
        except OSError:
            pass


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
        ordered(server.seen)
        return result

    def gui(mode, running=0, name="127.0.0.1"):
        server.seen, plain.seen = [], []
        server.library, server.running = mode, running
        if mode.startswith("play-"):  # The same faults, before a launch.
            server.library = mode.removeprefix("play-")
        if server.library.startswith("read-"):
            server.readers = threading.Barrier(2)
            server.aborted = threading.Event()
        plain.wait_for_pin = mode == "cancel"
        result = subprocess.run(
            [".build/library-test", mode, f"{name}:{http_port}"],
            env={**os.environ, "BLOODMOON_STATE_DIR": str(gui_state)},
            capture_output=True, text=True, timeout=20)
        assert result.returncode == 0, f"{mode}: {result.stderr}"
        assert "pairing PIN:" not in result.stderr
        if mode.endswith("-http"):
            assert f"{READS['-info-' in mode]} failed (HTTP 503" in result.stderr
        if mode.endswith(("read-disconnect", "-http")):
            assert server.aborted.wait(timeout=2)
        plain.wait_for_pin = server.library = False
        return [path for path, _ in ordered(server.seen)]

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
    assert [path for path, _ in server.seen] == READS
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
    library = READS
    validated = library + READS
    # Cancel during DNS on first use, then with both library reads in flight.
    # Only the fresh retry following the second cancel may reach the host.
    dns_profile = gui_state / f"studio.test-{http_port}.plist"
    assert not gui("cancel-lookup", name="studio.test") and not plain.seen and not dns_profile.exists()
    for mode in ("cancel-lookup", "late-cleanup"):
        dns_profile.write_bytes(plistlib.dumps(record))
        dns_profile.chmod(0o600)
        try:
            assert gui(mode, name="studio.test") == library and not plain.seen
        finally:
            if dns_profile.exists():
                gui("forget", name="studio.test")
    gui_profile.write_bytes(plistlib.dumps(record))
    gui_profile.chmod(0o600)
    assert gui("busy", 11) == library
    for mode in ("read-both", "read-disconnect", "read-apps-http", "read-info-http", "read-revoked"):
        assert gui(mode) == library and not plain.seen
        assert len({query["uuid"][0] for _, query in server.seen}) == 2
        assert gui("play-" + mode) == READS + ["/launch"] * (mode == "read-both") and not plain.seen
    assert set(plistlib.loads(gui_profile.read_bytes())) == {"version", "credential"}
    for order, value in [("quit-stop-first", 1), ("quit-save-first", 0)]:
        assert gui(order) == library
        options = plistlib.loads(gui_profile.read_bytes())["settings"]
        assert options["relative"] == options["hostAudio"] == value
        assert options["gamepads"] == 1
    assert gui("closing-quit", 42) == library
    # Each of the nine streams refreshes the app list only after its teardown.
    assert gui("closing", 42) == library * 10
    assert not gui("changed-pairing") and not plain.seen
    assert gui("stale", 42) == validated
    assert gui("replaced") == validated
    assert gui("wake-cancel", 42) == library
    assert gui("wake-idle", 42) == validated
    assert gui("wake-retry", 42) == library + (READS + ["/resume"]) * 2
    assert gui("quality") == validated + ["/launch"]
    assert server.seen[-1][1]["mode"] == ["3840x2160x120"]
    assert gui("restored") == library + library
    for mode in ("setup-cancel", "setup-ordinary", "setup-late", "setup-changed", "setup-other", "setup-expired"):
        assert gui(mode, 42) == library * 2
    assert gui("setup-retry", 42) == library + validated + ["/resume"]
    assert gui("adapt-cancel", 42) == library
    assert gui("adapt-close", 42) == library + library
    assert gui("adapt-sleep-close", 42) == library + library
    assert gui("adapt-sleep", 42) == validated + ["/resume"]
    assert gui("adapt-sleep-early-wake", 42) == validated + ["/resume"]
    assert gui("adapt-replaced", 42) == validated
    assert gui("adapt-resume", 42) == validated + ["/resume"]
    assert server.seen[-1][1]["mode"] == ["3840x2160x120"]
    saved = plistlib.loads(gui_profile.read_bytes())
    assert saved["settings"] == {"height": 2160, "fps": 120, "codec": 0, "mbps": 0, "bandwidth": 10, "adapt": 1, "upscale": 0,
                                 "sharpen": 1, "hdr": 0, "hostAudio": 1, "viewOnly": 1, "relative": 1, "gamepads": 0}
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


# What the host must see after a wake, by mode. The names say what happens to
# the connection, or which action interrupts it, and when.
RESUME = READS + ["/resume"]
PHASES = {"refuse": [], "ignore": [], "lookup": [], "tls": [], "applist": READS, "serverinfo": READS, "resume": RESUME}
RETURNS = {
    "back-never-refuse": [], "back-never-ignore": [], "back-over-refuse": [], "back-over-ignore": [],
    **{f"back-late-{how}-{when}": RESUME for how in ("ignore", "refuse") for when in ("8", "4", "2", "last", "wake")},
    "back-refuse": RESUME, "back-ignore": RESUME, "back-refuse-name": RESUME,
    "back-refuse-pairing": [], "back-refuse-key": [], "back-refuse-other": READS, "back-refuse-idle": READS,
    "back-refuse-applist": RESUME, "back-refuse-serverinfo": RESUME, "back-refuse-resume": READS + RESUME,
    "back-drop-applist": READS[1:] + RESUME, "back-drop-serverinfo": READS[:1] + RESUME,
    "back-slow-tls": RESUME, "back-slow-reply": RESUME,
    "back-lag-other": ["/serverinfo"] + READS,
    "back-stall-tls": RESUME, "back-stall-applist": READS + RESUME,
    "back-early-refused": RESUME * 3,
    "back-lose-applist": READS + RESUME, "back-lose-resume": RESUME * 2,
    **{f"back-{act}-{phase}": seen + (RESUME if act == "sleep" else [])
       for act in ("cancel", "quit", "sleep") for phase, seen in PHASES.items()},
}


def reconnect(state, mode, expected, record, contexts):
    """Drive one recovery against its own host and compare that host's record of requests."""
    act, phase = mode.split("-")[1], mode.split("-")[-1]
    silent = "ignore" in mode
    name = "studio.test" if phase in ("name", "lookup") else "127.0.0.1"
    folder = state / mode
    folder.mkdir(mode=0o700)
    hosts = []
    for context in contexts:
        host = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Returning)
        host.socket = context.wrap_socket(host.socket, server_side=True)
        host.daemon_threads, host.handle_error = True, lambda *args: None
        host.library, host.running, host.seen = True, 42, []
        host.hold, host.lose, host.delay, host.reached = None, None, 0, threading.Event()
        host.slow, host.reading, host.early, host.readers = None, [], False, threading.Barrier(2)
        host.switch = None
        hosts.append(host)
    host, impostor = hosts
    with serving(host), serving(impostor):
        gate = Gate(host)
        host.https_port = impostor.https_port = gate.port
        profile = folder / f"{name}-{gate.port}.plist"
        profile.write_bytes(plistlib.dumps(record | {"httpsPort": str(gate.port)}))
        profile.chmod(0o600)

        def down():
            host.seen, gate.accepted, quiet[:] = [], [], []
            if act == "early":
                pass  # It answers, and like any host here refuses /resume.
            elif act == "slow":
                gate.delay, host.delay = (2.5, 0) if phase == "tls" else (0, 2.5)
            elif act == "lag":
                host.slow, host.delay, host.switch = "/applist", 0.6, 99
            elif act == "lose":
                host.lose = "/" + phase
            elif act in ("refuse", "drop") and phase in ("applist", "serverinfo"):
                pass  # The library loses this one connection itself.
            elif act == "refuse" and phase == "resume":
                gate.closing = 2  # Refuse its connection after both reads.
            elif phase == "tls":
                gate.delay = 20
            elif phase in ("applist", "serverinfo", "resume"):
                host.hold = "/" + phase
            elif silent:
                gate.ignore()
            elif phase not in ("name", "lookup"):
                gate.refuse()

        def answer():
            gate.delay, gate.closing, host.hold = 0, None, None
            gate.host = impostor if phase == "key" else host
            host.running = {"other": 99, "idle": 0}.get(phase, 42)
            if not gate.listener or silent:
                gate.answer()
            gate.opened = time.monotonic()
            quiet[:] = [list(host.seen), len(gate.accepted)]

        quiet = []
        command = [".build/library-test", mode, f"{name}:{gate.port}"]
        env = {**os.environ, "BLOODMOON_STATE_DIR": str(folder)}
        with tempfile.TemporaryFile("w+") as errors:
            client = subprocess.Popen(command, env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors)
            timer = threading.Timer(90, client.kill)
            timer.start()
            launches = None
            for line in client.stdout:
                request = line.split()
                if request[0] == "launches":
                    launches = int(request[1])
                    continue
                if request[0] == "down":
                    down()
                elif request[0] == "answer":
                    answer()
                elif request[0] == "reached" and phase in ("tls", "applist", "serverinfo", "resume"):
                    assert host.reached.wait(5), f"{mode}: the host never got that far"
                elif request[0] == "quiet":
                    assert quiet == [host.seen, len(gate.accepted)], f"{mode}: a request followed"
                client.stdin.write("ok\n")
                client.stdin.flush()
            code = client.wait()
            timer.cancel()
            errors.seek(0)
            text = errors.read()
        gate.refuse()
        if profile.exists():  # A failure must not strand the fixture credentials.
            subprocess.run([command[0], "forget", command[2]], env=env, capture_output=True, timeout=15)
        assert code == 0 and launches is not None, f"{mode}: {text}"
        seen = [path for path, _ in ordered(host.seen)]
        assert seen == expected and not host.early and not impostor.seen, f"{mode}: the host saw {seen}"
        # Every /resume follows its own fresh reads, and no attempt sends two.
        resumes = [i for i, path in enumerate(seen) if path == "/resume"]
        assert all(seen[i - 2:i] == READS for i in resumes) and len(resumes) <= launches, f"{mode}: {seen}"
        one = act == "refuse" and phase in ("applist", "serverinfo")  # Its failure abandons the other read.
        if seen and not one and act not in ("cancel", "quit", "sleep", "stall"):
            # No try is abandoned while its connection makes progress.
            assert len(gate.accepted) == len(seen), f"{mode}: {len(gate.accepted)} connections"
        if act == "late" or phase in ("refuse", "ignore", "name", "other", "idle") and act in ("refuse", "ignore"):
            found = gate.accepted[0] - gate.opened
            # A refusal is retried twice a second. The kernel repeats a SYN.
            # After the search, the host returns as one of the delays begins.
            most = int(phase) + 1 if phase.isdigit() else 2.5 if silent else 1
            assert found < most, f"{mode}: found after {found:.2f} s"
    return mode


# Names with several addresses, as tests/addresses.h spells them, and the one
# that must serve each step: the library, a launch and a reconnect.
ADDRESSES = {
    "address-silent": ("6x-4", "444"), "address-ipv4": ("4", "444"), "address-ipv6": ("6", "666"),
    "address-both": ("6-4", "666"), "address-refused": ("6-4", "444"), "address-moves": ("6-4", "464"),
    "address-second-ipv4": ("4x-4", "444"), "address-second-ipv6": ("6x-6", "666"),
    "address-many-ipv4": ("6x-4x-6x-6x-4", "444"), "address-many-ipv6": ("6x-4x-6x-4x-6", "666"),
    "address-late-ipv4": ("6-4l", "666"), "address-late-ipv6": ("6l-4", "444"), "address-late-silent": ("6x-4l", "444"),
    "address-lost": ("6x-4-6", "466"), "address-lost-silent": ("6x-4-6", "466"),
    "address-drop": ("6x-4-6", "444"), "address-stall": ("6x-4-6", "444"), "address-reuse": ("6x-4", "444"),
    "address-none": ("6x-4x-6x-4x", ""), "address-none-late": ("6xl-4x", ""), "address-key": ("6-4", "6"),
    "address-slow-applist": ("4", "444"), "address-slow-serverinfo": ("4", "444"), "address-single": ("4", "444"),
    "address-single-slow": ("4", "444"),
}


def addresses(state, mode, record, contexts):
    """Load, play and reconnect over a name's addresses and compare what each of them saw."""
    name, plan = ADDRESSES[mode]
    folder = state / mode
    folder.mkdir(mode=0o700)
    plans = [plan]
    if mode == "address-moves":  # Two computers share this name, and move in opposite directions.
        plans.append(plan.translate(str.maketrans("46", "64")))
    computers = []
    for plan in plans:
        gates = {}
        for family, address in (("4", "127.0.0.1"), ("6", "::1")):
            server, handler = http.server.ThreadingHTTPServer, Returning
            if mode.startswith("address-single"):  # It serves one connection until the client closes it.
                server, handler = http.server.HTTPServer, type("Kept", (Returning,), {"protocol_version": "HTTP/1.1"})
            host = server(("127.0.0.1", 0), handler)
            host.hold = host.lose = None
            host.slow = "/" + mode.split("-")[-1] if "-slow-" in mode else None
            host.delay, host.reached, host.reading, host.early = 0.3 if host.slow else 0, threading.Event(), [], False
            if mode == "address-single-slow":  # Both replies together take longer than one may.
                host.delay = 2.6
            # The preferred address can belong to another machine.
            context = contexts[mode == "address-key" and family == "6"]
            host.socket = context.wrap_socket(host.socket, server_side=True)
            host.daemon_threads, host.handle_error = True, lambda *args: None
            host.library, host.running, host.seen = "peer", 0, []
            threading.Thread(target=host.serve_forever, daemon=True).start()
            gates[family] = Gate(host, address, gates["4"].port if gates else 0)
            host.https_port = gates["4"].port
        profile = folder / f"{name}.test-{host.https_port}.plist"
        profile.write_bytes(plistlib.dumps(record | {"httpsPort": str(host.https_port)}))
        profile.chmod(0o600)
        computers.append((host.https_port, gates, plan))
    computers.sort(key=lambda computer: computer[0])  # The client uses the same order.
    paths = {"library": ["/applist", "/serverinfo"], "launch": READS + ["/launch"], "resume": RESUME}
    steps = [(gates, *step) for _, gates, plan in computers for step in zip(paths, plan)]
    command = [".build/library-test", mode, f"{name}.test:{computers[0][0]}"]
    peers, turns = [], iter(steps)
    env = {**os.environ, "BLOODMOON_STATE_DIR": str(folder)}
    with tempfile.TemporaryFile("w+") as errors:
        client = subprocess.Popen(command, env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors)
        timer = threading.Timer(60, client.kill)
        timer.start()
        for line in client.stdout:
            word, *peer = line.split()
            if peer:
                peers += peer
                continue
            gates, step, serving = next(turns)
            assert word == step, f"{mode}: {word} instead of {step}"
            for family, gate in gates.items():
                gate.host.running = 42 if step == "resume" else 0
                gate.closing = None
                if mode in ("address-drop", "address-stall") and step != "library":
                    setattr(gate.host, "lose" if mode == "address-drop" else "hold", f"/{step}")
                if mode.startswith("address-lost") and step != "library" and family == "4":
                    gate.answer()
                    gate.closing = len(gate.accepted) + 2  # It answers both reads, then goes away.
                    gate.then = gate.ignore if mode == "address-lost-silent" else gate.refuse
                elif family != serving and mode in ("address-refused", "address-moves"):
                    gate.refuse()
                elif not gate.listener:
                    gate.answer()
            client.stdin.write("ok\n")
            client.stdin.flush()
        code = client.wait()
        timer.cancel()
        errors.seek(0)
        if any(folder.glob("*.plist")):  # A failure must not strand the fixture credentials.
            subprocess.run([command[0], "address-forget", command[2]], env=env, capture_output=True, timeout=15)
        assert code == 0, f"{mode}: {errors.read()}"
    answered = [] if mode in ("address-drop", "address-stall") else [family for _, step, family in steps if step != "library"]
    if mode.startswith("address-lost"):
        answered.pop()  # A recovery doesn't look for another address before /resume.
    assert peers == [{"4": "127.0.0.1", "6": "::1"}[family] for family in answered], f"{mode}: {peers}"
    for _, gates, _ in computers:
        for family, gate in gates.items():
            gate.refuse()
            gate.host.shutdown()
            seen = [path for path, _ in ordered(gate.host.seen)]
            assert not gate.host.early, f"{mode}: a request overlapped a read"
            expected = sum((paths[step] for g, step, at in steps if g is gates and at == family), [])
            if mode.startswith("address-lost"):  # Only Play goes on at the next address.
                expected = READS * 3 if family == "4" else ["/launch"]
            # A state that is old by /resume is read again. A host with one connection takes either read first.
            if family == "4" and (mode == "address-slow-applist" or
                                  mode == "address-single-slow" and seen[-4] == "/serverinfo"):
                expected[-3:-3] = ["/serverinfo"]
            if mode == "address-reuse" and family == "4":
                expected += READS
            if mode == "address-key":  # Neither machine may see a request, nor the right one a connection.
                assert not seen and bool(gate.accepted) == (family == "6"), f"{mode}: {family} saw {seen}"
            else:  # One request for each connection. A lost race never becomes one.
                assert seen == expected and len(gate.accepted) == len(seen), f"{mode}: {family} saw {seen}"


def returns(state, only=""):
    """Losing and finding the host, in every mode at once since they mostly wait."""
    def certificate(name, bits):
        openssl("req", "-x509", "-newkey", f"rsa:{bits}", "-nodes", "-subj", f"/CN=Test {name}",
                "-keyout", state / f"{name}.key", "-out", state / f"{name}.crt", "-days", "1")
        return state / f"{name}.crt", state / f"{name}.key"

    cert, key = certificate("Client", 4096)
    contexts = []
    for name in ("Host", "Impostor"):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(*certificate(name, 2048))
        context.load_verify_locations(cafile=str(cert))
        context.verify_mode = ssl.CERT_REQUIRED
        contexts.append(context)
    public = openssl("x509", "-in", state / "Host.crt", "-pubkey", "-noout")
    der = openssl("pkey", "-pubin", "-outform", "DER", data=public)
    record = dict(id="1234567890ABCDEF", cert=cert.read_text(), key=key.read_text(),
                  pin=base64.b64encode(hashlib.sha256(der).digest()).decode())
    modes = {mode: seen for mode, seen in RETURNS.items() if mode.startswith(only)}
    names = [mode for mode in ADDRESSES if mode.startswith(only)]
    failures = []
    with ThreadPoolExecutor(16) as pool:
        for job in [pool.submit(reconnect, state, mode, seen, record, contexts) for mode, seen in modes.items()] + [
                pool.submit(addresses, state, mode, record, contexts) for mode in names]:
            if error := job.exception():
                failures.append(f"{type(error).__name__}: {error}")
    assert (modes or names) and not failures, "\n".join(failures)
    if modes:
        print(f"PASS: {len(modes)} ways to lose the host and find it again, with one fresh check for every /resume")
    if names:
        print(f"PASS: {len(names)} sets of addresses, with one connection for every request")


if __name__ == "__main__":
    # Run only these with "python3 tests/host.py back-" or "address-", or name one mode.
    with tempfile.TemporaryDirectory() as directory:
        returns(Path(directory), "".join(sys.argv[1:]))
    if sys.argv[1:]:
        sys.exit()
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
