"""Build and describe byStore's unsigned iOS products for local use or scoped QA.

Use a new --output directory under an owned, private scratch parent outside the
checkout. --dry-run reports the plan and exact input digest without building.
A QA plan additionally consumes a bounded external approval and its independently
provided SHA-256. The approval JSON keys are schema (bystore-qa-build-approval/v1),
cell (G01–G14), revision, inputs_sha256, configuration, products (the exact selected
target names in plan order), expires_at (UTC Unix seconds), team, namespace,
signer_certificate_sha256 and bundle_identifiers (selected target name to exact
authorized identifier). Approval metadata stays with its owner.

The products keep their checked-in development identifiers. The handoff remains
unsigned. An authorized external signer must apply and verify the approved namespace,
profiles and claims against the actual signed bytes. This recipe creates no release,
signing, distribution, or physical-device qualification.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

import tools
from verify_ipa import (
    IDENTIFIER, MAX_SECONDS, Product, Rejected, bounded_file, canonical_digest, is_digest,
    json_object, observe_product, open_regular, parse_version, protected_path, require,
    safe_parts, signing, version_string,
)

ROOT = Path(__file__).resolve().parent.parent
PROJECT = "ByStore.xcodeproj"
LOCAL_PREFIX = "com.example.bystore.local"
IOS_FLOOR = "15.0.0"
BUILD_TIMEOUT = 1800

# The widget belongs to the app. The helper is an independent product.
BUNDLES = {
    "ByStore": ("Payload/ByStore.app", LOCAL_PREFIX),
    "ByStoreWidgets": ("Payload/ByStore.app/PlugIns/ByStoreWidgets.appex", f"{LOCAL_PREFIX}.widgets"),
    "ByStoreBackupHelper": ("Payload/ByStoreBackupHelper.app", f"{LOCAL_PREFIX}.helper"),
}
SCHEMES = {"ByStore": "ByStoreLocal", "ByStoreBackupHelper": "ByStoreBackupHelper"}
SELECTIONS = {
    "app": ("ByStore", "ByStoreWidgets"),
    "helper": ("ByStoreBackupHelper",),
    "app-and-helper": ("ByStore", "ByStoreWidgets", "ByStoreBackupHelper"),
}
NOTICES = {
    "LICENSE": "LICENSE",
    "THIRD_PARTY_NOTICES.md": "THIRD_PARTY_NOTICES.md",
    "LICENSE.txt": "Packages/ByStoreInfrastructure/Vendor/OpenSSL/LICENSE.txt",
}
RECIPE_INPUTS = {
    *NOTICES.values(), "scripts/build-release-candidate.sh", "scripts/build_release_candidate.py",
    "scripts/tools.py", "scripts/verify_ipa.py",
}
BUILD_FLAGS = (
    "ARCHS=arm64", "ENABLE_DEBUG_DYLIB=NO", "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
    "CODE_SIGN_STYLE=Manual", "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO", "CODE_SIGN_IDENTITY=",
    "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE=", "PROVISIONING_PROFILE_SPECIFIER=",
)


def encoded(value) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def write_json(path: Path, value) -> None:
    with path.open("xb") as stream:
        stream.write(encoded(value))


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Rejected("invalid_arguments")


def arguments(argv):
    parser = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                    allow_abbrev=False)
    parser.add_argument("--mode", required=True, choices=("unsigned", "qa"))
    parser.add_argument("--configuration", required=True, choices=tools.CONFIGURATIONS)
    parser.add_argument("--products", required=True, choices=SELECTIONS)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--expect-inputs", metavar="SHA256")
    parser.add_argument("--qa-approval", type=Path)
    parser.add_argument("--qa-approval-sha256")
    return parser.parse_args(argv)


def validate_output(path: Path) -> None:
    parent = path.parent
    require(path.is_absolute() and parent.resolve(strict=True) == parent
            and not path.is_relative_to(ROOT) and not path.is_relative_to(Path("/dev")),
            "unsafe_output_path")
    info = parent.stat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o022,
            "private_output_parent_required")
    require(not path.exists() and not path.is_symlink(), "output_exists")


def read_approval(args, targets: tuple[str, ...]) -> tuple[dict, str] | None:
    if args.mode == "unsigned":
        require(args.qa_approval is None and args.qa_approval_sha256 is None, "unexpected_qa_approval")
        return None
    require(args.qa_approval is not None and is_digest(args.qa_approval_sha256), "qa_approval_required")
    file = args.qa_approval
    require(file.is_absolute() and file.resolve(strict=True) == file
            and not file.is_relative_to(ROOT), "external_qa_approval_required")
    data = bounded_file(file, 16 * 1024)
    digest = hashlib.sha256(data).hexdigest()
    require(digest == args.qa_approval_sha256, "qa_approval_digest_mismatch")
    value = json_object(data, "invalid_qa_approval")
    require(set(value) == {"schema", "cell", "revision", "inputs_sha256", "configuration", "products",
                           "expires_at", "team", "namespace", "signer_certificate_sha256", "bundle_identifiers"}
            and value["schema"] == "bystore-qa-build-approval/v1", "invalid_qa_approval")
    cell, team, namespace = value["cell"], value["team"], value["namespace"]
    require(isinstance(cell, str) and re.fullmatch(r"G(?:0[1-9]|1[0-4])", cell)
            and isinstance(team, str) and re.fullmatch(r"[A-Z0-9]{10}", team)
            and isinstance(namespace, str) and len(namespace) <= 200 and IDENTIFIER.fullmatch(namespace)
            and namespace not in {LOCAL_PREFIX, "com.example"} and not namespace.startswith(LOCAL_PREFIX + ".")
            and is_digest(value["signer_certificate_sha256"])
            and is_digest(value["inputs_sha256"]) and isinstance(value["revision"], str)
            and re.fullmatch(r"[0-9a-f]{40}", value["revision"]), "invalid_qa_approval")
    require(value["configuration"] == args.configuration and value["products"] == list(targets),
            "qa_scope_mismatch")
    identifiers = value["bundle_identifiers"]
    require(isinstance(identifiers, dict) and set(identifiers) == set(targets)
            and all(isinstance(item, str) and len(item) <= 255 and IDENTIFIER.fullmatch(item)
                    and (item == namespace or item.startswith(namespace + ".")) for item in identifiers.values())
            and len(set(identifiers.values())) == len(targets), "qa_namespace_mismatch")
    if "ByStoreWidgets" in identifiers:
        require(identifiers["ByStoreWidgets"].startswith(identifiers["ByStore"] + "."), "qa_namespace_mismatch")
    check_expiry(value)
    return value, digest


def check_expiry(approval: dict) -> None:
    require(type(approval["expires_at"]) is int and approval["expires_at"] > time.time(), "qa_approval_expired")


def run(argv: list[str], env: dict, error: str, *, cwd: Path = ROOT,
        capture: bool = True, timeout: int = 120) -> bytes:
    output = subprocess.PIPE if capture else subprocess.DEVNULL
    with subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=output,
                          stderr=subprocess.DEVNULL, start_new_session=True) as process:
        try:
            stdout, _ = process.communicate(timeout=timeout)
        except (KeyboardInterrupt, subprocess.TimeoutExpired) as failure:
            # Stop the recipe's child process group before the private scratch directory is removed.
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.communicate(timeout=5)
            except ProcessLookupError:
                pass
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate()
            raise Rejected("build_interrupted" if isinstance(failure, KeyboardInterrupt) else "tool_timeout")
        require(process.returncode == 0, error)
    return stdout if capture else b""


def inventory(env: dict) -> tuple[dict, dict]:
    full = json.loads(run([sys.executable, "-B", "scripts/tools.py", "--check", "--json"], env,
                          "pinned_inventory_mismatch", timeout=240))
    require(full["schema"] == "bystore-build-input-inventory/v1"
            and full["toolchain_pin"] == tools.PINNED_TOOLCHAIN
            and all(check["status"] == "PASS" for check in full["checks"]), "pinned_inventory_mismatch")
    project = full["project"]
    require(not project["package_resolved_files"] and not project["tracked_package_resolved_files"]
            and not project["remote_swift_packages_authorized"], "dependency_lock_mismatch")
    repository = full["repository"]
    require(isinstance(repository["revision"], str) and re.fullmatch(r"[0-9a-f]{40}", repository["revision"])
            and type(repository["worktree_dirty"]) is bool, "source_revision_unavailable")

    # Use the existing inventory for every selected path. Bind the complete inventory
    # digest, and list the product inputs separately from unrelated development fixtures.
    local_packages = {Path(path).parts[1] for path in tools.LOCAL_PACKAGES}
    hashes = {}
    for entry in full["input_hashes"]:
        path = entry["path"]
        parts = safe_parts(path)
        local_source = (len(parts) >= 3 and parts[0] == "Packages" and parts[1] in local_packages
                        and parts[2] != "Tests")
        project_source = parts[0] in {"Apps", "Configuration", PROJECT, "Extensions"}
        # SwiftPM still resolves the test target directories, and Xcode reads the
        # shared test plans. Test resources and signing inputs are excluded.
        package_test_source = (len(parts) >= 4 and parts[0] == "Packages" and parts[1] in local_packages
                               and parts[2] == "Tests" and path.endswith(".swift"))
        test_plan = len(parts) == 3 and parts[:2] == ("Tests", "TestPlans") and path.endswith(".xctestplan")
        if local_source or project_source or package_test_source or test_plan or path in RECIPE_INPUTS:
            if not test_plan:
                protected_path(parts)
            require(not path.lower().endswith((".mobileprovision", ".provisionprofile", ".pk8")),
                    "protected_build_input")
            source = ROOT / path
            require(source.resolve(strict=True) == source and stat.S_ISREG(source.lstat().st_mode),
                    "unsafe_build_input")
            hashes[path] = entry["sha256"]
    for source in NOTICES.values():
        path = ROOT / source
        require(path.resolve(strict=True) == path and stat.S_ISREG(path.lstat().st_mode), "unsafe_build_input")
        hashes[source] = tools.sha256(path)
    require(RECIPE_INPUTS <= hashes.keys(), "missing_recipe_input")
    snapshot = {
        "revision": repository["revision"], "worktree_dirty": repository["worktree_dirty"],
        "toolchain": full["toolchain_pin"], "inventory_sha256": full["input_hash_snapshot_sha256"],
        "product_inputs": hashes, "swift_packages": project["swift_packages"], "lockfiles": [],
    }
    return snapshot, hashes


def stage_inputs(destination: Path, hashes: dict) -> None:
    for relative, expected in hashes.items():
        original = ROOT / relative
        require(original.resolve(strict=True) == original, "unsafe_build_input")
        copied = destination / relative
        copied.parent.mkdir(parents=True, exist_ok=True)
        with open_regular(original) as source, copied.open("xb") as target:
            shutil.copyfileobj(source, target, length=1024 * 1024)
        require(tools.sha256(copied) == expected, "build_inputs_changed")

    # Keep SwiftPM's declared test resource directory structure present for graph
    # evaluation. The product build does not process or carry the test files.
    for name in ("BSTIDN0002", "BSTIDN0009"):
        (destination / "Packages/ByStoreInfrastructure/Tests/Resources" / name).mkdir(parents=True, exist_ok=True)


def check_scheme(target: str, source: Path) -> None:
    path = source / PROJECT / "xcshareddata" / "xcschemes" / (SCHEMES[target] + ".xcscheme")
    scheme = ET.fromstring(bounded_file(path, 64 * 1024))
    references = scheme.findall("BuildAction/BuildActionEntries/BuildActionEntry/BuildableReference")
    require(not any(item.tag in {"PreActions", "PostActions", "ExecutionAction"} for item in scheme.iter())
            and len(references) == 1 and references[0].get("BlueprintName") == target
            and references[0].get("BuildableName") == Path(BUNDLES[target][0]).name
            and references[0].get("ReferencedContainer") == "container:" + PROJECT, "scheme_mismatch")


def command(target: str, configuration: str, scratch: Path) -> list[str]:
    return [
        "/usr/bin/xcodebuild", "-project", PROJECT, "-scheme", SCHEMES[target], "-configuration", configuration,
        "-sdk", "iphoneos", "-destination", "generic/platform=iOS", "-derivedDataPath", str(scratch / "DerivedData"),
        "-clonedSourcePackagesDirPath", str(scratch / "SourcePackages"), "-disableAutomaticPackageResolution",
        "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates", "-jobs", "4", *BUILD_FLAGS,
    ]


def prepare_unsigned_images(target: str, configuration: str, products: Path, env: dict) -> dict:
    """Keep host-specific runpaths and linker debug maps out of portable products."""
    known = str(products / "PackageFrameworks")
    targets = ("ByStore", "ByStoreWidgets") if target == "ByStore" else (target,)
    removed = 0
    for name in targets:
        image = products / Path(BUNDLES[name][0]).relative_to("Payload") / name
        require(image.resolve(strict=True) == image, "unsafe_recipe_product")
        with open_regular(image):
            pass
        metadata = run(["/usr/bin/xcrun", "otool", "-l", str(image)], env, "debug_runpaths_unavailable").decode()
        require(not re.search(r"(?m)^[ \t]*cmd LC_CODE_SIGNATURE[ \t]*$", metadata), "signature_mode_mismatch")
        paths = re.findall(r"(?m)^[ \t]*cmd LC_RPATH\n[ \t]*cmdsize [0-9]+\n"
                           r"[ \t]*path (.+) \(offset [0-9]+\)$", metadata)
        if configuration == "Debug" and known in paths:
            require(paths.count(known) == 1, "unexpected_link_path")
            run(["/usr/bin/xcrun", "install_name_tool", "-delete_rpath", known, str(image)],
                env, "debug_runpath_normalization_failed")
            removed += 1
        # Xcode's plain build retains linker debug map entries pointing into
        # DerivedData. Strip debugging symbols before reading or hashing the image.
        run(["/usr/bin/xcrun", "strip", "-S", str(image)], env, "debug_map_normalization_failed")
    return {"removed_debug_build_runpaths": removed, "prepared_unsigned_images": len(targets)}


def numeric_count(value) -> bool:
    return type(value) is int and value >= 0


def build(target: str, configuration: str, source: Path, scratch: Path, env: dict) -> tuple[Path, dict]:
    argv = command(target, configuration, scratch)
    # Check the effective settings for the selected scheme. Dependency SDK settings
    # are covered by the pinned inventory and the recursive artifact readback.
    settings = json.loads(run([*argv, "-showBuildSettings", "-json"], env, "build_settings_unavailable", cwd=source))
    selected = [entry["buildSettings"] for entry in settings if entry.get("target") == target]
    expected = {
        "CONFIGURATION": configuration, "PLATFORM_NAME": "iphoneos", "IPHONEOS_DEPLOYMENT_TARGET": "15.0",
        "SDK_VERSION": tools.PINNED_TOOLCHAIN["ios_sdk_version"],
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLES[target][1], "ARCHS": "arm64", "ENABLE_DEBUG_DYLIB": "NO",
        "CODE_SIGNING_ALLOWED": "NO", "CODE_SIGNING_REQUIRED": "NO", "DEVELOPMENT_TEAM": "",
        "PROVISIONING_PROFILE": "", "PROVISIONING_PROFILE_SPECIFIER": "",
    }
    require(len(selected) == 1 and all(selected[0].get(k, "") == v for k, v in expected.items()),
            "effective_build_settings_mismatch")
    result = scratch / f"{target}.xcresult"
    run([*argv, "-resultBundlePath", str(result), "build"], env, "unsigned_build_failed", cwd=source, capture=False,
        timeout=BUILD_TIMEOUT)
    summary = json.loads(run(["/usr/bin/xcrun", "xcresulttool", "get", "build-results", "--path", str(result)],
                             env, "build_result_unavailable"))
    require(summary["status"] == "succeeded" and type(summary["errorCount"]) is int and summary["errorCount"] == 0
            and numeric_count(summary["warningCount"]), "unsigned_build_failed")
    products = scratch / "DerivedData" / "Build" / "Products" / f"{configuration}-iphoneos"
    prepared = prepare_unsigned_images(target, configuration, products, env)
    return products / Path(BUNDLES[target][0]).name, {
        "status": "succeeded", "errors": 0, "warnings": summary["warningCount"], "settings": expected,
        **prepared,
    }


def observe(target: str, candidate: Path, stage: Path, hashes: dict) -> dict:
    root = Path(BUNDLES[target][0]).name
    product = Product(stage, root, time.monotonic() + MAX_SECONDS)
    artifact = product.read_directory(candidate)
    code, bundles = observe_product(product, "ios", (15, 0, 0))
    targets = ("ByStore", "ByStoreWidgets") if target == "ByStore" else (target,)
    require({path: record["identifier"] for path, record in bundles.items()}
            == dict(BUNDLES[key] for key in targets), "recipe_bundle_mismatch")
    require(set(code) == {path + "/" + row["executable"] for path, row in bundles.items()}, "unexpected_recipe_code")
    require(all(bundles[BUNDLES[name][0]]["minimum_os"] == IOS_FLOOR
                and bundles[BUNDLES[name][0]]["executable"] == name for name in targets),
            "recipe_product_floor_or_executable")
    sdk = version_string(parse_version(tools.PINNED_TOOLCHAIN["ios_sdk_version"], "invalid_recipe_sdk"))
    require(all(len(slices) == 1 and slices[0]["architecture"] == "arm64"
                and slices[0]["minimum_os"] == IOS_FLOOR and slices[0]["sdk"] == sdk
                for slices in code.values()), "recipe_slice_mismatch")
    signing(product, "unsigned", code, bundles, {})
    notices = {f"Payload/{root}/{name}": hashes[source] for name, source in NOTICES.items()} if target == "ByStore" else {}
    for name, digest in notices.items():
        require(name in product.files and product.files[name].sha256 == digest, "required_notice_mismatch")
    if target == "ByStore":
        for resource in ("Assets.car", "byStore-grayscale-1024.png"):
            require(f"Payload/{root}/{resource}" in product.files, "required_asset_missing")
    return {
        "root": root, "artifact_sha256": artifact, "bundles": bundles, "code": code,
        "files": {p: f.sha256 for p, f in product.files.items()}, "notices": notices,
        "linkage_sha256": canonical_digest(code),
    }


def describe(directory: Path, observation: dict, inputs: dict, inputs_digest: str) -> None:
    artifact = observation["artifact_sha256"]
    receipts = {
        "sources": {"revision": inputs["revision"], "inputs_sha256": inputs_digest},
        "linkage": {"linkage_sha256": observation["linkage_sha256"], "code": observation["code"]},
        "notices": {"resources": observation["notices"]},
    }
    bindings = {}
    for key, items in receipts.items():
        filename = f"{key}.json"
        data = encoded({"artifact_sha256": artifact, **items})
        (directory / filename).write_bytes(data)
        bindings[key] = {"file": filename, "sha256": hashlib.sha256(data).hexdigest()}
    manifest = {key: observation[key] for key in ("root", "artifact_sha256", "bundles", "files")}
    write_json(directory / "manifest.json", {
        **manifest, "version": 1, "mode": "unsigned", "platform": "ios", "maximum_minimum_os": IOS_FLOOR,
        "signatures": {}, "receipts": bindings,
    })


def execute(args) -> dict:
    require("XCODE_XCCONFIG_FILE" not in os.environ, "external_build_override")
    validate_output(args.output)
    require(args.expect_inputs is None or is_digest(args.expect_inputs), "invalid_input_digest")
    targets = SELECTIONS[args.products]
    approval = read_approval(args, targets)
    roots = [target for target in targets if target in SCHEMES]
    for target in roots:
        check_scheme(target, ROOT)
    with tempfile.TemporaryDirectory(prefix=".bystore-build-", dir=args.output.parent) as temp:
        scratch = Path(temp)
        for name in ("tmp", "home"):
            (scratch / name).mkdir()
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "TZ": "UTC", "HOME": str(scratch / "home"),
            "TMPDIR": str(scratch / "tmp"), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_OPTIONAL_LOCKS": "0", "PYTHONDONTWRITEBYTECODE": "1",
        }
        if selected := os.environ.get("DEVELOPER_DIR"):
            env["DEVELOPER_DIR"] = selected
        inputs, hashes = inventory(env)
        digest = canonical_digest(inputs)
        require(args.expect_inputs is None or args.expect_inputs == digest, "input_digest_mismatch")
        qa = None
        if approval:
            receipt, approved_digest = approval
            require(receipt["revision"] == inputs["revision"] and receipt["inputs_sha256"] == digest,
                    "qa_inputs_mismatch")
            check_expiry(receipt)
            qa = {"cell": receipt["cell"], "approval_sha256": approved_digest}
        record = {
            "schema": "bystore-presign-build/v1", "mode": args.mode, "configuration": args.configuration,
            "platform": "ios", "targets": list(targets), "inputs_sha256": digest, "revision": inputs["revision"],
            "worktree_dirty": inputs["worktree_dirty"], "qa_authorization": qa,
            "external_signing": "required", "physical_device": "not_run", "distribution": "not_authorized",
            "commands": [command(target, args.configuration, Path("<scratch>")) +
                         ["-resultBundlePath", f"<scratch>/{target}.xcresult", "build"] for target in roots],
        }
        if args.dry_run:
            return {**record, "status": "planned"}

        source = scratch / "Sources"
        stage_inputs(source, hashes)
        prepared = scratch / "prepared"
        prepared.mkdir()
        outputs = {}
        for target in roots:
            if approval:
                check_expiry(approval[0])
            check_scheme(target, source)
            binary, build_result = build(target, args.configuration, source, scratch, env)
            directory = prepared / target
            directory.mkdir()
            stage = scratch / f"{target}-inspection"
            observation = observe(target, binary, stage, hashes)
            (stage / "Payload" / observation["root"]).rename(directory / observation["root"])
            describe(directory, observation, inputs, digest)
            outputs[target] = {
                "bundle": f"{target}/{observation['root']}", "manifest": f"{target}/manifest.json",
                "artifact_sha256": observation["artifact_sha256"], "linkage_sha256": observation["linkage_sha256"],
                "bundles": observation["bundles"], "build": build_result,
            }

        current, _ = inventory(env)
        require(canonical_digest(current) == digest, "build_inputs_changed")
        if approval:
            check_expiry(approval[0])
        record.update(status="unsigned_inputs_ready", outputs=outputs)
        # Exclusive destination creation avoids replacing another build. Consumers
        # only admit a directory with the final record and matching artifact digests.
        args.output.mkdir(mode=0o700)
        for directory in prepared.iterdir():
            directory.rename(args.output / directory.name)
        write_json(args.output / "inputs.json", inputs)
        write_json(args.output / "build-record.json", record)
        return record


def main(argv=None) -> int:
    try:
        record = execute(arguments(argv))
    except Rejected as error:
        print(encoded({"status": "rejected", "code": error.code}).decode(), end="")
        return 1
    except (OSError, ValueError, KeyError, TypeError, ET.ParseError, KeyboardInterrupt) as error:
        code = "build_interrupted" if isinstance(error, KeyboardInterrupt) else "build_input_unavailable"
        print(encoded({"status": "rejected", "code": code}).decode(), end="")
        return 1
    print(encoded(record).decode(), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
