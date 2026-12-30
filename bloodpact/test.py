"""Black-box tests against disposable loopback endpoints. No VPN required."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
from contextlib import contextmanager
from threading import Thread

EXE = Path(__file__).resolve().parent / ".build" / ("bloodpact.exe" if os.name == "nt" else "bloodpact")


def address(port):
    return f"127.0.0.1:{port}"


@contextmanager
def local():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        yield sock


@contextmanager
def server(key, count=1, success=True):
    with local() as a, local() as b:
        ports = [s.getsockname()[1] for s in (a, b)][:count]
    with subprocess.Popen([EXE, "serve", key, *map(address, ports)], stderr=subprocess.PIPE) as child:
        try:
            assert child.stderr.readline().startswith(b"Bloodpact ready")
            yield ports
            assert child.wait(timeout=9) == (0 if success else 1)
        finally:
            if child.poll() is None:
                child.kill()


def run(*args, status=0, data=None):
    p = subprocess.run([EXE, *args], input=data, capture_output=True, timeout=15)
    assert p.returncode == status, (p.returncode, p.stdout, p.stderr)
    return [json.loads(line) for line in p.stdout.splitlines()]


def relay(sock, port, sizes, drop_pings=0):
    # Either lose the initial pings or the second eight-packet media group.
    drop_group = drop_pings == 0
    peer = ("127.0.0.1", port)
    client = None
    sock.settimeout(2)
    while True:
        try:
            data, addr = sock.recvfrom(2048)
        except socket.timeout:
            return
        if addr == peer:
            if data[0] == 23 and len(data) > 128:
                sizes.append(len(data))
                if drop_group and 9 <= len(sizes) <= 16:
                    continue
            sock.sendto(data, client)
        else:
            client = addr
            if drop_pings and data[0] == 23:
                drop_pings -= 1
                continue
            sock.sendto(data, peer)


def check(key, wrong):
    with server(key, 2) as (a, b):
        rows = run("compare", key, address(a), address(b), "--reverse", "--seconds", "1", "--profile", "dialup")
        assert [r["path"] for r in rows] == ["tailscale", "direct"]
        for r in rows:
            assert r["status"] == "ok" and r["scheduled_groups"] == 10
            assert r["received_packets"] == r["sent_packets"] == r["complete_groups"] > 0
            assert 0 < r["echoes"] <= r["pings"] <= 10
            assert r["rtt_p50_us"] <= r["rtt_p95_us"] <= r["rtt_p99_us"] <= r["rtt_max_us"]

    with server(key, success=False) as (port,):
        row, = run("probe", wrong, address(port), "--seconds", "1", status=1)
        assert row["status"] == "handshake_failed" and row["pings"] == row["received_packets"] == 0
        assert row["max_gap_us"] is None and row["rtt_p95_us"] is None

    # A silent first leg must never claim victory or suppress the other leg.
    with local() as silent, server(key) as (port,):
        a, b = run("compare", key, address(silent.getsockname()[1]), address(port),
                   "--seconds", "1", "--profile", "plane", status=1)
        assert a["status"] == "handshake_failed" and b["status"] == "ok" and b["profile"] == "plane"

    with local() as proxy, server(key) as (port,):
        sizes = []
        worker = Thread(target=relay, args=(proxy, port, sizes))
        worker.start()
        row, = run("probe", key, address(proxy.getsockname()[1]), "--seconds", "1")
        worker.join(timeout=4)
        assert not worker.is_alive() and set(sizes) == {912 + 8 + 13 + 16}
        assert row["sent_packets"] == len(sizes) == row["received_packets"] + 8
        assert row["received_packets"] == 8 * row["complete_groups"]

    # The first 1.8 seconds of a three-second trial disappear. A sender
    # that starts at slot zero will overrun the client or replay stale slots.
    with local() as proxy, server(key) as (port,):
        worker = Thread(target=relay, args=(proxy, port, [], 18))
        worker.start()
        row, = run("probe", key, address(proxy.getsockname()[1]), "--profile", "dialup", "--seconds", "3")
        worker.join(timeout=4)
        assert not worker.is_alive() and row["status"] == "ok"
        assert 0 < row["sent_packets"] == row["received_packets"] <= 12
        assert row["max_gap_us"] >= 1_800_000

    rows = run("budget", data=b"packet,912\npacket,913\nstream,3840,2160,120/1,2\n")
    assert [r["link_bps"] for r in rows] == [10000000, 1000000, 56000]
    assert rows[0]["fits_average"] and not rows[-1]["fits_average"]
    assert rows[-1]["missed_intervals"] == 2
    run("budget", data=b"packet,3\nstream,1920,1080,120/1,1\n", status=2)
    run("budget", data=b" " * 131073 + b"packet,1\nstream,3840,2160,120/1,1\n", status=2)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        paths = [Path(folder) / name for name in ("trial.key", "wrong.key")]
        for path in paths:
            with path.open("xb") as f:
                path.chmod(0o600)
                f.write(os.urandom(32))
        check(*paths)
    print("Bloodpact loopback and trace checks passed")
