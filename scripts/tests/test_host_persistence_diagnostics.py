import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_pst0006_host as host


class HostPersistenceDiagnosticTests(unittest.TestCase):
    def test_host_test_child_only_receives_authorized_fixture_environment(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            writer = root / "LegacyWriter"
            command = ["test_pst0006_host.py", "--output", str(root / "output")]
            synthetic = {"BYSTORE_TEST_CREDENTIAL": "synthetic-inherited-credential",
                         "CARGO_REGISTRY_TOKEN": "synthetic-cargo-credential",
                         "BYSTORE_CFG0003_V2_WRITER": "/unapproved/Writer",
                         "DEVELOPER_DIR": "/synthetic/Xcode"}
            with patch.dict(os.environ, synthetic, clear=True), patch.object(sys, "argv", command), \
                    patch.object(host, "build_writer", return_value=writer), patch.object(host.subprocess, "run") as run:
                host.main()
            inherited = run.call_args.kwargs["env"]
        self.assertEqual(inherited["BYSTORE_PST0006_LEGACY_WRITER"], str(writer))
        self.assertEqual(inherited["DEVELOPER_DIR"], "/synthetic/Xcode")
        for setting in ("BYSTORE_TEST_CREDENTIAL", "CARGO_REGISTRY_TOKEN", "BYSTORE_CFG0003_V2_WRITER"):
            self.assertNotIn(setting, inherited)
