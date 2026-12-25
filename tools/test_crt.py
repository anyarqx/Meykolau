"""Inspect the effective CMake flags for every production COFF input."""

import argparse
import json
from pathlib import Path
import re
import subprocess


def inspect(directory, objects=False):
    groups = {t: [] for t in ("meyko_bridge", "Luau.Common", "Luau.Ast", "Luau.Bytecode", "Luau.Compiler", "Luau.VM")}
    for unit in json.loads((directory / "compile_commands.json").read_text()):
        for target, entries in groups.items():
            if target + ".dir/" not in unit["output"].replace("\\", "/"):
                continue
            options = re.findall(r"(?:^|\s)[/-](M[TD]d?)(?=\s|$)", unit["command"], re.I)
            if options != ["MT"]:
                raise ValueError(f"{target}: {unit['file']} selects {options}")
            entries.append(Path(unit["directory"]) / unit["output"])
    for name, entries in groups.items():
        if not entries:
            raise ValueError(f"No compilation inputs for {name}")
        if objects:
            directives = subprocess.check_output(["dumpbin", "/nologo", "/directives", entries[0]], text=True).upper()
            if "LIBCMT" not in directives or "MSVCRT" in directives or "LIBCMTD" in directives:
                raise ValueError(f"Unexpected {name} directives: {directives}")
        print(f"{name}: {len(entries)} inputs select MT")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--objects", action="store_true")
    args = parser.parse_args()
    inspect(args.directory, args.objects)
