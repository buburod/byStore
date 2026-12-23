#!/usr/bin/env python3
"""Read-only inventory and pin check for byStore build inputs.

This script uses only the Python standard library and does not resolve packages,
install tools, build products, or modify the checkout.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
PINNED_TOOLCHAIN = {
    "macos_version": "27.2.1",
    "macos_build": "26B131",
    "host_architecture": "arm64",
    "xcode_version": "27.3",
    "xcode_build": "27C47",
    "swift_driver": "1.168.6",
    "swift_version": "6.4.4",
    "swiftlang_version": "6.4.4.3.6",
    "clang_build": "2100.5.3.3",
    "ios_sdk_version": "27.3",
    "ios_sdk_build": "24C60",
    "simulator_sdk_version": "27.3",
    "simulator_sdk_build": "24C60",
    "simulator_runtime_version": "27.3",
    "simulator_runtime_build": "24C64",
}
PINNED_REFERENCE_REVISIONS = {
    "ref/SideStore": "cd260851ae99bf1fc946b123db24e89c8cd21dc6",
    "ref/SideStore/Dependencies/SideSign": "752d1ef602aa792a432ffa1e71646dc1ecf7363c",
    "ref/SideStore/Dependencies/minimuxer": "12be70dc2627307a16bfd2dc7a009080d5bec909",
}
TARGETS = (
    "ByStore",
    "ByStoreBackupHelper",
    "ByStoreWidgets",
    "ByStoreIntegrationTests",
    "ByStoreAccessibilityUITests",
)
CONFIGURATIONS = ("Debug", "Release")
LOCAL_PACKAGES = (
    "Packages/ByStoreDomain/Package.swift",
    "Packages/ByStoreWorkflows/Package.swift",
    "Packages/ByStoreInfrastructure/Package.swift",
    "Packages/ByStoreWidgetShared/Package.swift",
)
BUILD_INPUT_ROOTS = (
    "Apps",
    "Extensions",
    "Packages",
    "Tests",
    "Configuration",
    "Dependencies",
    "scripts",
    "ByStore.xcodeproj",
    ".github",
)
ROOT_BUILD_INPUT_NAMES = {
    "Brewfile",
    "Cargo.lock",
    "Cargo.toml",
    "Gemfile",
    "Gemfile.lock",
    "Justfile",
    "Makefile",
    "Package.resolved",
    "Podfile",
    "Podfile.lock",
    ".ruby-version",
    ".tool-versions",
}
SKIP_DIRECTORY_NAMES = {".build", ".git", "DerivedData", "build", "ref"}
VERSION = r"[0-9]{1,6}(?:\.[0-9]{1,6}){0,6}"
APPLE_BUILD = r"[0-9]{1,3}[A-Z][0-9]{1,6}[a-z]?"
REVISION = r"[0-9a-f]{40}"
SETTING_PATTERNS = {
    "CONFIGURATION": r"Debug|Release",
    "EFFECTIVE_SWIFT_VERSION": VERSION,
    "SWIFT_VERSION": VERSION,
    "SWIFT_STRICT_CONCURRENCY": r"minimal|targeted|complete",
    "IPHONEOS_DEPLOYMENT_TARGET": VERSION,
    "SDK_VERSION": VERSION,
    "GENERATE_INFOPLIST_FILE": r"YES|NO",
}
REMOTE_PACKAGE = re.compile(r"\.package\s*\([^)]*?\b(?:url|id)\s*:")
REMOTE_XCODE_PACKAGE = re.compile(r"\bisa\s*=\s*XCRemoteSwiftPackageReference\s*;")
EXPECTED_TARGET_SETTINGS = {
    "EFFECTIVE_SWIFT_VERSION": "6",
    "SWIFT_VERSION": "6.0",
    "SWIFT_STRICT_CONCURRENCY": "complete",
    "IPHONEOS_DEPLOYMENT_TARGET": "15.0",
    "SDK_VERSION": "27.3",
}


def run(argv: list[str], cwd: Path = ROOT) -> tuple[int, str, str]:
    # These probes require tool lookup, the selected Apple developer directory and
    # standard user/scratch paths. They do not need credentials or build overrides.
    environment = {key: os.environ[key] for key in ("PATH", "HOME", "DEVELOPER_DIR", "TMPDIR")
                   if key in os.environ}
    environment.update(LC_ALL="C", GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", HOMEBREW_NO_AUTO_UPDATE="1")
    try:
        result = subprocess.run(
            argv,
            cwd=cwd,
            check=False,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=60,
            env=environment,
        )
    except subprocess.TimeoutExpired:
        return 124, "", ""
    except OSError:
        return 127, "", ""
    return result.returncode, result.stdout.strip(), result.stderr.strip()


def command_text(argv: list[str]) -> str | None:
    status, stdout, stderr = run(argv)
    if status != 0:
        return None
    return stdout or stderr or None


def matching(value: object, pattern: str) -> str | None:
    return value if isinstance(value, str) and re.fullmatch(pattern, value) else None


def version_capture(text: str, prefix: str, pattern: str = VERSION) -> str | None:
    match = re.search(prefix + f"({pattern})(?![a-zA-Z0-9._-])", text)
    return match.group(1) if match else None


def parse_sdk(sdk: str) -> dict[str, str | None]:
    output = command_text(["xcodebuild", "-version", "-sdk", sdk])
    if output is None:
        return {"version": None, "build": None}
    values: dict[str, str] = {}
    for line in output.splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            values[key.strip()] = value.strip()
    return {
        "version": matching(values.get("ProductVersion"), VERSION),
        "build": matching(values.get("ProductBuildVersion"), APPLE_BUILD),
    }


def parse_ios_runtime() -> dict[str, str | None]:
    """Find the available iOS runtime for the pinned version, independently of the SDK."""
    output = command_text(["xcrun", "simctl", "list", "-j", "runtimes"])
    try:
        decoded = json.loads(output or "{}")
    except ValueError:
        decoded = {}
    runtimes = decoded.get("runtimes") if isinstance(decoded, dict) else None
    if not isinstance(runtimes, list):
        return {"version": None, "build": None}
    matching_runtimes = [r for r in runtimes if isinstance(r, dict) and r.get("isAvailable") is True
                         and matching(r.get("identifier"), r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+")
                         and r.get("version") == PINNED_TOOLCHAIN["simulator_runtime_version"]]
    if len(matching_runtimes) != 1:
        return {"version": None, "build": None}
    runtime = matching_runtimes[0]
    return {"version": matching(runtime.get("version"), VERSION),
            "build": matching(runtime.get("buildversion"), APPLE_BUILD)}


def parse_toolchain() -> dict[str, Any]:
    xcode_output = command_text(["xcodebuild", "-version"]) or ""
    swift_status, swift_stdout, swift_stderr = run(["xcrun", "swift", "--version"])
    swift_output = "\n".join((swift_stdout, swift_stderr)) if swift_status == 0 else ""
    return {
        "macos": {
            "version": matching(command_text(["sw_vers", "-productVersion"]), VERSION),
            "build": matching(command_text(["sw_vers", "-buildVersion"]), APPLE_BUILD),
            "architecture": matching(command_text(["uname", "-m"]), r"arm64|x86_64"),
        },
        "xcode": {
            "version": version_capture(xcode_output, r"(?m)^Xcode "),
            "build": version_capture(xcode_output, r"(?m)^Build version ", APPLE_BUILD),
        },
        "swift": {
            "driver": version_capture(swift_output, r"swift-driver version: "),
            "version": version_capture(swift_output, r"Apple Swift version "),
            "swiftlang_version": version_capture(swift_output, r"swiftlang-"),
            "clang_build": version_capture(swift_output, r"clang-"),
        },
        "iphoneos_sdk": parse_sdk("iphoneos"),
        "iphonesimulator_sdk": parse_sdk("iphonesimulator"),
        "ios_simulator_runtime": parse_ios_runtime(),
    }


def parse_build_settings(target: str, configuration: str) -> dict[str, str]:
    status, stdout, _ = run(
        [
            "xcodebuild",
            "-project",
            "ByStore.xcodeproj",
            "-target",
            target,
            "-configuration",
            configuration,
            "-disableAutomaticPackageResolution",
            "-onlyUsePackageVersionsFromResolvedFile",
            "-skipPackageUpdates",
            "-showBuildSettings",
        ]
    )
    if status != 0:
        return {"_error": f"xcodebuild exited {status}"}
    settings: dict[str, str] = {}
    for line in stdout.splitlines():
        match = re.match(r"\s*([A-Z0-9_]+) = (.*)$", line)
        if not match:
            continue
        key, value = match.groups()
        if key in SETTING_PATTERNS:
            observed = matching(value, SETTING_PATTERNS[key])
            if observed is not None:
                settings[key] = observed
        elif key == "INFOPLIST_FILE" and matching(value, r"(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.plist"):
            path = ROOT / value
            if path.resolve().is_relative_to(ROOT) and path.is_file():
                settings[key] = value
    return settings


def git_paths(*options: str, root: Path = ROOT) -> list[str]:
    status, stdout, _ = run(["git", "ls-files", "-z", *options], cwd=root)
    if status != 0:
        raise InventoryError("Git build input inventory failed")
    return sorted(set(stdout.split("\0")) - {""})


class InventoryError(ValueError):
    """The selected inputs could not be enumerated."""


def remote_dependencies(root: Path, files: list[str], project_text: str) -> tuple[int, list[str]]:
    manifests = [path for path in files if re.fullmatch(r"Package(?:@swift-[0-9.]+)?\.swift", Path(path).name)
                 and Path(path).parts[0] != "ref" and (root / path).is_file()]
    remote_manifests = [path for path in manifests if REMOTE_PACKAGE.search((root / path).read_text(errors="replace"))]
    return len(REMOTE_XCODE_PACKAGE.findall(project_text)), remote_manifests


def project_package_paths() -> list[str] | None:
    encoded = command_text(["plutil", "-convert", "json", "-o", "-", "ByStore.xcodeproj/project.pbxproj"])
    try:
        project = json.loads(encoded or "")
        objects = project["objects"]
        package_ids = objects[project["rootObject"]].get("packageReferences", [])
        packages = [objects[identifier] for identifier in package_ids]
        if all(package["isa"] == "XCLocalSwiftPackageReference" for package in packages):
            paths = [package["relativePath"] for package in packages]
            return paths if all(isinstance(path, str) for path in paths) else None
    except (ValueError, KeyError, TypeError, AttributeError):
        return None
    return None


def local_package_paths_are_admitted(root: Path, paths: list[str] | None) -> bool:
    expected = {str(Path(manifest).parent) for manifest in LOCAL_PACKAGES}
    return paths is not None and len(paths) == len(expected) and set(paths) == expected and all(
        (root / path).resolve() == root / path and (root / path / "Package.swift").is_file() for path in paths
    )


def package_lockfiles() -> list[str]:
    found: list[str] = []
    for directory, subdirectories, filenames in os.walk(ROOT):
        subdirectories[:] = [name for name in subdirectories if name not in SKIP_DIRECTORY_NAMES]
        relative_directory = Path(directory).relative_to(ROOT)
        if "ref" in relative_directory.parts:
            subdirectories.clear()
            continue
        if "Package.resolved" in filenames:
            found.append((relative_directory / "Package.resolved").as_posix())
    return sorted(found)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def build_input_hashes(files: list[str], lockfiles: list[str]) -> list[dict[str, str]]:
    selected = {"ByStore.xcodeproj/project.pbxproj"}
    selected.add("scripts/tools.py")
    selected.update(LOCAL_PACKAGES)
    selected.update(lockfiles)
    for filename in files:
        path = Path(filename)
        if path.parts and path.parts[0] in BUILD_INPUT_ROOTS:
            selected.add(filename)
        elif len(path.parts) == 1 and (
            path.name in ROOT_BUILD_INPUT_NAMES
            or path.suffix in {".xcconfig", ".plist", ".entitlements", ".xctestplan"}
        ):
            selected.add(filename)
    return [
        {"path": filename, "sha256": sha256(ROOT / filename)}
        for filename in sorted(selected)
        if (ROOT / filename).is_file()
    ]


def observe_host_tool(command: str, version_args: tuple[str, ...]) -> dict[str, str | None]:
    executable = shutil.which(command)
    if not executable:
        return {"status": "NOT_INSTALLED", "version": None}
    output = command_text([executable, *version_args]) or ""
    # Unselected tool paths and raw version banners have no pin authority.
    version = version_capture(output, rf"(?im)^(?:This is )?{re.escape(command)}(?: version)? ")
    return {"status": "OBSERVED_UNSELECTED", "version": version}


def selected_toolchain_commands() -> dict[str, bool]:
    commands = ("swift", "swiftc", "clang", "actool", "ibtool", "ld", "libtool")
    available = {name: bool(command_text(["xcrun", "--find", name])) for name in commands}
    available.update({name: shutil.which(name) is not None for name in ("xcodebuild", "codesign", "plutil")})
    return available


def collect_inventory() -> dict[str, Any]:
    files = git_paths("--cached", "--others", "--exclude-standard")
    lockfiles = package_lockfiles()
    project_text = (ROOT / "ByStore.xcodeproj/project.pbxproj").read_text(errors="replace")
    remote_project_references, remote_manifest_inputs = remote_dependencies(ROOT, files, project_text)
    admitted_local_packages = local_package_paths_are_admitted(ROOT, project_package_paths())
    foundation_reference_is_sdk_relative = bool(
        re.search(
            r"name = Foundation\.framework; path = System/Library/Frameworks/Foundation\.framework; sourceTree = SDKROOT;",
            project_text,
        )
    )
    has_versioned_sdk_path = bool(re.search(r"iPhoneOS\d+\.\d+\.sdk", project_text))
    local_package_references = len(re.findall(r"isa = XCLocalSwiftPackageReference;", project_text))
    custom_build_phases = len(re.findall(r"isa = PBXShellScriptBuildPhase;", project_text))
    custom_build_rules = len(re.findall(r"isa = PBXBuildRule;", project_text))
    asset_catalogs = sorted(
        filename
        for filename in files
        if ".xcassets/" in filename or filename.endswith(".xcassets")
    )
    binary_candidates = sorted(
        filename
        for filename in files
        if Path(filename).suffix.lower() in {".a", ".dylib", ".ipa", ".xcframework", ".zip"}
        or ".framework/" in filename
        or ".xcframework/" in filename
    )
    package_names = [Path(path).parent.name for path in LOCAL_PACKAGES if (ROOT / path).is_file()]
    all_tracked_files = git_paths()
    tracked_lockfiles = sorted(path for path in all_tracked_files if Path(path).name == "Package.resolved")

    admission_error = None
    if remote_project_references or remote_manifest_inputs:
        admission_error = "unapproved remote Swift package declaration"
    elif not admitted_local_packages:
        admission_error = "local Swift package path substitution"
    settings = {
        target: {
            configuration: {"_error": admission_error} if admission_error
            else parse_build_settings(target, configuration)
            for configuration in CONFIGURATIONS
        }
        for target in TARGETS
    }

    reference_revisions: dict[str, dict[str, str | None]] = {}
    for path, expected in PINNED_REFERENCE_REVISIONS.items():
        status, revision, _ = run(["git", "-C", path, "rev-parse", "HEAD"])
        reference_revisions[path] = {
            "expected": expected,
            "observed": matching(revision, REVISION) if status == 0 else None,
        }

    try:
        root_revision = matching(command_text(["git", "rev-parse", "HEAD"]), REVISION)
        worktree_status, worktree_text, _ = run(["git", "status", "--porcelain", "--untracked-files=normal"])
        dirty = bool(worktree_text) if worktree_status == 0 else None
    except Exception:
        root_revision = None
        dirty = None

    toolchain = parse_toolchain()
    runtime = toolchain["ios_simulator_runtime"]
    simulator_runtimes = [f'iOS {runtime["version"]} ({runtime["build"]})'] if all(runtime.values()) else []

    host_tools = {
        "ldid": observe_host_tool("ldid", ("-V",)),
        "cbindgen": observe_host_tool("cbindgen", ("--version",)),
        "SwiftLint": observe_host_tool("swiftlint", ("version",)),
        "xcbeautify": observe_host_tool("xcbeautify", ("--version",)),
        "cargo": observe_host_tool("cargo", ("--version",)),
        "rustc": observe_host_tool("rustc", ("--version",)),
        "cmake": observe_host_tool("cmake", ("--version",)),
        "Ruby": observe_host_tool("ruby", ("--version",)),
        "Bundler": observe_host_tool("bundle", ("--version",)),
        "Fastlane": observe_host_tool("fastlane", ("--version",)),
        "Homebrew": observe_host_tool("brew", ("--version",)),
        "make": observe_host_tool("make", ("--version",)),
        "zip": observe_host_tool("zip", ("-v",)),
        "Python": observe_host_tool("python3", ("--version",)),
    }

    generated_info_plists = sorted(
        target
        for target in TARGETS
        if settings[target].get("Debug", {}).get("GENERATE_INFOPLIST_FILE") == "YES"
    )
    checked_in_info_plists = sorted(
        filename for filename in files if Path(filename).name == "Info.plist"
    )
    input_hashes = build_input_hashes(files, lockfiles)
    input_hash_snapshot = "\n".join(
        f"{item['path']}\t{item['sha256']}" for item in input_hashes
    ).encode("utf-8")

    return {
        "schema": "bystore-build-input-inventory/v1",
        "repository": {"revision": root_revision, "worktree_dirty": dirty},
        "toolchain_pin": PINNED_TOOLCHAIN,
        "observed_toolchain": toolchain,
        "selected_toolchain_commands": selected_toolchain_commands(),
        "effective_target_settings": settings,
        "project": {
            "project_file": "ByStore.xcodeproj/project.pbxproj",
            "targets": list(TARGETS),
            "configurations": list(CONFIGURATIONS),
            "local_swift_package_reference_count": local_package_references,
            "remote_swift_package_reference_count": remote_project_references,
            "remote_package_manifest_inputs": remote_manifest_inputs,
            "swift_packages": package_names,
            "selected_local_package_paths_verified": admitted_local_packages,
            "package_resolved_files": lockfiles,
            "tracked_package_resolved_files": tracked_lockfiles,
            "remote_swift_packages_authorized": False,
            "foundation_reference_is_sdk_relative": foundation_reference_is_sdk_relative,
            "has_versioned_sdk_path": has_versioned_sdk_path,
        },
        "generated_inputs": {
            "generated_info_plist_targets": generated_info_plists,
            "checked_in_info_plists": checked_in_info_plists,
            "custom_shell_build_phase_count": custom_build_phases,
            "custom_build_rule_count": custom_build_rules,
            "asset_catalogs": asset_catalogs,
            "tracked_binary_or_archive_candidates": binary_candidates,
            "selected_generated_native_inputs": [],
            "release_delivery_rule": "Build tools are build-only; inventory tool code only if a shipped component requires it. Generated headers and runtime objects require exact generator/source/configuration receipts and component notices before inclusion.",
        },
        "input_hashes": input_hashes,
        "input_hash_snapshot_sha256": hashlib.sha256(input_hash_snapshot).hexdigest(),
        "reference_only": {
            "revisions": reference_revisions,
            "host_tool_observations_not_selected_for_byStore": host_tools,
            "status": "Reference recipes and package locks are not byStore build dependencies.",
        },
        "simulator_runtimes": simulator_runtimes,
        "limitations": [
            "No byStore archive or release binary was inspected; runtime closure and source-to-binary correspondence are not established.",
            "No byStore CI runner image is selected; the pin records tool versions, not a hermetic build environment.",
            "The simulator test plan cannot execute without an installed compatible runtime.",
        ],
    }


def evaluate_checks(inventory: dict[str, Any]) -> list[dict[str, str]]:
    checks: list[dict[str, str]] = []

    def add(identifier: str, passed: bool, observed: str, expected: str) -> None:
        checks.append(
            {
                "id": identifier,
                "status": "PASS" if passed else "FAIL",
                "observed": observed,
                "expected": expected,
            }
        )

    toolchain = inventory["observed_toolchain"]
    pin = inventory["toolchain_pin"]
    observed_values = {
        "macos_version": toolchain["macos"]["version"],
        "macos_build": toolchain["macos"]["build"],
        "host_architecture": toolchain["macos"]["architecture"],
        "xcode_version": toolchain["xcode"]["version"],
        "xcode_build": toolchain["xcode"]["build"],
        "swift_driver": toolchain["swift"]["driver"],
        "swift_version": toolchain["swift"]["version"],
        "swiftlang_version": toolchain["swift"]["swiftlang_version"],
        "clang_build": toolchain["swift"]["clang_build"],
        "ios_sdk_version": toolchain["iphoneos_sdk"]["version"],
        "ios_sdk_build": toolchain["iphoneos_sdk"]["build"],
        "simulator_sdk_version": toolchain["iphonesimulator_sdk"]["version"],
        "simulator_sdk_build": toolchain["iphonesimulator_sdk"]["build"],
        "simulator_runtime_version": toolchain["ios_simulator_runtime"]["version"],
        "simulator_runtime_build": toolchain["ios_simulator_runtime"]["build"],
    }
    for name, expected in pin.items():
        observed = observed_values.get(name)
        add(f"toolchain.{name}", observed == expected, str(observed), expected)

    target_settings = inventory["effective_target_settings"]
    for target in TARGETS:
        for configuration in CONFIGURATIONS:
            values = target_settings[target][configuration]
            for key, expected in EXPECTED_TARGET_SETTINGS.items():
                observed = values.get(key)
                add(
                    f"settings.{target}.{configuration}.{key}",
                    observed == expected,
                    str(observed),
                    expected,
                )
            add(
                f"settings.{target}.{configuration}.showBuildSettings",
                "_error" not in values,
                values.get("_error", "all selected settings observed"),
                "successful xcodebuild -showBuildSettings",
            )

    project = inventory["project"]
    remote_count = project["remote_swift_package_reference_count"] + len(project["remote_package_manifest_inputs"])
    add("dependencies.noUnpinnedRemotePackages", remote_count == 0, str(remote_count),
        "0 remote Swift packages under the current dependency policy")
    add("dependencies.fourLocalPackages",
        project["swift_packages"] == [Path(path).parent.name for path in LOCAL_PACKAGES]
        and project["selected_local_package_paths_verified"],
        str(project["swift_packages"]), "four approved project-local Swift package paths")

    generated = inventory["generated_inputs"]
    project = inventory["project"]
    add("project.foundationUsesSelectedSDK", project["foundation_reference_is_sdk_relative"] and not project["has_versioned_sdk_path"], str(project["foundation_reference_is_sdk_relative"]), "SDKROOT-relative Foundation; no versioned SDK path")
    add("generated.noCustomBuildPhases", generated["custom_shell_build_phase_count"] == 0, str(generated["custom_shell_build_phase_count"]), "0; generators must be explicit and pinned before use")
    add("generated.noCustomBuildRules", generated["custom_build_rule_count"] == 0, str(generated["custom_build_rule_count"]), "0; generated inputs are not currently produced by project build rules")

    for path, values in inventory["reference_only"]["revisions"].items():
        add(f"referenceRevision.{path}", values["observed"] == values["expected"], str(values["observed"]), values["expected"])
    return checks


def main() -> int:
    parser = argparse.ArgumentParser(description="Inventory and verify byStore's selected build inputs.")
    parser.add_argument("--check", action="store_true", help="compare observed tools, target settings, and source pins with the recorded values")
    parser.add_argument("--json", action="store_true", help="emit the complete inventory as JSON")
    arguments = parser.parse_args()

    try:
        inventory = collect_inventory()
    except (OSError, InventoryError):
        print(json.dumps({"error": "build input inventory unavailable"}), file=sys.stderr)
        return 1
    checks = evaluate_checks(inventory) if arguments.check else []
    inventory["checks"] = checks
    if arguments.json or arguments.check:
        print(json.dumps(inventory, indent=2, sort_keys=True))
    else:
        print("byStore build-input inventory")
        print(f"Repository revision: {inventory['repository']['revision']}")
        print(f"Pinned Xcode: {PINNED_TOOLCHAIN['xcode_version']} ({PINNED_TOOLCHAIN['xcode_build']})")
        print(f"Local Swift packages: {', '.join(inventory['project']['swift_packages'])}")
        print(f"Input files hashed: {len(inventory['input_hashes'])}")
        print(f"Simulator runtimes: {len(inventory['simulator_runtimes'])}")
        print("Use --json for the full inventory or --check to validate pins.")
    return 1 if any(check["status"] == "FAIL" for check in checks) else 0


if __name__ == "__main__":
    sys.exit(main())
