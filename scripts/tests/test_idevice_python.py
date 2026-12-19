"""Regression tests for the IDevice interpreter and Git archive extraction policy."""

import io
import os
import pathlib
import runpy
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HELPER = ROOT / "Dependencies/IDevice/Build/IDevicePython.py"
extract_source_archive = runpy.run_path(str(HELPER))["extract_source_archive"]


def archive_with(entries):
    result = io.BytesIO()
    with tarfile.open(fileobj=result, mode="w:") as archive:
        for name, mode, kind, target in entries:
            member = tarfile.TarInfo(name)
            member.mode = mode
            member.type = kind
            member.linkname = target
            if kind == tarfile.REGTYPE:
                member.size = 1
                archive.addfile(member, io.BytesIO(b"x"))
            else:
                archive.addfile(member)
    result.seek(0)
    return result


class IDevicePythonTests(unittest.TestCase):
    def test_git_archive_modes_are_consistent(self):
        archive = archive_with([
            ("source", 0o664, tarfile.REGTYPE, ""),
            ("script", 0o775, tarfile.REGTYPE, ""),
            ("link", 0o777, tarfile.SYMTYPE, "source"),
        ])
        with tempfile.TemporaryDirectory() as temporary:
            destination = pathlib.Path(temporary)
            extract_source_archive(archive, destination)
            self.assertEqual((destination / "source").stat().st_mode & 0o777, 0o644)
            self.assertEqual((destination / "script").stat().st_mode & 0o777, 0o755)
            self.assertEqual(os.readlink(destination / "link"), "source")

    def test_archive_cannot_escape_destination(self):
        for entry in (("../outside", 0o644, tarfile.REGTYPE, ""),
                      ("link", 0o777, tarfile.SYMTYPE, "../outside")):
            with self.subTest(entry=entry[0]), tempfile.TemporaryDirectory() as temporary:
                with self.assertRaises(tarfile.FilterError):
                    extract_source_archive(archive_with([entry]), pathlib.Path(temporary))

    def test_resolver_reports_the_selected_interpreter(self):
        result = subprocess.run([sys.executable, "-B", str(HELPER), "resolve"],
                                capture_output=True, text=True, check=True)
        self.assertEqual(pathlib.Path(result.stdout.strip()).resolve(), pathlib.Path(sys.executable).resolve())

    def test_explicit_invalid_interpreter_never_falls_back(self):
        for script in ("BuildIDevice.sh", "VerifyBaseline.sh"):
            with self.subTest(script=script):
                env = os.environ.copy()
                env["BYSTORE_PYTHON"] = "/nonexistent/bystore-python"
                result = subprocess.run(["/bin/bash", str(HELPER.parent / script)],
                                        env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("requires a compatible", result.stderr)

    @unittest.skipUnless(pathlib.Path("/usr/bin/python3").exists(), "system Python unavailable")
    def test_incompatible_system_python_is_rejected(self):
        version = subprocess.run(["/usr/bin/python3", "-c", "import sys; print(sys.version_info[:2])"],
                                 capture_output=True, text=True, check=True).stdout.strip()
        if version != "(3, 9)":
            self.skipTest("system Python is not the observed incompatible 3.9")
        result = subprocess.run(["/usr/bin/python3", "-B", str(HELPER), "resolve"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires Python 3.11+", result.stderr)


if __name__ == "__main__":
    unittest.main()
