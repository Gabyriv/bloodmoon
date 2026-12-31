"""Stage only the Store payload. The Microsoft Store signs after certification."""
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
FAMILY = "gabyrivm.Bloodsun_wx6hbzqn25k68"
DESKTOP4 = "{http://schemas.microsoft.com/appx/manifest/desktop/windows10/4}"
ASSETS = {"StoreLogo": 50, "Square44x44Logo": 44, "Square150x150Logo": 150}


def notices(compiler, header):
    # Windows ships bin/blood.exe, the macOS distribution has blood at its root.
    location = shutil.which(compiler)
    if not location:
        raise FileNotFoundError(f"Cannot locate Blood toolchain notices for {compiler}")
    binary = Path(location).resolve()
    tools = binary.parent if (binary.parent / "THIRD-PARTY-NOTICES.md").is_file() else binary.parent.parent
    files = ["LICENSE", "UNICODE-LICENSE.txt", "THIRD-PARTY-NOTICES.md"]
    parts = ["Blood toolchain and standard library"]
    parts.extend((tools / name).read_text(encoding="utf-8") for name in files)
    notice, end, _ = header.read_text(encoding="utf-8").partition("*/")
    if not end or "NVIDIA Corporation" not in notice:
        raise ValueError("Missing NVIDIA header notice")
    parts.extend(["NVIDIA NVENC API header", notice + end])
    return "\n\n".join(parts)


def stage(folder, exe, compiler):
    root = ET.parse(HERE / "AppxManifest.xml").getroot()
    identity = root.find("{*}Identity")
    version = identity.attrib["Version"]
    parts = [int(n) for n in version.split(".")]
    if len(parts) != 4 or not parts[0] or parts[-1] or not all(0 <= n <= 65535 for n in parts):
        raise ValueError("Store version must be Major.Minor.Build.0 with a nonzero major")
    if (identity.get("Name") != FAMILY.split("_")[0] or
            identity.get("Publisher") != "CN=E6822C5C-95F6-4E92-A4FF-6D54457C6E8F" or
            root.findtext("{*}Properties/{*}PublisherDisplayName") != "gabyrivm" or
            identity.get("ProcessorArchitecture") != "x64"):
        raise ValueError("Unexpected Partner Center identity or architecture")
    app = root.find("{*}Applications/{*}Application")
    console = app.find(".//{*}AppExecutionAlias")
    # Mirror the Windows MakeAppx console check on cross-platform builds.
    if (console is None or console.get(DESKTOP4 + "Subsystem") != "console" or
            app.get(DESKTOP4 + "SupportsMultipleInstances") != "true"):
        raise ValueError("Expected a console alias and desktop4:SupportsMultipleInstances=true on Application")
    alias = console.find("{*}ExecutionAlias")
    if app.get("Executable") != exe.name or alias is None or alias.get("Alias") != exe.name:
        raise ValueError("The Start menu and the CLI alias must launch bloodsun.exe")
    data = exe.read_bytes()
    pe = struct.unpack_from("<I", data, 60)[0]
    if data[:2] != b"MZ" or data[pe:pe+6] != b"PE\0\0\x64\x86":
        raise ValueError("Expected an x64 Windows executable")
    shutil.copyfile(exe, folder / "bloodsun.exe")
    shutil.copyfile(HERE / "AppxManifest.xml", folder / "AppxManifest.xml")
    (folder / "Assets").mkdir()
    for name, size in ASSETS.items():
        path = HERE / "Assets" / (name + ".png")
        png = path.read_bytes()
        if png[:8] != b"\x89PNG\r\n\x1a\n" or struct.unpack_from(">II", png, 16) != (size, size):
            raise ValueError(f"Invalid {size}px logo: {path}")
        shutil.copyfile(path, folder / "Assets" / path.name)
    shutil.copyfile(HERE.parent / "PRIVACY.md", folder / "Privacy.txt")
    (folder / "Notices.txt").write_text(
        notices(compiler, exe.parent / "include" / "nvEncodeAPI.h"), encoding="utf-8")
    return version


def pack(exe, compiler):
    windows = os.name == "nt"
    tool = shutil.which("makeappx.exe" if windows else "makemsix")
    if windows and not tool:
        # Some VS developer shells omit the versioned SDK directory from PATH.
        kits = Path(os.environ["ProgramFiles(x86)"]) / "Windows Kits" / "10" / "bin"
        tool = max(kits.glob("10.0.*/x64/makeappx.exe"), default=None)
    if not tool:
        raise SystemExit("Need Windows SDK MakeAppx.exe or the Microsoft MSIX SDK makemsix on PATH.")
    with tempfile.TemporaryDirectory(dir=exe.parent) as tmp:
        payload, extracted = Path(tmp) / "payload", Path(tmp) / "check"
        payload.mkdir()
        version = stage(payload, exe, compiler)
        package = Path(tmp) / f"Bloodsun_{version}_x64.msix"
        if windows:
            subprocess.run([tool, "pack", "/d", payload, "/p", package], check=True)
            subprocess.run([tool, "unpack", "/p", package, "/d", extracted], check=True)
        else:
            subprocess.run([tool, "pack", "-d", payload, "-p", package], check=True)
            # This is an unsigned Store submission. Validate its payload before delivery.
            subprocess.run([tool, "unpack", "-p", package, "-d", extracted, "-pfn", "-ss"], check=True)
            name, publisher_id = FAMILY.split("_")
            extracted /= f"{name}_{version}_x64__{publisher_id}"

        files = {p.relative_to(payload) for p in payload.rglob("*") if p.is_file()}
        expected = {p.as_posix() for p in files} | {"AppxBlockMap.xml", "[Content_Types].xml"}
        with zipfile.ZipFile(package) as archive:
            if sorted(archive.namelist()) != sorted(expected):
                raise ValueError("Unexpected or duplicate MSIX entries")
        for path in files:
            if (payload / path).read_bytes() != (extracted / path).read_bytes():
                raise ValueError(f"MSIX round trip changed {path}")
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        output = package.replace(exe.parent / package.name)
        print(digest, output)
