"""Format every source with pinned tools, including the fixtures that must fail to compile."""

from concurrent.futures import ThreadPoolExecutor
import difflib
import os
from pathlib import Path
import re
import subprocess
import tempfile

import toolchain
from toolchain import BUILD, EXE, HOST, LDC, LOCK, ROOT, TOOLS, extract, fetch_asset, install_tool, run

DFMT = TOOLS / "-".join(asset["folder"] for asset in LOCK["dfmt"]) / ("dfmt" + EXE)
STYLUA = TOOLS / ("stylua" + EXE)
CLANG = TOOLS / "clang_format/data/bin" / ("clang-format" + EXE)
# The archives for Linux hold a folder, and the one for Windows does not.
RUFF = TOOLS / HOST["ruff"]["url"].rsplit("/", 1)[-1].removesuffix(".tar.gz").removesuffix(".zip") / "ruff"
if toolchain.WINDOWS:
    RUFF = TOOLS / "ruff.exe"

COMMANDS = {
    ".d": lambda path: [DFMT],
    ".luau": lambda path: [STYLUA, "--syntax", "Luau", "--no-editorconfig", "-"],
    ".cpp": lambda path: [CLANG, "--style=file", "--assume-filename=" + str(path)],
    ".py": lambda path: [RUFF, "format", "--isolated", "--line-length=120", "--stdin-filename=" + str(path), "-"],
}
SKIPPED = {".git", ".dub", "__pycache__"}


def install():
    """Install the formatters. Only this module needs them, so a consumer never does."""
    for key, binary in (("stylua", STYLUA), ("clang-format", CLANG), ("ruff", RUFF)):
        install_tool(key, binary)
    if DFMT.is_file():
        return
    # dfmt publishes no archives of its program, so the pinned compiler builds it.
    with tempfile.TemporaryDirectory(dir=TOOLS) as staging:
        stage = Path(staging)
        for asset in LOCK["dfmt"]:
            archive = stage / (asset["folder"] + ".tar.gz")
            fetch_asset(asset, archive)
            extract(archive, stage)
        formatter, parser = (stage / asset["folder"] for asset in LOCK["dfmt"])
        (stage / "dubhash.txt").write_text(formatter.name)
        run(
            LDC,
            "-O",
            "-release",
            "-d-version=built_with_dub",
            "-J" + str(stage),
            "-od=" + str(stage / "objects"),
            "-of=" + str(formatter / DFMT.name),
            "-I" + str(formatter / "src"),
            "-I" + str(parser / "src"),
            *sorted((formatter / "src").rglob("*.d")),
            *sorted((parser / "src").rglob("*.d")),
        )
        formatter.replace(DFMT.parent)


def sources():
    """Every file of a known language outside the build directory."""
    for folder, names, files in os.walk(ROOT):
        names[:] = [n for n in names if n not in SKIPPED and Path(folder, n) != BUILD]
        yield from (Path(folder, n) for n in files if Path(n).suffix in COMMANDS)


def formatted(path):
    """Return the text of a file and its canonical form."""
    text = path.read_text(encoding="utf-8")
    source = text
    if path.suffix == ".luau":
        # StyLua does not parse an exported value yet. The marker takes the word out of its way.
        source = re.sub(r"(?m)^export (?=(const|local|function)\b)", "--@export\n", source)
    result = subprocess.run(
        list(map(str, COMMANDS[path.suffix](path))),
        input=source,
        capture_output=True,
        cwd=ROOT,
        encoding="utf-8",
        timeout=60,
    )
    if result.returncode or (source and not result.stdout):
        raise ValueError(f"Cannot format {path.relative_to(ROOT)}: {result.stderr}")
    return text, result.stdout.replace("--@export\n", "export ") if path.suffix == ".luau" else result.stdout


def apply(write):
    """Rewrite the files that differ, or fail and show how they differ."""
    install()
    paths = sorted(sources())
    with ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
        changed = [(path, *pair) for path, pair in zip(paths, pool.map(formatted, paths)) if pair[0] != pair[1]]
    for path, before, after in changed:
        name = path.relative_to(ROOT).as_posix()
        if write:
            path.write_text(after, encoding="utf-8", newline="\n")
            print("Formatted " + name)
        else:
            print("".join(difflib.unified_diff(before.splitlines(True), after.splitlines(True), name, name)))
    if changed and not write:
        raise ValueError(f"{len(changed)} of {len(paths)} files are not formatted. Run tools/dev.py format")
    print(f"{len(paths)} files are formatted")
