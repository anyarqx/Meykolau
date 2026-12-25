"""Install the pinned toolchain below build/tools and drive CMake and DUB with it."""

from contextlib import contextmanager
import errno
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
import zipfile

if sys.version_info < (3, 12):
    raise SystemExit("error: Python 3.12 or later is required")

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
TOOLS = BUILD / "tools"
WINDOWS = os.name == "nt"
EXE = ".exe" if WINDOWS else ""
if WINDOWS:
    import msvcrt
else:
    import fcntl
LOCK = json.loads((ROOT / "tools/toolchain.json").read_text())
MACHINE = {"amd64": "x86_64", "arm64": "aarch64"}.get(platform.machine().lower(), platform.machine().lower())
PLATFORM = platform.system().lower() + "-" + MACHINE
HOST = LOCK["hosts"].get(PLATFORM)
if HOST is None:
    raise SystemExit(f"error: No pinned toolchain for {PLATFORM}. Supported: {', '.join(LOCK['hosts'])}")
LDC = TOOLS / HOST["ldc"]["folder"] / "bin" / ("ldc2" + EXE)
# LDC includes a DUB, which is enough where the lock pins none. The one in LDC 1.43 cannot
# build below a Windows path with a space: https://github.com/dlang/dub/issues/3063
DUB = TOOLS / ("dub" + EXE) if "dub" in HOST else LDC.with_name("dub" + EXE)
LSP = TOOLS / ("luau-lsp" + EXE)
EXAMPLE = ROOT / "examples/embedding"
ENV = dict(os.environ, DUB_HOME=str(BUILD / "dub"))
JOBS = "-j" + str(os.cpu_count() or 1)


def require(*programs):
    """Fail before a long build when it cannot finish."""
    missing = [name for name in programs if not shutil.which(name)]
    if missing:
        raise ValueError("Install " + ", ".join(missing) + " and put it on PATH")


def run(*args, timeout=300, **kwargs):
    return subprocess.run(list(map(str, args)), cwd=ROOT, env=ENV, check=True, text=True, timeout=timeout, **kwargs)


def report(command):
    """Run a command line entry point. Expected failures need a reason, not a traceback."""
    try:
        command()
    except subprocess.CalledProcessError as error:
        print(error.stdout or "", error.stderr or "", sep="", end="", file=sys.stderr)
        program = " ".join(map(str, error.cmd))
        raise SystemExit(f"error: Exit status {error.returncode} from {program}") from None
    except subprocess.TimeoutExpired as error:
        raise SystemExit(f"error: No result after {error.timeout} s from {' '.join(map(str, error.cmd))}") from None
    except (OSError, ValueError) as error:
        raise SystemExit(f"error: {error}") from None


def fetch_asset(asset, target):
    def valid(path):
        with path.open("rb") as src:
            return hashlib.file_digest(src, "sha256").hexdigest() == asset["sha256"]

    if not target.exists() or not valid(target):
        print(f"Downloading {asset['url']}", file=sys.stderr, flush=True)
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
            partial = Path(out.name)
        try:
            try:
                with urllib.request.urlopen(asset["url"], timeout=90) as src, partial.open("wb") as out:
                    shutil.copyfileobj(src, out)
            except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
                raise ValueError(
                    f"Cannot download {asset['url']}: {error}. To work offline, save that file as {target}"
                ) from error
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
            raise ValueError(
                f"Installed tool differs from verified archive at {path}. Delete it and run bootstrap again"
            )


def extract(archive, dest, folder=None, skipped=()):
    """Unpack a verified archive into an empty directory without leaving it."""
    if archive.suffix in (".xz", ".gz"):
        with tarfile.open(archive) as files:
            members = [member for member in files if not member.name.startswith(skipped)]
            files.extractall(dest, members, filter="data")
    elif archive.suffix in (".zip", ".whl"):  # a wheel is a zip
        # Resolve both sides: Windows temporary paths may use short names,
        # and the tools directory may be reached through a junction.
        resolved_dest = dest.resolve()
        with zipfile.ZipFile(archive) as files:
            for member in files.namelist():
                if not (resolved_dest / member).resolve().is_relative_to(resolved_dest):
                    raise ValueError("Unexpected archive path")
            files.extractall(resolved_dest)
    else:
        require("7z")
        listing = run("7z", "l", "-slt", "-ba", archive, capture_output=True).stdout
        paths = [Path(line[7:]) for line in listing.splitlines() if line.startswith("Path = ")]
        if (
            not paths
            or any(
                path.is_absolute() or ".." in path.parts or path.parts[0] != folder or ":" in str(path)
                for path in paths
            )
            or "Symbolic Link = " in listing
            or "Hard Link = " in listing
        ):
            raise ValueError("Unexpected Windows toolchain layout")
        run("7z", "x", "-y", "-o" + str(dest), archive, stdout=subprocess.DEVNULL)


