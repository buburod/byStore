"""Safety regressions for task-owned temporary workspaces."""

from pathlib import Path
from contextlib import redirect_stdout
import io
import json
import os
import shutil
import sys
import tempfile
from unittest import mock
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import task_workspace


class TaskWorkspaceTests(unittest.TestCase):
    def setUp(self):
        canonical_temp_root = Path(tempfile.gettempdir()).resolve()
        self.temporary = tempfile.TemporaryDirectory(
            prefix="bystore-task-workspace-tests-", dir=canonical_temp_root
        )
        self.base = Path(self.temporary.name)
        self.root = self.base / "tmp"
        self.root.mkdir()
        self.protected = self.base / "protected"
        (self.protected / "licensing-history" / "evidence-root").mkdir(parents=True, exist_ok=True)
        (self.protected / "issue-shelves").mkdir(parents=True, exist_ok=True)
        (self.protected / "recovery-snapshots").mkdir(parents=True, exist_ok=True)
        self.env = mock.patch.dict(
            os.environ,
            {
                "BYSTORE_TASK_TMP_ROOT": str(self.root),
                "BYSTORE_EVIDENCE_ROOT": str(self.protected / "licensing-history" / "evidence-root"),
                "BYSTORE_RECOVERY_SNAPSHOT_ROOT": str(self.protected / "recovery-snapshots"),
            },
            clear=True,
        )
        self.env.start()
        self.addCleanup(self.env.stop)
        self.addCleanup(self.temporary.cleanup)

    def _create(self):
        result = task_workspace.create_workspace("BST-CFG-0015")
        return Path(result["workspace"])

    def _seal(self, workspace, *, retained=(), outcome="completed"):
        checks = {key: True for key in task_workspace.REQUIRED_CLOSURE}
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            return task_workspace.seal_workspace(
                str(workspace), outcome=outcome, checks=checks, retained_paths=list(retained)
            )

    def test_read_only_inventory_and_capacity_gate(self):
        workspace = self._create()
        marker = workspace / task_workspace.MANIFEST_NAME
        original = marker.read_bytes()
        (self.root / "unmarked").mkdir()
        minimum = 30_000_000_000
        for size in (100_000_000_000, 1_000_000_000_000):
            for free, projected, status in (
                (minimum - 1, 0, 3),
                (minimum, 0, 0),
                (minimum + 99, 100, 3),
                (minimum + 100, 100, 0),
            ):
                capacity = mock.Mock(f_bavail=free, f_bfree=size, f_blocks=size, f_frsize=1)
                with mock.patch.object(os, "statvfs", return_value=capacity), redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(task_workspace.main(
                        ["inventory", "--preflight", "--projected-peak-bytes", str(projected)]
                    ), status)
                report = json.loads(output.getvalue())
                self.assertEqual(report["available_bytes"], free)
                self.assertEqual(report["minimum_available_bytes"], minimum)
                self.assertEqual(report["projected_available_bytes"], free - projected)
                self.assertEqual(report["marked_workspaces"], [workspace.name])
        self.assertEqual(original, marker.read_bytes())

    def test_preflight_sums_concurrent_writes_on_the_same_volume(self):
        recovery = self.protected / "recovery-snapshots"
        peak = 30_000_000_000 + 199
        for available, status in ((peak, 3), (peak + 1, 0)):
            capacity = mock.Mock(f_bavail=available, f_blocks=100_000_000_000, f_frsize=1)
            with mock.patch.object(os, "statvfs", return_value=capacity), redirect_stdout(io.StringIO()) as output:
                self.assertEqual(task_workspace.main([
                    "preflight", "--volume", str(recovery), "100", "--volume", str(self.root), "100",
                ]), status)
            report = json.loads(output.getvalue())
            self.assertEqual(len(report["volumes"]), 1)
            self.assertEqual(report["volumes"][0]["projected_peak_bytes"], 200)

    def test_capacity_reserves_each_volume_and_rejects_negative_projections(self):
        recovery = self.protected / "recovery-snapshots"
        with mock.patch.object(Path, "stat", side_effect=[mock.Mock(st_dev=1), mock.Mock(st_dev=2)]), \
             mock.patch.object(os, "statvfs", side_effect=[
                mock.Mock(f_bavail=30_000_000_100, f_blocks=100_000_000_000, f_frsize=1),
                mock.Mock(f_bavail=30_000_000_099, f_blocks=100_000_000_000, f_frsize=1),
             ]):
            reports = task_workspace.volume_preflight([(self.root, 100), (recovery, 100)])
        self.assertEqual([report["low_space"] for report in reports], [False, True])
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "nonnegative byte count"):
            task_workspace.capacity(self.root, -1)

    def test_separate_sdk_package_and_native_variants_preserve_sources_and_results(self):
        workspace = self._create()
        candidates = [
            "Build/iphoneos/Build", "Build/iphonesimulator/Build",
            "host/Build/arm64-apple-macosx/debug", "swiftpm/arm64-apple-macosx/release",
            "rust/target/aarch64-apple-ios/release/incremental", "native/host-clang-cache",
            "RuntimeDerivedData/Build", "DeviceDerivedData/Build", "xcode/Build/Intermediates.noindex",
            "host/other/out/v5", "swift/out/Intermediates.noindex",
            "other/DerivedData/Build", ".build/arm64-apple-macosx/debug",
        ]
        protected = [
            "Build/iphonesimulator/Logs/Test.xcresult", "native/lib", "rust/target/release",
            "SourcePackages/checkouts/pkg/.build/debug", "backup.xcarchive/ModuleCache.noindex",
        ]
        for relative in candidates + protected:
            directory = workspace / relative
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "sample").write_text("preserve on preview")
        report = task_workspace.inventory(str(workspace))
        self.assertEqual(report["generated_candidates"], sorted(candidates))
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            for relative in candidates:
                result = task_workspace.prune_workspace_artifact(str(workspace), relative)
                self.assertTrue(result["dry_run"])
                self.assertTrue((workspace / relative / "sample").exists())
                task_workspace.prune_workspace_artifact(str(workspace), relative, apply=True)
            for relative in protected:
                with self.assertRaises(task_workspace.WorkspaceError):
                    task_workspace.prune_workspace_artifact(str(workspace), relative)
                self.assertTrue((workspace / relative / "sample").is_file())
        self.assertEqual(task_workspace.inventory(str(workspace))["generated_candidates"], [])

    def test_nested_protected_tree_blocks_variant_prune(self):
        workspace = self._create()
        path = "Build/iphoneos/Build"
        (workspace / path / "checkouts").mkdir(parents=True)
        with mock.patch.object(task_workspace, "_check_no_open_files"), self.assertRaisesRegex(
            task_workspace.WorkspaceError, "protected subtree"
        ):
            task_workspace.prune_workspace_artifact(str(workspace), path, apply=True)
        self.assertTrue((workspace / path).exists())

    def test_process_reference_without_open_file_blocks_cleanup(self):
        workspace = self._create()
        empty = mock.Mock(stdout="", stderr="", returncode=1)
        with mock.patch.object(shutil, "which", return_value="lsof"), mock.patch.object(
            task_workspace.subprocess, "run", return_value=empty
        ), mock.patch.object(task_workspace.subprocess, "check_output",
                             return_value=f"0 compiler {workspace}/Build".encode()):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "active process"):
                task_workspace._check_no_open_files(workspace)

    @unittest.skipUnless(hasattr(os.stat_result, "st_birthtime"), "volume identity uses macOS birth times")
    def test_remount_requires_prior_receipt_same_volume_birth_and_inode(self):
        volume = "ef297864-bee6-40a4-b69a-98845e2e4ad1"
        with mock.patch.object(task_workspace, "_volume_id", return_value=volume), mock.patch.object(
            task_workspace, "_check_no_open_files"
        ):
            workspace = self._create()
            marker = workspace / task_workspace.MANIFEST_NAME
            before = json.loads(marker.read_bytes())
            older = before["root_device"] + 1
            previous = dict(before, root_device=older, workspace_device=older)
            for key, bad in [("volume_uuid", None), ("volume_uuid", "other"), ("root_inode", 0),
                             ("workspace_inode", 0), ("workspace_birth", 0), ("root_birth", 0)]:
                task_workspace._atomic_json(marker, dict(previous, **{key: bad}))
                digest = task_workspace._marker_digest(workspace)
                with self.assertRaises(task_workspace.WorkspaceError):
                    task_workspace.rebind_workspace(str(workspace), digest, apply=True)
                self.assertEqual(task_workspace._marker_digest(workspace), digest)
            task_workspace._atomic_json(marker, previous)
            digest = task_workspace._marker_digest(workspace)
            with self.assertRaises(task_workspace.WorkspaceError):
                task_workspace.inventory(str(workspace))
            with self.assertRaises(task_workspace.WorkspaceError):
                task_workspace.rebind_workspace(str(workspace), "0" * 64, apply=True)
            preview = task_workspace.rebind_workspace(str(workspace), digest)
            self.assertEqual(preview["manifest_sha256"], digest)
            result = task_workspace.rebind_workspace(str(workspace), digest, apply=True)
            self.assertEqual(result["previous_sha256"], digest)
            self.assertEqual(task_workspace._read_manifest(workspace, self.root), before)
            with self.assertRaises(task_workspace.WorkspaceError):
                task_workspace.rebind_workspace(str(workspace), digest, apply=True)

    def test_targeted_prune_preserves_open_task_workspace_and_result_artifacts(self):
        workspace = self._create()
        product = workspace / "DerivedData" / "ByStore" / "Build" / "Products" / "Debug-iphonesimulator" / "ByStore.app"
        product.mkdir(parents=True)
        (product / "Contents").mkdir()
        (product / "Contents" / "binary").write_bytes(b"reproducible product" * 1024)
        result = workspace / "DerivedData" / "Logs" / "Test" / "qualification.xcresult"
        result.mkdir(parents=True)
        (result / "result.json").write_text("required result", encoding="utf-8")
        retained = "DerivedData/Logs/Test/qualification.xcresult"

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            preview = task_workspace.prune_workspace_artifact(
                str(workspace), "DerivedData/ByStore/Build/Products", retained_paths=[retained]
            )
            self.assertTrue(preview["dry_run"])
            self.assertFalse(preview["removed"])
            self.assertEqual(preview["retained_paths"], [retained])
            self.assertTrue(product.exists())
            self.assertTrue(result.exists())
            manifest = task_workspace._read_manifest(workspace, self.root)
            self.assertEqual(manifest["state"], "active")
            self.assertEqual(manifest["retained_paths"], [])

            removed = task_workspace.prune_workspace_artifact(
                str(workspace),
                "DerivedData/ByStore/Build/Products",
                apply=True,
                retained_paths=[retained],
            )

        self.assertTrue(removed["removed"])
        self.assertGreater(removed["estimated_allocated_bytes"], 0)
        self.assertFalse(product.exists())
        self.assertTrue((result / "result.json").is_file())
        manifest = task_workspace._read_manifest(workspace, self.root)
        self.assertEqual(manifest["state"], "active")
        self.assertEqual(manifest["prune_operations"][0]["status"], "removed")
        self.assertEqual(manifest["retained_paths"], [retained])
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            self._seal(workspace)
        self.assertEqual(task_workspace._read_manifest(workspace, self.root)["retained_paths"], [retained])

    def test_targeted_prune_rejects_unknown_and_dependency_paths(self):
        workspace = self._create()
        source = workspace / "Sources" / "important.swift"
        source.parent.mkdir()
        source.write_text("preserve source", encoding="utf-8")
        checkout = workspace / ".build" / "checkouts" / "dependency"
        checkout.mkdir(parents=True)

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "recognized generated"):
                task_workspace.prune_workspace_artifact(str(workspace), "Sources")
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "recognized generated"):
                task_workspace.prune_workspace_artifact(str(workspace), ".build/checkouts")

        self.assertTrue(source.is_file())
        self.assertTrue(checkout.is_dir())

    def test_targeted_prune_rejects_result_bundles_inside_build_outputs(self):
        workspace = self._create()
        products = workspace / ".build" / "out" / "Products"
        result = products / "required.xcresult"
        result.mkdir(parents=True)
        (result / "Info.plist").write_text("required result", encoding="utf-8")

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "result/archive bundle"):
                task_workspace.prune_workspace_artifact(
                    str(workspace), ".build/out/Products", apply=True
                )

        self.assertTrue((result / "Info.plist").is_file())
        self.assertNotIn("prune_operations", task_workspace._read_manifest(workspace, self.root))

    def test_targeted_prune_cannot_overlap_retained_artifact(self):
        workspace = self._create()
        product = workspace / "DerivedData" / "ByStore" / "Build" / "Products" / "ByStore.app"
        product.mkdir(parents=True)
        (product / "binary").write_bytes(b"retained")
        self._seal(workspace, retained=("DerivedData/ByStore/Build/Products/ByStore.app",), outcome="failed")

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "retained artifact"):
                task_workspace.prune_workspace_artifact(
                    str(workspace), "DerivedData/ByStore/Build/Products", apply=True
                )

        self.assertTrue((product / "binary").is_file())

    def test_targeted_prune_rejects_symlink_candidates_and_active_workspaces(self):
        workspace = self._create()
        outside = self.base / "outside-build"
        outside.mkdir()
        alias = workspace / "DerivedData" / "ByStore" / "Build"
        alias.parent.mkdir(parents=True)
        alias.symlink_to(outside, target_is_directory=True)
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "symbolic link"):
                task_workspace.prune_workspace_artifact(
                    str(workspace), "DerivedData/ByStore/Build", apply=True
                )
        self.assertTrue(outside.is_dir())

        other = self._create()
        output = other / "DerivedData" / "ByStore" / "Build"
        output.mkdir(parents=True)
        with mock.patch.object(
            task_workspace, "_check_no_open_files", side_effect=task_workspace.WorkspaceError("active")
        ):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "active"):
                task_workspace.prune_workspace_artifact(str(other), "DerivedData/ByStore/Build", apply=True)
        self.assertTrue(output.is_dir())

    def test_interrupted_targeted_prune_has_identity_bound_resume(self):
        workspace = self._create()
        output = workspace / ".build" / "arm64-apple-macosx" / "debug"
        output.mkdir(parents=True)
        (output / "product.o").write_bytes(b"reproducible" * 2048)

        with mock.patch.object(task_workspace, "_check_no_open_files"), mock.patch.object(
            task_workspace, "_remove_workspace_artifact", side_effect=OSError("interrupted fixture")
        ):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "resume operation"):
                task_workspace.prune_workspace_artifact(
                    str(workspace), ".build/arm64-apple-macosx/debug", apply=True
                )

        manifest = task_workspace._read_manifest(workspace, self.root)
        operation = manifest["prune_operations"][0]
        self.assertEqual(operation["status"], "pending")
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            preview = task_workspace.resume_prune_artifact(str(workspace), operation["operation_id"])
            self.assertTrue(preview["dry_run"])
            self.assertTrue(output.exists())
            completed = task_workspace.resume_prune_artifact(
                str(workspace), operation["operation_id"], apply=True
            )
            retried = task_workspace.resume_prune_artifact(
                str(workspace), operation["operation_id"], apply=True
            )

        self.assertTrue(completed["removed"])
        self.assertFalse(output.exists())
        self.assertTrue(retried["already_complete"])

    def test_prune_cli_is_dry_run_without_apply(self):
        workspace = self._create()
        output = workspace / ".build" / "out" / "Products"
        output.mkdir(parents=True)
        (output / "product").write_text("fixture", encoding="utf-8")
        result = workspace / "Results" / "host.xcresult"
        result.mkdir(parents=True)
        (result / "Info.plist").write_text("result", encoding="utf-8")
        retained = "Results/host.xcresult"

        def run_cli(args):
            output_text = io.StringIO()
            with redirect_stdout(output_text), mock.patch.object(task_workspace, "_check_no_open_files"):
                result = task_workspace.main(args)
            self.assertEqual(result, 0)
            return json.loads(output_text.getvalue())

        preview = run_cli(
            ["prune", "--workspace", str(workspace), "--path", ".build/out/Products", "--retain", retained]
        )
        self.assertTrue(preview["dry_run"])
        self.assertEqual(preview["retained_paths"], [retained])
        self.assertTrue(output.is_dir())
        removed = run_cli(
            [
                "prune",
                "--workspace",
                str(workspace),
                "--path",
                ".build/out/Products",
                "--retain",
                retained,
                "--apply",
            ]
        )
        self.assertTrue(removed["removed"])
        self.assertFalse(output.exists())
        self.assertTrue((result / "Info.plist").is_file())
        self.assertEqual(task_workspace._read_manifest(workspace, self.root)["retained_paths"], [retained])

    def test_create_uses_unique_task_owned_directories(self):
        first = self._create()
        second = self._create()
        self.assertNotEqual(first, second)
        self.assertEqual(first.parent, self.root)
        self.assertEqual(second.parent, self.root)
        self.assertTrue((first / task_workspace.MANIFEST_NAME).is_file())
        self.assertTrue((second / task_workspace.MANIFEST_NAME).is_file())

    def test_cleanup_defaults_to_dry_run_then_removal_is_idempotent(self):
        workspace = self._create()
        payload = workspace / "DerivedData" / "small-build-output"
        payload.parent.mkdir()
        payload.write_bytes(b"fixture" * 1024)
        self._seal(workspace)

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            dry_run = task_workspace.cleanup_workspace(str(workspace))
            self.assertTrue(dry_run["dry_run"])
            self.assertGreaterEqual(dry_run["estimated_allocated_bytes"], payload.stat().st_size)
            self.assertTrue(workspace.exists())

            removed = task_workspace.cleanup_workspace(str(workspace), apply=True)
            self.assertTrue(removed["removed"])
            self.assertGreaterEqual(removed["observed_volume_free_delta_bytes"], 0)
            repeated = task_workspace.cleanup_workspace(str(workspace), apply=True)

        self.assertTrue(repeated["already_removed"])
        self.assertFalse(workspace.exists())

    def test_outside_root_and_protected_roots_are_rejected(self):
        outside = self.base / "outside"
        outside.mkdir()
        with self.assertRaises(task_workspace.WorkspaceError):
            task_workspace.cleanup_workspace(str(outside))

        protected = self.protected / "licensing-history" / "evidence-root"
        os.environ["BYSTORE_TASK_TMP_ROOT"] = str(protected)
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "overlaps protected storage"):
            task_workspace.create_workspace("BST-CFG-0015")

        nested_scratch = self.protected / "scratch"
        nested_scratch.mkdir()
        os.environ["BYSTORE_TASK_TMP_ROOT"] = str(nested_scratch)
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "overlaps protected storage"):
            task_workspace.create_workspace("BST-CFG-0015")

    def test_missing_protected_root_fails_closed(self):
        del os.environ["BYSTORE_RECOVERY_SNAPSHOT_ROOT"]
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "Set BYSTORE_RECOVERY_SNAPSHOT_ROOT"):
            task_workspace.create_workspace("BST-CFG-0015")

    def test_workspace_symlink_path_is_rejected(self):
        target = self.base / "outside-target"
        target.mkdir()
        alias = self.root / "bst-cfg-0015-linked"
        alias.symlink_to(target, target_is_directory=True)
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "real directory"):
            task_workspace.cleanup_workspace(str(alias))
        self.assertTrue(target.exists())

    def test_symlink_inside_workspace_is_unlinked_without_following_target(self):
        workspace = self._create()
        target = self.base / "private-target.txt"
        target.write_text("must survive", encoding="utf-8")
        (workspace / "external-link").symlink_to(target)
        self._seal(workspace)

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            report = task_workspace.cleanup_workspace(str(workspace), apply=True)

        self.assertTrue(report["removed"])
        self.assertGreaterEqual(report["symlinks_unfollowed"], 1)
        self.assertEqual(target.read_text(encoding="utf-8"), "must survive")

    def test_retained_evidence_prevents_workspace_removal(self):
        workspace = self._create()
        log = workspace / "logs" / "failure.log"
        log.parent.mkdir()
        log.write_text("diagnostic evidence", encoding="utf-8")
        self._seal(workspace, retained=("logs/failure.log",), outcome="failed")

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "explicitly retained"):
                task_workspace.cleanup_workspace(str(workspace), apply=True)

        self.assertTrue(log.is_file())

    def test_retained_artifacts_can_be_released_after_external_verification(self):
        workspace = self._create()
        log = workspace / "logs" / "failure.log"
        log.parent.mkdir()
        log.write_text("diagnostic evidence", encoding="utf-8")
        self._seal(workspace, retained=("logs/failure.log",), outcome="failed")
        checks = {key: True for key in task_workspace.REQUIRED_CLOSURE}

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            released = task_workspace.release_retained_artifacts(str(workspace), checks=checks)
            self.assertEqual(released["released_paths"], ["logs/failure.log"])
            manifest = task_workspace._read_manifest(workspace, self.root)
            self.assertEqual(manifest["retained_paths"], [])
            self.assertEqual(manifest["retention_release"]["paths"], ["logs/failure.log"])

            preview = task_workspace.cleanup_workspace(str(workspace))
            self.assertTrue(preview["dry_run"])
            removed = task_workspace.cleanup_workspace(str(workspace), apply=True)

        self.assertTrue(removed["removed"])
        self.assertFalse(workspace.exists())

    def test_cli_releases_verified_retention_before_cleanup_and_is_idempotent(self):
        workspace = self._create()
        (workspace / "diagnostics.log").write_text("preserved fixture", encoding="utf-8")
        self._seal(workspace, retained=("diagnostics.log",), outcome="failed")
        closure_args = [
            "--validation-complete",
            "--logs-collected",
            "--evidence-published",
            "--evidence-verified",
            "--roadmap-regenerated",
            "--receipts-current",
            "--required-artifacts-preserved",
            "--reference-audit-complete",
            "--no-active-processes",
        ]

        def run_cli(args):
            output = io.StringIO()
            with redirect_stdout(output), mock.patch.object(task_workspace, "_check_no_open_files"):
                result = task_workspace.main(args)
            self.assertEqual(result, 0)
            return json.loads(output.getvalue())

        release_args = ["release-retained", "--workspace", str(workspace), *closure_args]
        released = run_cli(release_args)
        self.assertEqual(released["released_paths"], ["diagnostics.log"])
        manifest = task_workspace._read_manifest(workspace, self.root)
        self.assertEqual(manifest["retained_paths"], [])
        self.assertEqual(manifest["retention_release"]["paths"], ["diagnostics.log"])

        retried = run_cli(release_args)
        self.assertTrue(retried["already_released"])
        preview = run_cli(["cleanup", "--workspace", str(workspace)])
        self.assertTrue(preview["dry_run"])
        self.assertFalse(preview["removed"])
        self.assertTrue(workspace.exists())
        removed = run_cli(["cleanup", "--workspace", str(workspace), "--apply"])
        self.assertTrue(removed["removed"])
        self.assertFalse(workspace.exists())

    def test_retained_artifact_release_requires_complete_revalidation(self):
        workspace = self._create()
        log = workspace / "logs" / "failure.log"
        log.parent.mkdir()
        log.write_text("diagnostic evidence", encoding="utf-8")
        self._seal(workspace, retained=("logs/failure.log",), outcome="cancelled")
        checks = {key: True for key in task_workspace.REQUIRED_CLOSURE}
        checks["evidence_verified"] = False

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "evidence_verified"):
                task_workspace.release_retained_artifacts(str(workspace), checks=checks)

        manifest = task_workspace._read_manifest(workspace, self.root)
        self.assertEqual(manifest["retained_paths"], ["logs/failure.log"])
        self.assertTrue(log.is_file())

    def test_active_workspace_is_preserved(self):
        workspace = self._create()
        self._seal(workspace)
        with mock.patch.object(
            task_workspace, "_check_no_open_files", side_effect=task_workspace.WorkspaceError("active")
        ):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "active"):
                task_workspace.cleanup_workspace(str(workspace), apply=True)
        self.assertTrue(workspace.exists())

    def test_concurrent_workspaces_are_isolated(self):
        first = self._create()
        second = self._create()
        (first / "result").write_text("first", encoding="utf-8")
        (second / "result").write_text("second", encoding="utf-8")
        self._seal(first)
        self._seal(second)

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            task_workspace.cleanup_workspace(str(first), apply=True)

        self.assertFalse(first.exists())
        self.assertEqual((second / "result").read_text(encoding="utf-8"), "second")

    def test_malformed_or_missing_ownership_metadata_is_rejected(self):
        workspace = self._create()
        marker = workspace / task_workspace.MANIFEST_NAME
        marker.write_text("{broken", encoding="utf-8")
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "malformed"):
            task_workspace.cleanup_workspace(str(workspace), apply=True)
        self.assertTrue(workspace.exists())

        missing_marker = self._create()
        (missing_marker / task_workspace.MANIFEST_NAME).unlink()
        with self.assertRaises(task_workspace.WorkspaceError):
            task_workspace.cleanup_workspace(str(missing_marker), apply=True)
        self.assertTrue(missing_marker.exists())

    def test_interrupted_cleanup_is_journaled_and_resumable(self):
        workspace = self._create()
        (workspace / "output").write_text("fixture", encoding="utf-8")
        self._seal(workspace)

        with mock.patch.object(task_workspace, "_check_no_open_files"), mock.patch.object(
            task_workspace, "_remove_workspace_at_root", side_effect=OSError("interrupted fixture")
        ):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "cleanup interrupted"):
                task_workspace.cleanup_workspace(str(workspace), apply=True)

        journal = next(self.root.glob(".bystore-task-cleanup-*.json"))
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            preview = task_workspace.resume_cleanup(str(journal))
            self.assertTrue(preview["dry_run"])
            self.assertTrue(workspace.exists())
            finished = task_workspace.resume_cleanup(str(journal), apply=True)
            repeated = task_workspace.resume_cleanup(str(journal), apply=True)

        self.assertTrue(finished["removed"])
        self.assertTrue(repeated["already_removed"])
        self.assertFalse(workspace.exists())

    def test_git_worktree_and_external_hard_links_fail_closed(self):
        git_workspace = self._create()
        (git_workspace / ".git").write_text("gitdir: outside", encoding="utf-8")
        self._seal(git_workspace)
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "Git repository"):
                task_workspace.cleanup_workspace(str(git_workspace), apply=True)
        self.assertTrue(git_workspace.exists())

        linked_workspace = self._create()
        file = linked_workspace / "result"
        file.write_text("linked", encoding="utf-8")
        os.link(file, self.base / "outside-hard-link")
        self._seal(linked_workspace)
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "external path"):
                task_workspace.cleanup_workspace(str(linked_workspace), apply=True)
        self.assertTrue(file.exists())
        self.assertEqual((self.base / "outside-hard-link").read_text(encoding="utf-8"), "linked")

    def test_internal_hard_links_are_counted_once_and_removable(self):
        workspace = self._create()
        first = workspace / "first"
        first.write_bytes(b"internal hard link fixture" * 1024)
        os.link(first, workspace / "second")
        self._seal(workspace)

        with mock.patch.object(task_workspace, "_check_no_open_files"):
            preview = task_workspace.cleanup_workspace(str(workspace))
            self.assertEqual(preview["internal_hard_link_groups"], 1)
            removed = task_workspace.cleanup_workspace(str(workspace), apply=True)

        self.assertTrue(removed["removed"])
        self.assertFalse(workspace.exists())

    def test_workspace_is_bound_to_original_task_root_identity(self):
        workspace = self._create()
        moved = self.base / "tmp-original"
        self.root.rename(moved)
        self.root.mkdir()
        os.environ["BYSTORE_TASK_TMP_ROOT"] = str(self.root)
        with self.assertRaisesRegex(task_workspace.WorkspaceError, "ownership metadata"):
            task_workspace._read_manifest(moved / workspace.name, self.root)
        self.assertTrue((moved / workspace.name / task_workspace.MANIFEST_NAME).exists())

    def test_cli_seal_includes_reference_audit_gate(self):
        namespace = task_workspace._parser().parse_args(
            [
                "seal",
                "--workspace",
                str(self._create()),
                "--outcome",
                "completed",
                "--validation-complete",
                "--logs-collected",
                "--evidence-published",
                "--evidence-verified",
                "--roadmap-regenerated",
                "--receipts-current",
                "--required-artifacts-preserved",
                "--reference-audit-complete",
                "--no-active-processes",
            ]
        )
        checks = task_workspace._closure_checks(namespace)
        self.assertEqual(set(checks), set(task_workspace.REQUIRED_CLOSURE))
        self.assertTrue(checks["reference_audit_complete"])

    def test_closure_requires_reference_audit_before_sealing(self):
        workspace = self._create()
        checks = {key: True for key in task_workspace.REQUIRED_CLOSURE}
        checks["reference_audit_complete"] = False
        with mock.patch.object(task_workspace, "_check_no_open_files"):
            with self.assertRaisesRegex(task_workspace.WorkspaceError, "reference_audit_complete"):
                task_workspace.seal_workspace(
                    str(workspace), outcome="completed", checks=checks, retained_paths=[]
                )
        self.assertEqual(task_workspace._read_manifest(workspace, self.root)["state"], "active")


if __name__ == "__main__":
    unittest.main()
