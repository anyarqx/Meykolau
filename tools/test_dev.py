"""Offline regression fixtures for the pinned download and tooling projection."""

import hashlib
import json
import subprocess
import sys
import tarfile
import zipfile
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from types import SimpleNamespace
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import format as formatting
import toolchain as dev


class ToolTests(unittest.TestCase):
    @staticmethod
    def pack(path, members):
        """Write an archive of the format that the suffix of `path` selects."""
        if path.suffix == ".zip":
            with zipfile.ZipFile(path, "w") as archive:
                for name, payload in members.items():
                    archive.writestr(name, payload)
        else:
            with tarfile.open(path, "w:gz") as archive:
                for name, payload in members.items():
                    entry = tarfile.TarInfo(name)
                    entry.size = len(payload)
                    archive.addfile(entry, BytesIO(payload))
        return {"url": path.as_uri(), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}

    def test_version_output(self):
        for output, valid in (
            ("LDC - the LLVM D compiler (1.43.0):\n  based on DMD\n", True),
            ("LDC - the LLVM D compiler (1.43.0-beta1):\n", False),
            ("DUB version 1.43.0, built on Oct 31 2026\n", True),
            ("DUB version 1.42.0, built on Aug 30 2026\n", False),
            ("1.43.0\n", True),
            ("", False),
        ):
            with self.subTest(output=output), patch.object(dev, "run", return_value=SimpleNamespace(stdout=output)):
                if valid:
                    dev.check_version(dev.LDC, "1.43.0")
                else:
                    with self.assertRaisesRegex(ValueError, "Expected ldc2"):
                        dev.check_version(dev.LDC, "1.43.0")

    def test_installation(self):
        # Both official layouts: a folder in a tarball and a lone executable in a zip.
        for filename, member in (("tool.tar.gz", "tool-1/bin/tool"), ("tool.zip", "tool")):
            with self.subTest(filename=filename), TemporaryDirectory(prefix="Meyko tools ") as directory:
                root = Path(directory)
                payload = b"fixture executable"
                asset = self.pack(root / filename, {member: payload})
                tools = root / "tools"
                tools.mkdir()
                binary = tools / member
                with (
                    patch.object(dev, "TOOLS", tools),
                    patch.object(dev, "HOST", {"ldc": asset}),
                    patch.object(dev, "check_version") as version,
                ):
                    dev.install_tool("ldc", binary)
                    self.assertEqual(binary.read_bytes(), payload)
                    version.assert_called_once()
                    # The receipt suffices without the archive or the network.
                    (root / filename).unlink()
                    dev.install_tool("ldc", binary)
                    self.assertEqual(len(list(tools.iterdir())), 2)
                    binary.write_bytes(b"same version, changed executable")
                    with self.assertRaisesRegex(ValueError, "differs from verified archive"):
                        dev.install_tool("ldc", binary)
                    binary.unlink()
                    with self.assertRaisesRegex(ValueError, "differs from verified archive"):
                        dev.install_tool("ldc", binary)

    def test_zip_installation_through_alias(self):
        with TemporaryDirectory(prefix="Meyko archive paths ") as directory:
            root = Path(directory).resolve()
            real = root / "actual tools"
            real.mkdir()
            tools = root / "tools alias"
            if dev.WINDOWS:
                subprocess.run(["cmd", "/c", "mklink", "/J", str(tools), str(real)], check=True, capture_output=True)
            else:
                tools.symlink_to(real, target_is_directory=True)
            try:
                self.assertEqual(tools.resolve(), real)
                asset = self.pack(root / "tool.zip", {"tool.exe": b"fixture executable"})
                with (
                    patch.object(dev, "TOOLS", tools),
                    patch.object(dev, "HOST", {"lsp": asset}),
                    patch.object(dev, "check_version"),
                ):
                    dev.install_tool("lsp", tools / "tool.exe")
                self.assertEqual((real / "tool.exe").read_bytes(), b"fixture executable")
            finally:
                if dev.WINDOWS:
                    tools.rmdir()
                else:
                    tools.unlink()

    def test_installation_rejects_escape(self):
        for filename in ("tool.zip", "tool.tar.gz"):
            with self.subTest(filename=filename), TemporaryDirectory(prefix="Meyko archive paths ") as directory:
                root = Path(directory)
                tools = root / "tools"
                tools.mkdir()
                asset = self.pack(root / filename, {"tool": b"fixture", "../escaped": b"outside"})
                with (
                    patch.object(dev, "TOOLS", tools),
                    patch.object(dev, "HOST", {"lsp": asset}),
                    patch.object(dev, "check_version") as version,
                ):
                    with self.assertRaises((ValueError, tarfile.OutsideDestinationError)):
                        dev.install_tool("lsp", tools / "tool")
                    version.assert_not_called()
                self.assertEqual(set(tools.iterdir()), {tools / filename})
                self.assertFalse((root / "escaped").exists())

    def test_failures_have_a_reason(self):
        def fails(action):
            with self.assertRaises(SystemExit) as caught:
                dev.report(action)
            return str(caught.exception)

        script = "import sys; print('first cause', file=sys.stderr); sys.exit(3)"
        self.assertIn("Exit status 3", fails(lambda: dev.run(sys.executable, "-c", script, capture_output=True)))
        self.assertIn("absent-program", fails(lambda: dev.require("absent-program")))
        with TemporaryDirectory() as directory:
            missing = Path(directory) / "missing"
            asset = {"url": missing.as_uri(), "sha256": "0"}
            target = Path(directory) / "target"
            self.assertIn("save that file as " + str(target), fails(lambda: dev.fetch_asset(asset, target)))
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_native_build_is_exclusive(self):
        script = """
import sys, time
from pathlib import Path
import toolchain

def build(*args, **options):
    print("building", flush=True)
    if sys.argv[2] == "stay":
        time.sleep(60)

toolchain.BUILD = Path(sys.argv[1])
toolchain.require = lambda *programs: None
toolchain.prepare_source = lambda: print("preparing", flush=True)
toolchain.run = build
print("started", flush=True)
toolchain.native()
"""
        with TemporaryDirectory() as directory, ThreadPoolExecutor() as readers:

            def start(mode):
                command = [sys.executable, "-c", script, str(Path(directory) / "build"), mode]
                return subprocess.Popen(command, cwd=dev.ROOT / "tools", stdout=subprocess.PIPE, text=True)

            with start("stay") as first:
                try:
                    lines = [first.stdout.readline().strip() for _ in range(3)]
                    self.assertEqual(lines, ["started", "preparing", "building"])
                    with start("go") as second:
                        try:
                            self.assertEqual(second.stdout.readline().strip(), "started")
                            following = readers.submit(second.stdout.readline)
                            with self.assertRaises(TimeoutError):
                                following.result(timeout=1)
                            # The end of the first process is enough, however it comes.
                            first.kill()
                            self.assertEqual(following.result(timeout=30).strip(), "preparing")
                            second.stdout.read()
                            self.assertEqual(second.wait(timeout=30), 0)
                        finally:
                            second.kill()
                finally:
                    first.kill()

    def test_change_of_version(self):
        # The same file name in every version, alone or in a folder.
        for member in ("tool", "tool/bin/tool"):
            with self.subTest(member=member), TemporaryDirectory(prefix="Meyko tools ") as directory:
                root = Path(directory)
                tools = root / "tools"
                tools.mkdir()
                binary = tools / member
                old = self.pack(root / "old.zip", {member: b"old"})
                new = self.pack(root / "new.zip", {member: b"new"})
                with patch.object(dev, "TOOLS", tools), patch.object(dev, "check_version"):

                    def install(asset):
                        with patch.object(dev, "HOST", {"lsp": asset}):
                            dev.install_tool("lsp", binary)
                        self.assertEqual(len(list(tools.glob("lsp-*.install.json"))), 1)

                    for asset, content in ((old, b"old"), (new, b"new"), (new, b"new"), (old, b"old")):
                        install(asset)
                        self.assertEqual(binary.read_bytes(), content)
                    # The version did not change, so a different file is no update.
                    binary.write_bytes(b"tampered")
                    with self.assertRaisesRegex(ValueError, "differs from verified archive"):
                        install(old)
                    self.assertEqual(binary.read_bytes(), b"tampered")
                    install(new)
                    self.assertEqual(binary.read_bytes(), b"new")
                    # Without a receipt nothing tells where the file came from.
                    next(tools.glob("lsp-*.install.json")).unlink()
                    binary.write_bytes(b"unknown")
                    with patch.object(dev, "HOST", {"lsp": old}), self.assertRaisesRegex(ValueError, "differs"):
                        dev.install_tool("lsp", binary)
                    self.assertEqual(binary.read_bytes(), b"unknown")

    def test_every_host_is_pinned(self):
        for name, host in dev.LOCK["hosts"].items():
            self.assertLessEqual({"ldc", "lsp"}, set(host))
            for key, asset in host.items():
                with self.subTest(host=name, tool=key):
                    self.assertIn(dev.LOCK[key], asset["url"])
                    self.assertRegex(asset["sha256"], "^[0-9a-f]{64}$")

    def test_formatting_covers_every_source(self):
        found = {path.relative_to(dev.ROOT).as_posix() for path in formatting.sources()}
        self.assertLessEqual(
            {
                "native/bridge.cpp",
                "tests/compilefail/pointer.d",
                "tests/analysis/negative.luau",
                "std/task.luau",
                "tools/dev.py",
            },
            found,
        )
        self.assertFalse([name for name in found if name.startswith("build/")])

    def test_windows_ldc_link_settings(self):
        graph = json.loads(
            dev.run(
                dev.DUB,
                "describe",
                "--root=" + str(dev.EXAMPLE),
                "--arch=x86_64-pc-windows-msvc",
                "--compiler=" + str(dev.LDC),
                "--skip-registry=all",
                capture_output=True,
            ).stdout
        )
        self.assertEqual(
            (graph["platform"], graph["architecture"], graph["compiler"]), (["windows"], ["x86_64"], "ldc")
        )
        settings = graph["targets"][0]["buildSettings"]
        for library in (
            "meyko_bridge",
            "Luau.Compiler",
            "Luau.Ast",
            "Luau.Bytecode",
            "Luau.VM",
            "Luau.Common",
            "bcrypt",
        ):
            self.assertIn(library, settings["libs"])
        self.assertIn("/STACK:8388608", settings["lflags"])
        self.assertIn(
            "/LIBPATH:" + (dev.BUILD / "desktop/lib").as_posix(),
            [flag.replace(chr(92), "/") for flag in settings["lflags"]],
        )

    def test_partial_cache(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source"
            source.write_bytes(b"verified archive")
            asset = {"url": source.as_uri(), "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}
            cached = root / "cache"
            cached.write_bytes(b"truncated")
            dev.fetch_asset(asset, cached)
            self.assertEqual(cached.read_bytes(), source.read_bytes())
            source.write_bytes(b"unexpected")
            cached.write_bytes(b"preserve on failure")
            with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                dev.fetch_asset(asset, cached)
            self.assertEqual(cached.read_bytes(), b"preserve on failure")
            self.assertEqual(set(root.iterdir()), {source, cached})


if __name__ == "__main__":
    unittest.main()
