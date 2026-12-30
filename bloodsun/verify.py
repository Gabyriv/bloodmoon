"""Decode a saved Bloodsun pattern. No desktop, GPU, host or network needed."""
import argparse
import json
from pathlib import Path
import subprocess


def read_id(tile):
    # Decode the centers of the 16 luma cells, leaving a margin for ringing.
    values = []
    for x in range(0, 256, 16):
        total = sum(sum(tile[256*y+x+4:256*y+x+12]) for y in range(4, 12))
        values.append(total // 64)
    black, white = values[:2]
    if white - black < 100 or any(abs(v - (black + white) / 2) < 25 for v in values[2:]):
        raise ValueError("indistinct marker")
    bits = [2 * v > black + white for v in values[2:]]
    if sum(bits) % 2:
        raise ValueError("marker parity error")
    return sum(int(value) << i for i, value in enumerate(bits[:-1]))


def check_report(report, codec, byte_count, width, height, fps, count):
    # Match the run by mode, byte length and frame count. A bare elementary
    # stream has no reliable wall clock or evidence of real-time acquisition.
    expected = {"source": "pattern", "codec": codec, "width": width, "height": height,
                "requested_fps": fps, "slots": count, "encoded": count,
                "encoded_bytes": byte_count, "skipped_slots": 0, "late_slots": 0}
    if not isinstance(report, dict):
        raise ValueError("expected a JSON host report")
    for key, value in expected.items():
        if report.get(key) != value:
            raise ValueError(f"report {key} is {report.get(key)!r}, expected {value!r}")
    # The host charges at least the scheduled duration. Saving the last
    # packet can extend it after the final bitstream was already ready.
    elapsed = report.get("elapsed_us")
    if not isinstance(elapsed, int) or elapsed * fps < count * 1_000_000:
        raise ValueError("expected a duration covering the full recording interval")


def verify(clip, width, height, fps, count, report):
    codec = clip.suffix.lower().lstrip(".")
    if codec not in ("hevc", "h264") or not clip.is_file():
        raise ValueError("expected a local Bloodsun .hevc or .h264 pattern clip")
    if report:
        check_report(json.loads(report.read_bytes()), codec, clip.stat().st_size, width, height, fps, count)
    source = ["-v", "error", "-f", codec, "-protocol_whitelist", "file", "-i", str(clip.resolve())]
    info = subprocess.run(["ffprobe", *source, "-show_entries",
                           "stream=width,height,pix_fmt,has_b_frames", "-of", "json"],
                          stdout=subprocess.PIPE, timeout=30, check=True)
    stream, = json.loads(info.stdout)["streams"]
    if (stream["width"], stream["height"]) != (width, height):
        raise ValueError(f"unexpected coded dimensions {stream['width']}x{stream['height']}")
    if stream["has_b_frames"] or stream["pix_fmt"] not in ("yuv420p", "yuvj420p"):
        raise ValueError("expected 8-bit 4:2:0 without picture reordering")
    # Raw elementary streams have no reliable container rate. Never let the
    # decoder insert or drop frames to hit the requested cadence.
    raw = subprocess.run(["ffmpeg", "-nostdin", "-xerror", *source, "-vf", "crop=256:16:0:0",
                          "-pix_fmt", "gray", "-fps_mode", "passthrough", "-frames:v", str(count + 1),
                          "-f", "rawvideo", "pipe:1"], stdout=subprocess.PIPE,
                         timeout=max(180, count // 5), check=True).stdout
    stride = 256 * 16
    if len(raw) != count * stride:
        raise ValueError(f"expected {count} frames, decoded {len(raw) // stride} (stopped at {count+1})")
    for i in range(count):
        try:
            marker = read_id(raw[i*stride:(i+1)*stride])
        except ValueError as exc:
            raise ValueError(f"decoded position {i} failed the marker check ({exc})") from exc
        if i != marker:
            raise ValueError(f"decoded position {i} carries source ID {marker}")
    timing = f"Host report met all {fps} fps deadlines." if report else "Timing unchecked."
    print(f"Verified {count} consecutive source IDs at {width}x{height}. {timing}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("clip", type=Path)
    parser.add_argument("--report", type=Path, help="also require matching byte count and on-time frames")
    parser.add_argument("--seconds", type=int, default=5)
    parser.add_argument("--fps", choices=(60, 120), type=int, default=120)
    parser.add_argument("--size", choices=("1080p", "4k"), default="4k")
    args = parser.parse_args()
    if not 1 <= args.seconds <= 60:
        parser.error("seconds must be between 1 and 60")
    try:
        dimensions = (3840, 2160) if args.size == "4k" else (1920, 1080)
        verify(args.clip, *dimensions, args.fps, args.seconds * args.fps, args.report)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
        parser.error(str(exc))