def install_tool(key, binary):
    asset = HOST[key]
    receipt = TOOLS / (key + "-" + asset["sha256"] + ".install.json")
    if receipt.is_file():
        expected = json.loads(receipt.read_text())
        if binary.relative_to(TOOLS).as_posix() not in expected:
            raise ValueError("Incomplete tool installation receipt")
        verify_install(TOOLS, expected)
        return
    archive = TOOLS / asset["url"].rsplit("/", 1)[-1]
    fetch_asset(asset, archive)
    # Only pinned archives reach extraction. Stage in an empty directory so
    # old installation symlinks cannot redirect an archive member.
    with tempfile.TemporaryDirectory(dir=TOOLS) as staging:
        stage = Path(staging)
        relative = binary.relative_to(TOOLS)
        extract(archive, stage, asset.get("folder"))
        candidate = stage / relative
        candidate.chmod(0o755)
        check_version(candidate, LOCK[key])
        top = relative.parts[0]
        installed = TOOLS / top
        tree = stage / top
        files = tree.rglob("*") if tree.is_dir() else [tree]
        expected = {p.relative_to(stage).as_posix(): file_identity(p) for p in files if p.is_symlink() or p.is_file()}
        # Another version of the same tool left its receipt. Without one the files are of unknown origin.
        replaced = [
            other
            for other in TOOLS.glob(key + "-*.install.json")
            if any(Path(name).parts[0] == top for name in json.loads(other.read_text()))
        ]
        if installed.exists() and replaced:
            installed.replace(stage / "replaced")
        for other in replaced:
            other.unlink()
        if installed.exists():
            verify_install(TOOLS, expected)
        else:
            tree.replace(installed)
        staged_receipt = stage / "receipt.json"
        staged_receipt.write_text(json.dumps(expected, sort_keys=True))
        staged_receipt.replace(receipt)
    # The receipt proves the installation from now on.
    archive.unlink()


def check_version(binary, version):
    output = run(binary, "--version", capture_output=True).stdout
    first = output.partition("\n")[0]
    # "LDC - the LLVM D compiler (1.43.0):", "DUB version 1.43.0, built on ..." or a lone number
    if version not in re.split("[ (),]+", first):
        raise ValueError(f"Expected {binary.name} {version}, got {first}")


def prepare_source():
    TOOLS.mkdir(parents=True, exist_ok=True)
    commit = LOCK["luau"]
    source = TOOLS / ("luau-" + commit)
    if source.exists():
        return
    archive = TOOLS / "luau.tar.gz"
    fetch_asset(
        {"url": "https://codeload.github.com/luau-lang/luau/tar.gz/" + commit, "sha256": LOCK["sha256"]}, archive
    )
    with tempfile.TemporaryDirectory(dir=TOOLS) as temp:
        # The paths of the upstream tests are too long for Windows below the package folder of DUB.
        extract(archive, Path(temp), skipped=source.name + "/tests/")
        (Path(temp) / source.name).rename(source)


def bootstrap():
    prepare_source()
    for key, binary in (("ldc", LDC), ("dub", DUB), ("lsp", LSP)):
        if key in HOST:
            install_tool(key, binary)


@contextmanager
def exclusive(path):
    """Admit one process at a time. The system frees the lock of a process that ends in any way."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("ab") as file:
        if not WINDOWS:
            fcntl.flock(file, fcntl.LOCK_EX)
            yield
            return

        while True:
            try:
                file.seek(0)
                msvcrt.locking(file.fileno(), msvcrt.LK_LOCK, 1)
                break
            except OSError as error:
                # Windows gives up after some seconds.
                if error.errno != errno.EDEADLOCK:
                    raise
        try:
            yield
        finally:
            file.seek(0)
            msvcrt.locking(file.fileno(), msvcrt.LK_UNLCK, 1)


@cache
def native():
    """Build the archives that a consumer links. Several builds of DUB can ask for them at once."""
    require("cmake", "ninja")
    with exclusive(BUILD / "native.lock"):
        build_native()


def build_native():
    prepare_source()
    dest = BUILD / "desktop"
    run(
        "cmake",
        "-S",
        ROOT,
        "-B",
        dest,
        "-G",
        "Ninja",
        "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
        "-DCMAKE_BUILD_TYPE=RelWithDebInfo",
    )
    run("cmake", "--build", dest, "--target", "meyko_bridge", JOBS, timeout=900)
    if WINDOWS:
        run(sys.executable, ROOT / "tools/test_crt.py", dest, "--objects")


def dub(action, package, profile, *args):
    if not (package / "dub.selections.json").exists():
        run(DUB, "upgrade", "--root=" + str(package), "--skip-registry=all")
    return run(
        DUB,
        action,
        "--root=" + str(package),
        "--compiler=" + str(LDC),
        "--skip-registry=all",
        "--build=" + profile,
        *args,
    )
