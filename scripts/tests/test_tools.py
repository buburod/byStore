"""Regression coverage for the shareable tool inventory and build admission."""
import json
from pathlib import Path
import subprocess
import tempfile
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import tools


class ToolInventoryTests(unittest.TestCase):
    def test_failed_build_settings_only_record_the_exit_classification(self):
        with patch.object(tools, "run", return_value=(65, "private-stdout-sentinel", "private-stderr-sentinel")):
            result = tools.parse_build_settings("ByStore", "Debug")

        self.assertEqual(result, {"_error": "xcodebuild exited 65"})

    def test_successful_settings_reject_unexpected_values_and_fields(self):
        output = ("    SWIFT_VERSION = 6.0\n"
                  "    SWIFT_STRICT_CONCURRENCY = private-policy-sentinel\n"
                  "    INFOPLIST_FILE = private-path-sentinel\n"
                  "    SECRET_TOKEN = private-token-sentinel")
        with patch.object(tools, "run", return_value=(0, output, "private-stderr-sentinel")):
            result = tools.parse_build_settings("ByStore", "Debug")

        self.assertEqual(result, {"SWIFT_VERSION": "6.0"})

    def test_timeout_does_not_publish_exception_text_or_pass_ambient_secrets(self):
        with patch.dict("os.environ", {"BYSTORE_TEST_TOKEN": "private-ambient-sentinel"}), patch.object(
            tools.subprocess, "run", side_effect=subprocess.TimeoutExpired(["mock-probe"], 60,
                                                                          stderr="private-timeout-sentinel")
        ) as probe:
            result = tools.run(["mock-probe"])

        self.assertEqual(result, (124, "", ""))
        self.assertNotIn("BYSTORE_TEST_TOKEN", probe.call_args.kwargs["env"])

    def test_any_unapproved_remote_package_fails_even_with_a_tracked_lock(self):
        inventory = {
            "toolchain_pin": {},
            "observed_toolchain": {name: dict.fromkeys(("version", "build", "architecture", "driver",
                                                        "swiftlang_version", "clang_build")) for name in (
                "macos", "xcode", "swift", "iphoneos_sdk", "iphonesimulator_sdk", "ios_simulator_runtime")},
            "effective_target_settings": {
                target: {configuration: {} for configuration in tools.CONFIGURATIONS} for target in tools.TARGETS
            },
            "project": {
                "remote_swift_package_reference_count": 1,
                "remote_package_manifest_inputs": [],
                "tracked_package_resolved_files": ["Unrelated/Package.resolved"],
                "swift_packages": [],
                "selected_local_package_paths_verified": False,
                "foundation_reference_is_sdk_relative": True,
                "has_versioned_sdk_path": False,
            },
            "generated_inputs": {"custom_shell_build_phase_count": 0, "custom_build_rule_count": 0},
            "reference_only": {"revisions": {}},
        }
        def package_status():
            return next(row["status"] for row in tools.evaluate_checks(inventory)
                        if row["id"] == "dependencies.noUnpinnedRemotePackages")

        self.assertEqual(package_status(), "FAIL")
        inventory["project"]["remote_swift_package_reference_count"] = 0
        self.assertEqual(package_status(), "PASS")
        inventory["project"]["remote_package_manifest_inputs"] = ["Packages/Unreviewed/Package.swift"]
        self.assertEqual(package_status(), "FAIL")

    def test_local_package_substitution_cannot_admit_a_build_settings_probe(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            paths = [str(Path(p).parent) for p in tools.LOCAL_PACKAGES]
            for package in paths:
                manifest = root / package / "Package.swift"
                manifest.parent.mkdir(parents=True)
                manifest.write_text("// fixture")
            self.assertTrue(tools.local_package_paths_are_admitted(root, paths))
            self.assertFalse(tools.local_package_paths_are_admitted(root, paths[:-1]))
            self.assertFalse(tools.local_package_paths_are_admitted(root, [*paths[:-1], paths[0]]))
            self.assertFalse(tools.local_package_paths_are_admitted(root, [*paths[:-1], "../private-module"]))

            package = root / paths[-1]
            substitution = root / "substituted-package"
            package.rename(substitution)
            package.symlink_to(substitution, target_is_directory=True)
            self.assertFalse(tools.local_package_paths_are_admitted(root, paths))

    def test_remote_registry_and_versioned_manifest_are_admitted_only_by_policy(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = "Package@swift-6.0.swift"
            (root / path).write_text('.package(\n id: "fixture.package", from: "1.0.0")')
            self.assertEqual(tools.remote_dependencies(root, [path], "isa = XCRemoteSwiftPackageReference;"),
                             (1, [path]))

    def test_successful_toolchain_probes_only_emit_parsed_fields(self):
        probes = {
            ("xcodebuild", "-version"): "Xcode 27.3\nBuild version 27C47\nprivate-xcode-sentinel",
            ("xcodebuild", "-version", "-sdk", "iphoneos"): (
                "private-sdk-sentinel\nProductVersion: 27.3\nProductBuildVersion: 24C60"
            ),
            ("xcrun", "swift", "--version"): (
                "swift-driver version: 1.168.6 Apple Swift version 6.4.4 "
                "(swiftlang-6.4.4.3.6 clang-2100.5.3.3)\nprivate-swift-sentinel"
            ),
            ("xcode-select", "-p"): "private-developer-path-sentinel",
            ("sw_vers", "-productVersion"): "private-version-sentinel",
        }
        with patch.object(tools, "run", side_effect=lambda argv: (
            (0, probes[tuple(argv)], "") if tuple(argv) in probes else (1, "", "private-probe-sentinel")
        )):
            result = tools.parse_toolchain()

        self.assertEqual(result["xcode"]["build"], "27C47")
        self.assertEqual(result["swift"]["swiftlang_version"], "6.4.4.3.6")
        self.assertEqual(result["iphoneos_sdk"]["build"], "24C60")
        self.assertNotIn("sentinel", json.dumps(result))
