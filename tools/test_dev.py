"""Offline regression fixtures for the pinned download and tooling projection."""
import hashlib
import json
import tarfile
import zipfile
from io import BytesIO
from types import SimpleNamespace
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import toolchain as dev


class ToolTests(unittest.TestCase):
    def test_pinned_dub_version(self):
        dev.check_version(dev.DUB, dev.LOCK["dub"])

    def test_dub_version_output(self):
        for output, valid in (("DUB version 1.43.0, built on Nov 6 2026\n", True),
                              ("DUB version 1.43.0-beta.1, built on Nov 6 2026\n", False),
                              ("DUB version 1.42.0, built on Aug 30 2026\n", False),
                              ("", False)):
            with self.subTest(output=output), patch.object(dev, "run", return_value=SimpleNamespace(stdout=output)):
                if valid:
                    dev.check_version(dev.DUB, "1.43.0")
                else:
                    with self.assertRaisesRegex(ValueError, "Expected dub"):
                        dev.check_version(dev.DUB, "1.43.0")

    def test_standalone_dub_installation(self):
        # Exercise the two official archive layouts, including the cache hit.
        for filename, executable in (("dub-test.tar.gz", "dub"), ("dub-test.zip", "dub.exe")):
            with self.subTest(filename=filename), TemporaryDirectory(prefix="Meyko tools ") as directory:
                root = Path(directory)
                source = root / filename
                payload = b"fixture executable"
                if filename.endswith(".zip"):
                    with zipfile.ZipFile(source, "w") as archive:
                        archive.writestr(executable, payload)
                else:
                    with tarfile.open(source, "w:gz") as archive:
                        entry = tarfile.TarInfo(executable)
                        entry.size = len(payload)
                        archive.addfile(entry, BytesIO(payload))
                tools = root / "tools"
                tools.mkdir()
                binary = tools / "dub-v1.43.0" / executable
                asset = {"url": source.as_uri(), "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}

                def check(candidate, expected):
                    self.assertEqual(candidate.read_bytes(), payload)
                    self.assertEqual(expected, dev.LOCK["dub"])

                with patch.object(dev, "TOOLS", tools), patch.object(dev, "HOST", {"dub": asset}), \
                     patch.object(dev, "check_version", side_effect=check) as version:
                    dev.install_tool("dub", binary)
                    self.assertEqual(binary.read_bytes(), payload)
                    version.assert_called_once()
                    dev.install_tool("dub", binary)
                    version.assert_called_with(binary, dev.LOCK["dub"])
                    self.assertEqual(len(list(tools.glob("*.install.json"))), 1)
                    binary.write_bytes(b"same version, changed executable")
                    with self.assertRaisesRegex(ValueError, "differs from verified archive"):
                        dev.install_tool("dub", binary)
                    binary.unlink()
                    with self.assertRaisesRegex(ValueError, "differs from verified archive"):
                        dev.install_tool("dub", binary)

    def test_zip_installation_through_alias(self):
        import subprocess

        with TemporaryDirectory(prefix="Meyko archive paths ") as directory:
            root = Path(directory).resolve()
            real = root / "actual tools"
            real.mkdir()
            tools = root / "tools alias"
            if dev.WINDOWS:
                subprocess.run(["cmd", "/c", "mklink", "/J", str(tools), str(real)],
                               check=True, capture_output=True)
            else:
                tools.symlink_to(real, target_is_directory=True)
            try:
                self.assertEqual(tools.resolve(), real)
                source = root / "dub-test.zip"
                payload = b"fixture executable"
                with zipfile.ZipFile(source, "w") as archive:
                    archive.writestr("dub.exe", payload)
                asset = {"url": source.as_uri(), "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}
                binary = tools / "dub-v1.43.0/dub.exe"
                with patch.object(dev, "TOOLS", tools), patch.object(dev, "HOST", {"dub": asset}), \
                     patch.object(dev, "check_version"):
                    dev.install_tool("dub", binary)
                self.assertEqual((real / "dub-v1.43.0/dub.exe").read_bytes(), payload)
            finally:
                if dev.WINDOWS:
                    tools.rmdir()
                else:
                    tools.unlink()

    def test_zip_installation_rejects_escape(self):
        with TemporaryDirectory(prefix="Meyko archive paths ") as directory:
            root = Path(directory)
            tools = root / "tools"
            tools.mkdir()
            source = root / "dub-test.zip"
            with zipfile.ZipFile(source, "w") as archive:
                archive.writestr("dub.exe", b"fixture executable")
                archive.writestr("../escaped.exe", b"outside the destination")
            asset = {"url": source.as_uri(), "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}
            binary = tools / "dub-v1.43.0/dub.exe"
            with patch.object(dev, "TOOLS", tools), patch.object(dev, "HOST", {"dub": asset}), \
                 patch.object(dev, "check_version") as version:
                with self.assertRaisesRegex(ValueError, "Unexpected archive path"):
                    dev.install_tool("dub", binary)
                version.assert_not_called()
            self.assertFalse(binary.exists())
            self.assertEqual(set(tools.iterdir()), {tools / source.name})

    def test_windows_ldc_link_settings(self):
        for profile in ("desktop",):
            graph = json.loads(dev.run(dev.DUB, "describe", "--root=" + str(dev.EXAMPLE),
                "--arch=x86_64-pc-windows-msvc", "--compiler=" + str(dev.LDC),
                "--skip-registry=all", capture_output=True).stdout)
            self.assertEqual((graph["platform"], graph["architecture"], graph["compiler"]),
                             (["windows"], ["x86_64"], "ldc"))
            settings = graph["targets"][0]["buildSettings"]
            for library in ("meyko_bridge", "Luau.Compiler", "Luau.Ast", "Luau.Bytecode",
                            "Luau.VM", "Luau.Common", "bcrypt"):
                self.assertIn(library, settings["libs"])
            self.assertIn("/LIBPATH:" + (dev.LIB / "build" / profile / "lib").as_posix(),
                          [flag.replace(chr(92), "/") for flag in settings["lflags"]])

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
