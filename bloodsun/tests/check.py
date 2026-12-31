"""Run the Blood scheduler against a separately linked C test clock."""
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify import check_report, read_id


def run(*args, fault=0, code=0, keys=b""):
    result = subprocess.run([*sys.argv[1:], *args], capture_output=True, timeout=40, input=keys,
                            env={**os.environ, "SUN_TEST_FAULT": str(fault)})
    assert result.returncode == code, (result.returncode, result.stderr[:400])
    return result


def reject(fn, *args):
    try:
        fn(*args)
    except ValueError:
        return
    raise AssertionError("expected validation failure")


# Only the fixture models an interactive Store launch with piped input.
for keys in (b"", b"\r\n", b"desktop 1\n", b"1 --save\n"):
    assert b"Running the pattern" not in run(keys=keys).stdout
for keys, size in [(b"1\r\n", b"3840 x 2160"), (b"2\n", b"1920 x 1080")]:
    quick = run(keys=keys).stdout.split(b"Running the pattern")[-1]
    assert size in quick and b"600 of 600 frames" in quick and b"120.0 fps" in quick
    assert b"Press Enter to close" in quick
assert b"could not finish" in run(keys=b"1\n", fault=3, code=1).stdout
print("PASS interactive cancellation, pattern selection, reporting and failure")

cells = run("list").stdout.splitlines()
assert len(cells) == 7200
for i, row in enumerate(cells):
    line = bytes(235 if bit == ord("1") else 16 for bit in row for _ in range(16))
    assert read_id(line * 16) == i
reject(read_id, bytes(4096))
reject(read_id, (line[:-16] + bytes([251-line[-1]]) * 16) * 16)

trial = ("pattern", "4k", "--seconds", "60")
report = json.loads(run(*trial, "--frames", "--warmup").stdout)
assert report["warmup_frames"] == 8 and report["encoded_millifps"] == 120000
assert report["present_to_bitstream_us"]["p99"] == 1500
assert [frame["slot"] for frame in report["frames"]] == list(range(7200))
mode = ("hevc", 24000 + 7199 * 3530, 3840, 2160, 120, 7200)
check_report(report, *mode)
for key in ("skipped_slots", "late_slots", "encoded_bytes", "encoded", "elapsed_us"):
    reject(check_report, {**report, key: 1}, *mode)
trace = run(*trial, "--trace")
assert json.loads(trace.stderr)["warmup_frames"] == 0
lines = trace.stdout.splitlines()
assert len(lines) == 7201 and lines[0] == b"packet,24000" and lines[-1] == b"stream,3840,2160,120/1,7200"

short = ("pattern", "4k", "--seconds", "1")
saved = json.loads(run(*short, "--frames", fault=5).stdout)
assert saved["frames"][-1]["ready_us"] < 1_000_000 < saved["elapsed_us"] == 1_000_137
short_mode = ("hevc", 24000 + 119 * 3530, 3840, 2160, 120, 120)
check_report(saved, *short_mode)
reject(check_report, {**saved, "late_slots": 1}, *short_mode)
for elapsed in (999_999, None, "1000137"):
    reject(check_report, {**saved, "elapsed_us": elapsed}, *short_mode)
slow = json.loads(run(*short, fault=1).stdout)
assert slow["skipped_slots"] == 3 and slow["late_slots"] == 2 and slow["over_budget_frames"] == 1
assert not run(*short, "--trace", fault=1, code=1).stdout
idle = json.loads(run(*short, fault=2, code=1).stdout)
assert idle["encoded"] == 0 and idle["present_to_bitstream_us"] is None and idle["pointer_updates"] > 0
for failure in (3, 4):
    assert not run(*short, fault=failure, code=1).stdout
print("PASS Blood/C clock, 7200 markers, timing report, trace, skipped slots and errors")
