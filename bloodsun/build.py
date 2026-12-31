"""Build Bloodsun on Windows or cross-build on macOS with LLVM-MinGW."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent
BUILD = ROOT / ".build"
BLOOD = os.environ.get("BLOOD", "blood")
# nv-codec-headers n12.1.14.1. Only the API declarations are needed at build time.
HEADER = "https://raw.githubusercontent.com/FFmpeg/nv-codec-headers/7c8e7fc751f803c672b42c37d9199c8a4f98b327/include/ffnvcodec/nvEncodeAPI.h"
DIGEST = "dbdaa8bcbc2b9325bd24bc68b36170a8432411518040e8d4c8421608cf217425"
EXE = BUILD / "bloodsun.exe"


def run(*args):
    subprocess.run(args, cwd=ROOT, check=True)


def prepare():
    dest = BUILD / "include" / "nvEncodeAPI.h"
    dest.parent.mkdir(exist_ok=True, parents=True)
    if dest.exists():
        data = dest.read_bytes()
    else:
        with urllib.request.urlopen(HEADER, timeout=30) as response:
            data = response.read(1024 * 1024)
    if hashlib.sha256(data).hexdigest() != DIGEST:
        raise SystemExit(f"Unexpected NVENC header. Check {dest} against n12.1.14.1.")
    if not dest.exists():
        dest.write_bytes(data)


def cross_build():
    cc = "x86_64-w64-mingw32-clang"
    with tempfile.TemporaryDirectory(dir=BUILD) as tmp:
        ir = Path(tmp) / "ir"
        run(BLOOD, "build", "--release", "--target", "windows-x64", "--emit", "ir", "-o", ir)

        def compile_unit(src):
            obj = Path(tmp) / (src.name + ".o")
            flags = ["-Wno-override-module"] if src.suffix == ".ll" else [
                "-std=c11", "-Wall", "-Wextra", "-Werror", "-I.build/include"]
            run(cc, "-O2", *flags, "-c", src, "-o", obj)
            return obj

        sources = [ROOT / "native" / f for f in ("windows.c", "convert.c", "encoder.c")]
        with ThreadPoolExecutor(max_workers=4) as workers:
            objects = list(workers.map(compile_unit, sources + sorted(ir.glob("*.ll"))))
        binary = Path(tmp) / "bloodsun.exe"
        run(cc, *objects, "-ld3d11", "-ldxgi", "-ldxguid", "-luser32", "-lws2_32", "-lbcrypt",
            "-ladvapi32", "-lshell32", "-ldbghelp", "-lsynchronization", "-o", binary)
        binary.replace(EXE)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--msix", action="store_true", help="also build a Microsoft Store submission")
    args = parser.parse_args()
    prepare()
    if os.name == "nt":
        run(BLOOD, "build", "--release", "-o", EXE)
    else:
        cross_build()
    print(hashlib.sha256(EXE.read_bytes()).hexdigest(), EXE)
    if args.msix:
        from store.package import pack
        pack(EXE, BLOOD)
