"""Relocate the five release libraries and check every load command."""

import re
import shutil
import subprocess
import sys
from pathlib import Path


def output(*args):
    return subprocess.check_output(["xcrun", *args], text=True).strip()


def loads(path):
    for line in output("otool", "-L", path).splitlines()[1:]:
        yield line.strip().split(" (compatibility version")[0]


def system(name):
    return name.startswith(("/usr/lib/", "/System/Library/"))


def verify(path, libraries, executable):
    if output("lipo", "-archs", path) != "arm64":
        raise SystemExit(f"Unexpected architecture in {path}")
    build = output("vtool", "-show-build", path)
    if not re.search(r"minos 15\.0\b", build):
        raise SystemExit(f"Unexpected deployment target in {path}")
    if "LC_RPATH" in output("otool", "-l", path):
        raise SystemExit(f"Unexpected runtime search path in {path}")
    # Direct references are relative to the executable, sibling references
    # are relative to their own library. No environment search path is needed.
    base = "@executable_path/../Frameworks/" if executable else "@loader_path/"
    allowed = {base + name for name in libraries}
    names = list(loads(path))
    if not executable and names.pop(0) != "@loader_path/" + path.name:
        raise SystemExit(f"Invalid install name in {path}")
    for name in names:
        if not system(name) and name not in allowed:
            raise SystemExit(f"{path.name} still depends on {name}")


def bundle(app, prefix, blood):
    resources = app / "Contents/Resources"
    frameworks = app / "Contents/Frameworks"
    frameworks.mkdir()
    exe = app / "Contents/MacOS/Bloodmoon"
    mapping = {}
    for lib in ("crypto", "ssl", "curl", "opus", "dav1d"):
        source = prefix / "lib" / f"lib{lib}.dylib"
        install_name = output("otool", "-D", source).splitlines()[1]
        if not source.samefile(install_name):
            raise SystemExit(f"Unexpected install name for {lib}")
        target = frameworks / Path(install_name).name
        shutil.copyfile(source, target)
        target.chmod(0o755)
        mapping[install_name] = target

    for path in [*mapping.values(), exe]:
        args = []
        names = list(loads(path))
        if path != exe:
            names.pop(0)
            args += ["-id", "@loader_path/" + path.name]
        base = "@executable_path/../Frameworks/" if path == exe else "@loader_path/"
        for name in names:
            if system(name):
                continue
            if name not in mapping:
                raise SystemExit(f"Unexpected dependency in {path.name}: {name}")
            args += ["-change", name, base + mapping[name].name]
        subprocess.run(["xcrun", "install_name_tool", *args, path], check=True)
        verify(path, [p.name for p in mapping.values()], path == exe)

    notices = resources / "Licenses"
    shutil.copytree(prefix / "licenses", notices)
    core = Path("vendor/moonlight-common-c")
    shutil.copyfile(core / "LICENSE.txt", notices / "moonlight-common-c.txt")
    for name in ("enet", "nanors"):
        shutil.copyfile(core / name / "LICENSE", notices / f"{name}.txt")
    (notices / "Blood").mkdir()
    for file in ("LICENSE", "THIRD-PARTY-NOTICES.md", "UNICODE-LICENSE.txt"):
        shutil.copyfile(blood.resolve().parent / file, notices / "Blood" / file)


if __name__ == "__main__":
    bundle(*(Path(arg) for arg in sys.argv[1:]))
