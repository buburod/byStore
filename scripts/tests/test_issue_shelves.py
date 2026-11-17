"""Shelving metadata is validated even when the archive drive is unavailable."""

from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import issue_shelves
from roadmap_lifecycle import PlanError


FIRST = "BST-PST-0011"
SECOND = "BST-PST-0012"
DEP = {"provider": FIRST, "output": "recovery-bindings"}


class IssueShelfTests(unittest.TestCase):
    def setUp(self):
        self.cards = {
            key: SimpleNamespace(row={"issue_shelf": key, "implementation_status": "DRAFT"},
                                 requires={"implementation": [DEP] if key == SECOND else []})
            for key in (FIRST, SECOND)
        }
        assets = {key: {"path": f"isolation/{key}", "sha256": "a" * 64} for key in issue_shelves.ARTIFACTS}
        self.registry = {
            "version": 2, "root_env": "BYSTORE_SHELF_ROOT",
            "sets": {"isolation": {**assets, "base_commit": "a" * 40, "restoration_order": [FIRST, SECOND],
                                   "base_files": {"Sources/Store.swift": {"sha256": "a" * 64, "mode": "0644"}}}},
            "shelves": {},
        }
        for i, key in enumerate((FIRST, SECOND)):
            name = f"{key}__preserved"
            self.registry["shelves"][key] = {
                "set": "isolation", "name": name, "archive": f"{key}/{name}.tar.gz",
                "sha256": str(i) * 64, "manifest_sha256": "b" * 64,
                "status": "PRESERVED", "description": "Preserved implementation",
                "validation": "Run scoped tests", "limitations": "Review required",
                "changes": {"Sources/Store.swift": [f"shared-edit:{i}:{i + 1}"]},
                "dependencies": [DEP] if key == SECOND else [],
                "prerequisite_shelves": [FIRST] if key == SECOND else [],
            }

    def validate(self):
        return issue_shelves.validate_registry(self.cards, self.registry)

    def test_valid_mixed_file_and_missing_local_drive(self):
        self.validate()

    def test_archive_root_is_environment_configured(self):
        with tempfile.TemporaryDirectory() as directory:
            resolved = issue_shelves.configured_root(self.registry, environ={"BYSTORE_SHELF_ROOT": directory})
            self.assertEqual(resolved, Path(directory).resolve())
        with self.assertRaisesRegex(PlanError, "Set BYSTORE_SHELF_ROOT"):
            issue_shelves.configured_root(self.registry, environ={})
        self.registry["default_root"] = "legacy-workstation-root"
        with self.assertRaisesRegex(PlanError, "embedded archive root"):
            self.validate()

    def test_missing_registry_and_orphaned_entry_are_rejected(self):
        with self.assertRaisesRegex(PlanError, "Missing issue shelf registry"):
            issue_shelves.validate_registry(self.cards, None)
        del self.registry["shelves"][FIRST]
        with self.assertRaisesRegex(PlanError, "Missing or unlinked shelf registry entries"):
            self.validate()

    def test_conflicting_fragment_ownership_is_rejected(self):
        self.registry["shelves"][SECOND]["changes"] = {"Sources/Store.swift": ["other-edit:0:2"]}
        with self.assertRaisesRegex(PlanError, "duplicate ownership of a shelf fragment"):
            self.validate()

    def test_duplicate_archive_ownership_is_rejected(self):
        self.registry["shelves"][SECOND]["sha256"] = self.registry["shelves"][FIRST]["sha256"]
        with self.assertRaisesRegex(PlanError, "duplicate ownership of a shelf archive"):
            self.validate()

    def test_missing_archive_reference_is_rejected(self):
        del self.registry["shelves"][FIRST]["archive"]
        with self.assertRaisesRegex(PlanError, "invalid shelf archive reference"):
            self.validate()

    def test_wrong_dependency_and_order_are_rejected(self):
        shelf = self.registry["shelves"][SECOND]
        shelf["dependencies"] = [{**DEP, "output": "unrecognized-output"}]
        with self.assertRaisesRegex(PlanError, "invalid shelf dependency reference"):
            self.validate()
        shelf["dependencies"] = [DEP]
        self.registry["sets"]["isolation"]["restoration_order"] = [SECOND, FIRST]
        with self.assertRaisesRegex(PlanError, "invalid shelf restoration order"):
            self.validate()

    def test_unaccepted_shelf_cannot_claim_integration(self):
        self.registry["shelves"][FIRST]["status"] = "INTEGRATED"
        with self.assertRaisesRegex(PlanError, "inconsistent shelf status"):
            self.validate()

    def test_explicit_integrity_check_rejects_missing_or_changed_payload(self):
        self.validate()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            with self.assertRaisesRegex(PlanError, "Missing shelf artifact"):
                issue_shelves.inspect_set(self.registry, root, "isolation")
            (root / "isolation").mkdir()
            (root / "isolation/map").write_bytes(b"changed bytes")
            with self.assertRaisesRegex(PlanError, "Shelf SHA-256 mismatch"):
                issue_shelves.inspect_set(self.registry, root, "isolation")
