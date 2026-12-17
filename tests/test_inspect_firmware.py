#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Safety checks for the read-only firmware inspector."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/inspect-firmware.py"
spec = importlib.util.spec_from_file_location("inspect_firmware", SCRIPT)
inspector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(inspector)


class FirmwareInspectorTest(unittest.TestCase):
    def test_only_https_downloads(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(ValueError, "must use HTTPS"):
                inspector.get_input("http://example.invalid/ota.zip", Path(temp) / "ota.zip")

    def test_local_file_is_copied_and_hashed(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "source.zip"
            dest = Path(temp) / "copy.zip"
            source.write_bytes(b"not an OTA")
            digest = inspector.get_input(str(source), dest)
            self.assertEqual(dest.read_bytes(), source.read_bytes())
            self.assertEqual(digest, inspector.sha256(source))

    def test_project_output_is_rejected(self):
        workdir = inspector.ROOT / "must-not-be-created"
        with self.assertRaisesRegex(ValueError, "outside the project"):
            inspector.inspect("q3", "unused.zip", workdir)
        self.assertFalse(workdir.exists())

    def test_only_q3_and_q3s_are_selectable(self):
        self.assertEqual(set(inspector.PROFILES), {"q3", "q3s"})
        self.assertEqual(inspector.PROFILES["q3"]["device"], "eureka")
        self.assertEqual(inspector.PROFILES["q3s"]["device"], "panther")
        profile = inspector.PROFILES["q3s"]
        for key in ("config", "symvers"):
            self.assertEqual(inspector.normalized_sha256(profile[key]), profile["hashes"][key])


if __name__ == "__main__":
    unittest.main()
