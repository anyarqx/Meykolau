import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import tarfile
import time
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT
BUILD = ROOT / "build"
TOOLS = BUILD / "tools"
WINDOWS = os.name == "nt"
EXE = ".exe" if WINDOWS else ""
LOCK = json.loads((ROOT / "tools/toolchain.json").read_text())
PLATFORM = "windows" if WINDOWS else "linux"
HOST = LOCK[PLATFORM]
LDC = TOOLS / HOST["ldc"]["folder"] / "bin" / ("ldc2" + EXE)
DUB = TOOLS / ("dub-v" + LOCK["dub"]) / ("dub" + EXE)
LSP = TOOLS / ("luau-lsp" + EXE)
EXAMPLE = LIB / "examples/embedding"
ENV = dict(os.environ, DUB_HOME=str(BUILD / "dub"))


def run(*args, timeout=300, **kwargs):
    return subprocess.run(list(map(str, args)), cwd=ROOT, env=ENV, check=True,
                          text=True, timeout=timeout, **kwargs)


def fetch_asset(asset, target):
    def valid(path):
        with path.open("rb") as src:
            return hashlib.file_digest(src, "sha256").hexdigest() == asset["sha256"]

    if not target.exists() or not valid(target):
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
            partial = Path(out.name)
        try:
            with urllib.request.urlopen(asset["url"], timeout=90) as src, partial.open("wb") as out:
                shutil.copyfileobj(src, out)
            if not valid(partial):
                raise ValueError(f"Checksum mismatch for {target.name}")
            partial.replace(target)
        finally:
            partial.unlink(missing_ok=True)


def file_identity(path):
    if path.is_symlink():
        return "link " + os.readlink(path)
    if path.is_file():
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()
    return None


def verify_install(root, expected):
    for name, digest in expected.items():
        path = root / name
        if not path.resolve().is_relative_to(root.resolve()) or file_identity(path) != digest:
            raise ValueError(f"Installed tool differs from verified archive at {name}")


def install_tool(key, binary):
    asset = HOST[key]
    target = TOOLS / asset["url"].rsplit("/", 1)[-1]
    fetch_asset(asset, target)
    receipt = TOOLS / (key + "-" + asset["sha256"] + ".install.json")
    if receipt.is_file():
        expected = json.loads(receipt.read_text())
        if binary.relative_to(TOOLS).as_posix() not in expected:
            raise ValueError("Incomplete tool installation receipt")
        verify_install(TOOLS, expected)
        check_version(binary, LOCK[key])
        return
    # Only pinned archives reach extraction. Stage in an empty directory so
    # old installation symlinks cannot redirect an archive member.
    with tempfile.TemporaryDirectory(dir=TOOLS) as staging:
        stage = Path(staging)
        relative = binary.relative_to(TOOLS)
        # The official DUB release contains a single executable at archive root.
        # Install it in its own versioned directory, separate from LDC.
        dest = stage / relative.parts[0] if key == "dub" else stage
        dest.mkdir(exist_ok=True)
        if target.suffix in (".xz", ".gz"):
            with tarfile.open(target) as archive:
                archive.extractall(dest, filter="data")
        elif target.suffix == ".zip":
            # Resolve both sides: Windows temporary paths may use short names,
            # and the tools directory may be reached through a junction.
            resolved_dest = dest.resolve()
            with zipfile.ZipFile(target) as archive:
                for member in archive.namelist():
                    if not (resolved_dest / member).resolve().is_relative_to(resolved_dest):
                        raise ValueError("Unexpected archive path")
                archive.extractall(resolved_dest)
        else:
            listing = run("7z", "l", "-slt", "-ba", target, capture_output=True).stdout
            paths = [Path(line[7:]) for line in listing.splitlines() if line.startswith("Path = ")]
            if (not paths or any(path.is_absolute() or ".." in path.parts or path.parts[0] != asset["folder"]
                                 or ":" in str(path) for path in paths)
                    or "Symbolic Link = " in listing or "Hard Link = " in listing):
                raise ValueError("Unexpected Windows toolchain layout")
            run("7z", "x", "-y", "-o" + str(dest), target)
        candidate = stage / relative
        candidate.chmod(0o755)
        check_version(candidate, LOCK[key])
        installed = TOOLS / relative.parts[0]
        tree = stage / relative.parts[0]
        files = tree.rglob("*") if tree.is_dir() else [tree]
        expected = {p.relative_to(stage).as_posix(): file_identity(p) for p in files
                    if p.is_symlink() or p.is_file()}
        if installed.exists():
            verify_install(TOOLS, expected)
        else:
            tree.replace(installed)
        staged_receipt = stage / "receipt.json"
        staged_receipt.write_text(json.dumps(expected, sort_keys=True))
        staged_receipt.replace(receipt)


def check_version(binary, version):
    output = run(binary, "--version", capture_output=True).stdout
    lines = output.splitlines()
    first = lines[0] if lines else ""
    if binary.name in ("dub", "dub.exe"):
        valid = first.partition(",")[0] == "DUB version " + version
    else:
        valid = version in first.split("(")[-1].split(")")[0].split()
    if not valid:
        raise ValueError(f"Expected {binary.name} {version}, got {first}")



from functools import cache


def prepare_source():
    TOOLS.mkdir(parents=True, exist_ok=True)
    commit = LOCK["luau"]
    source = TOOLS / ("luau-" + commit)
    archive = TOOLS / "luau.tar.gz"
    fetch_asset({"url": "https://codeload.github.com/luau-lang/luau/tar.gz/" + commit,
                 "sha256": LOCK["sha256"]}, archive)
    if not source.exists():
        with tempfile.TemporaryDirectory(dir=TOOLS) as temp:
            with tarfile.open(archive) as files:
                files.extractall(temp, filter="data")
            (Path(temp) / source.name).rename(source)

def bootstrap():
    prepare_source()
    for key, binary in (("ldc", LDC), ("dub", DUB), ("lsp", LSP)):
        install_tool(key, binary)


@cache
def native():
    dest = BUILD / "desktop"
    run("cmake", "-S", LIB, "-B", dest, "-G", "Ninja", "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
        "-DCMAKE_BUILD_TYPE=RelWithDebInfo")
    run("cmake", "--build", dest, "--target", "meyko_bridge", "-j4", timeout=900)
    if WINDOWS:
        run(sys.executable, ROOT / "tools/test_crt.py", dest, "--objects")


def dub(action, package, profile, *args):
    if not (package / "dub.selections.json").exists():
        run(DUB, "upgrade", "--root=" + str(package), "--skip-registry=all")
    return run(DUB, action, "--root=" + str(package), "--compiler=" + str(LDC),
               "--skip-registry=all", "--build=" + profile, *args)


