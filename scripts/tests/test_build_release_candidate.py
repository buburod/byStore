"""Contract tests for the pinned pre-sign recipe."""
from argparse import Namespace
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from test_verify_ipa import configuration, thin_image
import build_release_candidate as recipe
import verify_ipa as inspector


class BuildRecipeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.hashes = {}

    def image(self, directory, executable, identifier, *, kind="APPL", subtype=0, platform=2):
        directory.mkdir(parents=True)
        (directory / "Info.plist").write_bytes(configuration(identifier, executable, kind))
        binary = directory / executable
        binary.write_bytes(thin_image(subtype=subtype, platform=platform))
        binary.chmod(0o700)

    def app(self, *, widget=True, notices=True, subtype=0, platform=2, identifier=None):
        root = self.root / "ByStore.app"
        self.image(root, "ByStore", identifier or recipe.LOCAL_PREFIX, subtype=subtype, platform=platform)
        if widget:
            self.image(root / "PlugIns" / "ByStoreWidgets.appex", "ByStoreWidgets",
                       recipe.LOCAL_PREFIX + ".widgets", kind="XPC!")
        for name, source in recipe.NOTICES.items():
            body = name.encode()
            self.hashes[source] = hashlib.sha256(body).hexdigest()
            if notices:
                (root / name).write_bytes(body)
        for name in ("Assets.car", "byStore-grayscale-1024.png"):
            (root / name).write_bytes(b"synthetic asset")
        return root

    def rejected(self, reason):
        return self.assertRaisesRegex(inspector.Rejected, "^" + reason + "$")

    def testStableInventoryAndInspectorManifestOfTheSameProduct(self):
        app = self.app()
        first = recipe.observe("ByStore", app, self.root / "scan1", self.hashes)
        second = recipe.observe("ByStore", app, self.root / "scan2", self.hashes)
        self.assertEqual(first, second)
        self.assertEqual(set(first["bundles"]), {recipe.BUNDLES["ByStore"][0], recipe.BUNDLES["ByStoreWidgets"][0]})
        receipts = self.root / "receipts"
        receipts.mkdir()
        recipe.describe(receipts, first, {"revision": "a" * 40}, "b" * 64)
        expected = inspector.read_manifest(receipts / "manifest.json")
        observed = inspector.inspect(app, expected, receipts, self.root)
        self.assertEqual(observed["artifact_sha256"], first["artifact_sha256"])
        self.assertEqual(observed["linkage_sha256"], first["linkage_sha256"])
        self.assertEqual(observed["signature"]["mode"], "unsigned")

    def testMissingWidgetRefusesEvenWhenAppIsStructurallyValid(self):
        app = self.app(widget=False)
        with self.rejected("recipe_bundle_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testUnexpectedButWellFormedBundleIdentityRefuses(self):
        app = self.app(widget=False, identifier="org.fixture.other")
        with self.rejected("recipe_bundle_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testWrongDeviceSliceRefuses(self):
        app = self.app(subtype=2)
        with self.rejected("recipe_slice_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testSimulatorPlatformRefuses(self):
        app = self.app(platform=7)
        with self.rejected("product_platform_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testMissingAndMismatchedNoticesRefuse(self):
        app = self.app(notices=False)
        with self.rejected("required_notice_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan1", self.hashes)
        for name in recipe.NOTICES:
            (app / name).write_bytes(name.encode())
        (app / "LICENSE.txt").write_text("different notice")
        with self.rejected("required_notice_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan2", self.hashes)

    def testMissingAppearanceResourceRefuses(self):
        app = self.app()
        (app / "Assets.car").unlink()
        with self.rejected("required_asset_missing"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testProtectedMaterialAndProvisioningAreRefused(self):
        app = self.app()
        material = app / "unexpected.json"
        material.write_bytes(b"test banner " + inspector.PROTECTED_MARKERS[0])
        with self.rejected("protected_material"):
            recipe.observe("ByStore", app, self.root / "scan1", self.hashes)
        material.unlink()
        (app / "embedded.mobileprovision").write_bytes(b"synthetic receipt")
        with self.rejected("signature_mode_mismatch"):
            recipe.observe("ByStore", app, self.root / "scan2", self.hashes)

    def testExtraNativeImageCannotJoinTheProduct(self):
        app = self.app()
        framework = app / "Frameworks"
        framework.mkdir()
        binary = framework / "Unexpected.dylib"
        binary.write_bytes(thin_image(kind=6))
        binary.chmod(0o700)
        with self.rejected("unexpected_recipe_code"):
            recipe.observe("ByStore", app, self.root / "scan", self.hashes)

    def testDebugNormalizationRemovesOnlyTheExactBuildRunpath(self):
        helper = self.root / "ByStoreBackupHelper.app"
        self.image(helper, "ByStoreBackupHelper", recipe.LOCAL_PREFIX + ".helper")
        known = self.root / "PackageFrameworks"
        metadata = (
            f"          cmd LC_RPATH\n      cmdsize 72\n         path {known} (offset 12)\n"
            "          cmd LC_RPATH\n      cmdsize 40\n         path @executable_path/Frameworks (offset 12)\n"
        )
        with patch.object(recipe, "run", side_effect=[metadata.encode(), b"", b""]) as command:
            self.assertEqual(recipe.prepare_unsigned_images("ByStoreBackupHelper", "Debug", self.root, {}),
                             {"removed_debug_build_runpaths": 1, "prepared_unsigned_images": 1})
        invocation = command.call_args_list[1].args[0]
        self.assertEqual(invocation[1:4], ["install_name_tool", "-delete_rpath", str(known)])
        self.assertEqual(command.call_args.args[0][1:3], ["strip", "-S"])

    def testDebugNormalizationRefusesAnySignedImageBeforeEditing(self):
        helper = self.root / "ByStoreBackupHelper.app"
        self.image(helper, "ByStoreBackupHelper", recipe.LOCAL_PREFIX + ".helper")
        with patch.object(recipe, "run", return_value=b"      cmd LC_CODE_SIGNATURE\n") as command:
            with self.rejected("signature_mode_mismatch"):
                recipe.prepare_unsigned_images("ByStoreBackupHelper", "Release", self.root, {})
        self.assertEqual(command.call_count, 1)

    def testReleaseStripsDebugMapsWithoutRewritingRunpaths(self):
        helper = self.root / "ByStoreBackupHelper.app"
        self.image(helper, "ByStoreBackupHelper", recipe.LOCAL_PREFIX + ".helper")
        with patch.object(recipe, "run", side_effect=[b"", b""]) as command:
            self.assertEqual(recipe.prepare_unsigned_images("ByStoreBackupHelper", "Release", self.root, {}),
                             {"removed_debug_build_runpaths": 0, "prepared_unsigned_images": 1})
        self.assertEqual(command.call_args.args[0][1:3], ["strip", "-S"])

    def testWrongToolchainPinRefusesBeforeBuild(self):
        fixture = {"schema": "bystore-build-input-inventory/v1", "toolchain_pin": {}, "checks": []}
        with patch.object(recipe, "run", return_value=json.dumps(fixture).encode()):
            with self.rejected("pinned_inventory_mismatch"):
                recipe.inventory({})

    def testUnexpectedDependencyLockRefusesBeforeBuild(self):
        fixture = {
            "schema": "bystore-build-input-inventory/v1", "toolchain_pin": recipe.tools.PINNED_TOOLCHAIN,
            "checks": [], "project": {"package_resolved_files": ["Package.resolved"],
                                      "tracked_package_resolved_files": ["Package.resolved"]},
        }
        with patch.object(recipe, "run", return_value=json.dumps(fixture).encode()):
            with self.rejected("dependency_lock_mismatch"):
                recipe.inventory({})

    def approval(self, **edits):
        targets = recipe.SELECTIONS["app"]
        data = {
            "schema": "bystore-qa-build-approval/v1", "cell": "G01", "revision": "a" * 40,
            "inputs_sha256": "b" * 64, "configuration": "Debug", "products": list(targets),
            "expires_at": 4_000_000_000, "team": "SYNTHQA001", "namespace": "org.invalid.bystore.qa",
            "signer_certificate_sha256": "c" * 64,
            "bundle_identifiers": {"ByStore": "org.invalid.bystore.qa", "ByStoreWidgets": "org.invalid.bystore.qa.widgets"},
            **edits,
        }
        receipt = self.root / "owner-approval.json"
        receipt.write_bytes(recipe.encoded(data))
        args = Namespace(mode="qa", configuration="Debug", products="app", output=self.root / "candidate",
                         qa_approval=receipt, qa_approval_sha256=hashlib.sha256(receipt.read_bytes()).hexdigest(),
                         expect_inputs=None, dry_run=True)
        return args, targets, data

    def testApprovalRequiresExactDigestConfigurationAndSelectedTargets(self):
        args, targets, data = self.approval()
        self.assertEqual(recipe.read_approval(args, targets), (data, args.qa_approval_sha256))
        with self.rejected("qa_scope_mismatch"):
            recipe.read_approval(args, recipe.SELECTIONS["app-and-helper"])
        args.configuration = "Release"
        with self.rejected("qa_scope_mismatch"):
            recipe.read_approval(args, targets)
        args.qa_approval_sha256 = "d" * 64
        with self.rejected("qa_approval_digest_mismatch"):
            recipe.read_approval(args, targets)

    def testApprovalRefusesForeignWidgetOrExpiredAuthority(self):
        args, targets, _ = self.approval(bundle_identifiers={
            "ByStore": "org.invalid.bystore.qa.application", "ByStoreWidgets": "org.invalid.bystore.qa.foreign"})
        with self.rejected("qa_namespace_mismatch"):
            recipe.read_approval(args, targets)
        args, targets, _ = self.approval(expires_at=0)
        with self.rejected("qa_approval_expired"):
            recipe.read_approval(args, targets)

    def testQAHandoffRecordKeepsSignerAndNamespacePrivate(self):
        inputs = {"revision": "a" * 40, "worktree_dirty": False}
        args, _, data = self.approval(inputs_sha256=recipe.canonical_digest(inputs))
        with patch.object(recipe, "inventory", return_value=(inputs, {})), patch.object(recipe, "build") as build:
            plan = recipe.execute(args)
        build.assert_not_called()
        self.assertEqual(plan["qa_authorization"], {"cell": "G01", "approval_sha256": args.qa_approval_sha256})
        self.assertEqual(plan["external_signing"], "required")
        for value in (data["team"], data["namespace"], data["signer_certificate_sha256"]):
            self.assertNotIn(value, json.dumps(plan))
        self.assertFalse(args.output.exists())

    def testStaleApprovedInputsCannotReachBuild(self):
        args, _, _ = self.approval()
        with patch.object(recipe, "inventory", return_value=({"revision": "a" * 40}, {})), \
                patch.object(recipe, "build") as build, self.rejected("qa_inputs_mismatch"):
            recipe.execute(args)
        build.assert_not_called()
        self.assertFalse(args.output.exists())

    def testStagingUsesThePinnedBytesAndRejectsLateChanges(self):
        source = self.root / "source"
        source.mkdir()
        original = source / "input.txt"
        original.write_bytes(b"approved source")
        expected = hashlib.sha256(original.read_bytes()).hexdigest()
        first = self.root / "first"
        second = self.root / "second"
        with patch.object(recipe, "ROOT", source):
            recipe.stage_inputs(first, {"input.txt": expected})
            original.write_bytes(b"changed source")
            with self.rejected("build_inputs_changed"):
                recipe.stage_inputs(second, {"input.txt": expected})
        self.assertEqual((first / "input.txt").read_bytes(), b"approved source")

    def testSourceDriftCannotPublishAnOtherwiseValidProduct(self):
        helper = self.root / "ByStoreBackupHelper.app"
        self.image(helper, "ByStoreBackupHelper", recipe.LOCAL_PREFIX + ".helper")
        initial = {"revision": "a" * 40, "worktree_dirty": False}
        changed = {**initial, "revision": "b" * 40}
        args = Namespace(mode="unsigned", configuration="Release", products="helper", output=self.root / "candidate",
                         qa_approval=None, qa_approval_sha256=None, expect_inputs=None, dry_run=False)
        with patch.object(recipe, "inventory", side_effect=[(initial, {}), (changed, {})]), \
                patch.object(recipe, "check_scheme"), \
                patch.object(recipe, "build", return_value=(helper, {"status": "succeeded"})), \
                self.rejected("build_inputs_changed"):
            recipe.execute(args)
        self.assertFalse(args.output.exists())


if __name__ == "__main__":
    unittest.main()
