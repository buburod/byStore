#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
IDVICE_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
REPOSITORY_ROOT="$(cd -- "$IDVICE_ROOT/../.." && pwd)"
OUTPUT_ROOT="${IDevice_OUTPUT_ROOT:-$REPOSITORY_ROOT/build/bst-dev-0002}"

python3 - "$SCRIPT_DIR/SourcePatchManifest.json" "$IDVICE_ROOT" "$REPOSITORY_ROOT" "$OUTPUT_ROOT" "$SCRIPT_DIR/BaselineABIProbe.c" <<'PY'
import collections
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

manifest_path, staged_root, repository_root, output_root, probe_path = map(pathlib.Path, sys.argv[1:])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
upstream = manifest["upstream"]
baseline = manifest["baseline"]
expected_lock = upstream["cargoLockSHA256"]
expected_source = upstream["revision"]
expected_archive = upstream["sourceArchiveSHA256"]
output_root.mkdir(parents=True, exist_ok=True)
output_root = output_root.resolve()

def fail(message):
    raise SystemExit(f"BST-DEV-0002 verification FAILED: {message}")

def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()

def run(args, *, check=True, cwd=None):
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    if check and result.returncode:
        fail(f"command failed ({result.returncode}): {' '.join(map(str, args))}\n{result.stderr[-1600:]}")
    return result

def source_entries(root):
    entries = {}
    for path in root.rglob("*"):
        rel = path.relative_to(root)
        if rel.parts[0] == "Build" or rel.parts == (".gitignore",):
            continue
        if path.is_symlink():
            entries[rel.as_posix()] = ("symlink", os.readlink(path), path.lstat().st_mode & 0o777)
        elif path.is_file():
            entries[rel.as_posix()] = ("file", digest(path), path.stat().st_mode & 0o777)
        elif not path.is_dir():
            fail(f"unsupported source entry type: {rel}")
    return entries

reference = repository_root / "ref/sources/idevice"
head = run(["git", "-C", str(reference), "rev-parse", "HEAD"]).stdout.strip()
if head != expected_source:
    fail(f"reference checkout revision {head} differs from pinned {expected_source}")
archive_result = subprocess.run(
    ["git", "-C", str(reference), "archive", "--format=tar", expected_source],
    capture_output=True,
)
if archive_result.returncode:
    fail(f"unable to export pinned source: {archive_result.stderr.decode(errors='replace')[-1000:]}")
archive_sha = hashlib.sha256(archive_result.stdout).hexdigest()
if archive_sha != expected_archive:
    fail(f"pinned Git archive digest mismatch: {archive_sha}")
with tempfile.TemporaryDirectory(prefix="bst-dev-0002-source-check-") as temp:
    extracted = pathlib.Path(temp) / "upstream"
    extracted.mkdir()
    with tarfile.open(fileobj=__import__("io").BytesIO(archive_result.stdout), mode="r:") as tar:
        tar.extractall(extracted)
    if source_entries(extracted) != source_entries(staged_root):
        fail("staged source differs from exact pin outside Build/ and the documented .gitignore staging adjustment")

lock_path = staged_root / "Cargo.lock"
if digest(lock_path) != expected_lock:
    fail("staged Cargo.lock differs from the reviewed lock digest")
if manifest["sourcePatches"]:
    fail("baseline source patch manifest contains a source-code modification")
if manifest["redistribution"]["approved"]:
    fail("local baseline manifest must not approve redistribution")

expected_common = baseline["features"]["common"]
for target_name, rust_target, clang_target, sdk_name, platform_name, sdk_platform in (
    ("ios-device", "aarch64-apple-ios", "arm64-apple-ios15.0", "iphoneos", "IOS", "ios"),
    ("ios-simulator-arm64", "aarch64-apple-ios-sim", "arm64-apple-ios15.0-simulator", "iphonesimulator", "IOSSIMULATOR", "ios-simulator"),
):
    artifact_dir = output_root / "artifacts" / target_name
    archive = artifact_dir / "libidevice_ffi.a"
    header = artifact_dir / "idevice.h"
    receipt_path = artifact_dir / "BuildReceipt.json"
    closure_path = artifact_dir / "dependency-closure.txt"
    runtime_closure_path = artifact_dir / "runtime-dependency-closure.txt"
    build_closure_path = artifact_dir / "build-dependency-closure.txt"
    feature_path = artifact_dir / "feature-closure.txt"
    native_path = artifact_dir / "native-static-libs.txt"
    for path in (archive, header, receipt_path, closure_path, runtime_closure_path, build_closure_path, feature_path, native_path):
        if not path.is_file() or path.stat().st_size == 0:
            fail(f"{target_name} is missing required build output: {path.name}")

    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    required_receipt = {
        "sourceRevision": expected_source,
        "sourceArchiveSHA256": expected_archive,
        "cargoLockSHA256": expected_lock,
        "targetTriple": rust_target,
        "targetName": target_name,
        "architecture": "arm64",
        "platformSDK": sdk_name,
        "clangTargetTriple": clang_target,
        "minimumDeploymentTarget": "15.0",
        "linkage": "static archive",
        "crateType": "staticlib",
    }
    for key, expected in required_receipt.items():
        if receipt.get(key) != expected:
            fail(f"{target_name} receipt {key} mismatch: {receipt.get(key)!r} != {expected!r}")
    toolchain = baseline["toolchain"]
    if not receipt.get("rustc", "").startswith(f"rustc {toolchain['rustc']} "):
        fail(f"{target_name} rustc version differs from the pinned toolchain")
    if not receipt.get("cargo", "").startswith(f"cargo {toolchain['cargo']} "):
        fail(f"{target_name} Cargo version differs from the pinned toolchain")
    if f"Xcode {toolchain['xcodeVersion']}" not in receipt.get("xcodebuild", "") or toolchain["xcodeBuild"] not in receipt.get("xcodebuild", ""):
        fail(f"{target_name} Xcode version differs from the pinned toolchain")
    expected_sdk_version = toolchain["iosSDK"] if sdk_name == "iphoneos" else toolchain["iosSimulatorSDK"]
    if receipt.get("platformSDKVersion") != expected_sdk_version:
        fail(f"{target_name} SDK version differs from the pinned SDK")
    sdk_path = pathlib.Path(receipt.get("platformSDKPath", ""))
    if not sdk_path.is_dir():
        fail(f"{target_name} SDK path recorded in receipt is unavailable")
    features = expected_common + baseline["features"]["iosDeviceAdditional" if target_name == "ios-device" else "iosSimulatorAdditional"]
    if receipt.get("features") != features:
        fail(f"{target_name} feature set differs from the reviewed Cargo feature selection")
    feature_key = "iosDeviceDisabled" if target_name == "ios-device" else "iosSimulatorDisabled"
    if receipt.get("disabledFeatures") != baseline["features"][feature_key] or receipt.get("noDefaultFeatures") is not True:
        fail(f"{target_name} receipt does not prove the reviewed disabled/default feature selection")
    if any(feature in features for feature in ("openssl", "ring", "rustcrypto")) or "aws-lc" not in features:
        fail(f"{target_name} TLS/crypto feature selection is incompatible with the reviewed baseline")
    if receipt.get("redistribution") != "not approved; controlled local baseline only":
        fail(f"{target_name} receipt must keep redistribution unapproved")
    if receipt.get("reproducibility") != manifest.get("reproducibility"):
        fail(f"{target_name} Rust source-path remapping differs from the reviewed reproducibility recipe")
    artifact_info = receipt.get("artifact", {})
    header_info = receipt.get("generatedHeader", {})
    if artifact_info.get("sha256") != digest(archive) or artifact_info.get("bytes") != archive.stat().st_size:
        fail(f"{target_name} archive hash or size differs from its receipt")
    if header_info.get("sha256") != digest(header) or header_info.get("bytes") != header.stat().st_size:
        fail(f"{target_name} generated header hash or size differs from its receipt")
    for key, path in (
        ("featureClosure", feature_path),
        ("dependencyClosure", closure_path),
        ("runtimeDependencyClosure", runtime_closure_path),
        ("buildDependencyClosure", build_closure_path),
        ("nativeStaticLibraries", native_path),
    ):
        info = receipt.get(key, {})
        if info.get("sha256") != digest(path):
            fail(f"{target_name} {key} digest differs from its receipt")
    closure_text = closure_path.read_text(encoding="utf-8")
    runtime_closure_text = runtime_closure_path.read_text(encoding="utf-8")
    build_closure_text = build_closure_path.read_text(encoding="utf-8")
    feature_text = feature_path.read_text(encoding="utf-8")
    if not re.search(r"(?m)^.*\baws-lc-(?:rs|sys) v", closure_text):
        fail(f"{target_name} dependency closure does not contain the selected AWS-LC implementation")
    if not re.search(r"(?m)^.*\brustls v", closure_text):
        fail(f"{target_name} dependency closure does not show the pinned rustls/AWS-LC path")
    if re.search(r"(?m)^.*\b(?:ring|openssl|rustcrypto)(?:-[a-z0-9]+)? v", closure_text):
        fail(f"{target_name} dependency closure contains an unselected TLS/crypto implementation")
    if any(f'feature "{name}"' in feature_text for name in ("openssl", "ring", "rustcrypto")):
        fail(f"{target_name} feature closure contains an unselected TLS/crypto feature")
    cbindgen_version = toolchain["cbindgenCargoCrate"]
    if not re.search(rf"(?m)^.*\bcbindgen v{re.escape(cbindgen_version)}(?:\s|$)", build_closure_text):
        fail(f"{target_name} build-only dependency closure is missing locked cbindgen {cbindgen_version}")
    if re.search(r"(?m)^.*\bcbindgen v", runtime_closure_text):
        fail(f"{target_name} classifies build-only cbindgen as a runtime dependency")

    def package_versions(text):
        return set(re.findall(r"\b([A-Za-z0-9_-]+ v[0-9][A-Za-z0-9.+_-]*)", text))
    runtime_packages = package_versions(runtime_closure_text)
    build_packages = package_versions(build_closure_text)
    if not runtime_packages or not build_packages:
        fail(f"{target_name} runtime or build-only dependency closure is empty")
    build_only_packages = sorted(build_packages - runtime_packages)

    lipo = run(["lipo", "-info", str(archive)]).stdout.strip()
    if not re.search(r"architecture: arm64$|are: arm64$", lipo):
        fail(f"{target_name} archive is not arm64: {lipo}")
    member_names = run(["ar", "-t", str(archive)]).stdout.splitlines()
    member_names = [name for name in member_names if name and not name.startswith("__.SYMDEF")]
    if not member_names or len(member_names) != len(set(member_names)):
        fail(f"{target_name} archive is empty or has duplicate member names")
    with tempfile.TemporaryDirectory(prefix=f"bst-dev-0002-{target_name}-members-") as temp:
        member_root = pathlib.Path(temp)
        run(["ar", "-x", str(archive)], cwd=member_root)
        member_files = [member_root / name for name in member_names]
        if any(not path.is_file() for path in member_files):
            fail(f"{target_name} archive member extraction was incomplete")
        file_result = run(["file", *map(str, member_files)]).stdout.splitlines()
        expected_platform = "IOS" if target_name == "ios-device" else "IOSSIMULATOR"
        histogram = collections.Counter()
        rows = []
        for line in file_result:
            path_text, sep, description = line.partition(": ")
            if not sep or "Mach-O 64-bit object arm64" not in description:
                fail(f"{target_name} contains a non-arm64 Mach-O archive member: {line[:300]}")
        for path in member_files:
            metadata = run(["xcrun", "vtool", "-show-build", str(path)]).stdout
            if "cmd LC_VERSION_MIN_IPHONEOS" in metadata:
                platform = "IOS"
                version_match = re.search(r"\bversion\s+([0-9]+(?:\.[0-9]+)*)", metadata)
            else:
                platform_match = re.search(r"\bplatform\s+(IOS|IOSSIMULATOR)\b", metadata)
                version_match = re.search(r"\bminos\s+([0-9]+(?:\.[0-9]+)*)", metadata)
                if not platform_match:
                    fail(f"{target_name} member has no recognized Apple platform metadata: {path.name}")
                platform = platform_match.group(1)
            if not version_match:
                fail(f"{target_name} member has no readable deployment minimum: {path.name}")
            minimum = version_match.group(1)
            try:
                if tuple(map(int, minimum.split("."))) > (15, 0):
                    fail(f"{target_name} member exceeds iOS 15 deployment floor: {path.name} minOS {minimum}")
            except ValueError:
                fail(f"{target_name} member has malformed minOS {minimum}: {path.name}")
            if platform != expected_platform:
                fail(f"{target_name} member platform mismatch: {path.name} is {platform}")
            sdk_match = re.search(r"\bsdk\s+([^\s]+)", metadata)
            sdk_value = sdk_match.group(1) if sdk_match else "not-present"
            histogram[(platform, minimum, sdk_value)] += 1
            rows.append((path.name, "arm64", platform, minimum, sdk_value, digest(path)))

    nm_text = run(["xcrun", "nm", "-gU", str(archive)]).stdout
    symbols = []
    for line in nm_text.splitlines():
        parts = line.rsplit(None, 2)
        if len(parts) == 3 and len(parts[1]) == 1 and parts[1].isalpha():
            symbols.append((parts[1], parts[2]))
    symbols = sorted(set(symbols))
    if ("T", "_idevice_error_free") not in symbols:
        fail(f"{target_name} archive is missing the C ABI probe symbol idevice_error_free")
    (artifact_dir / "PublicSymbols.txt").write_text(
        "".join(f"{kind} {symbol}\n" for kind, symbol in symbols), encoding="utf-8"
    )
    (artifact_dir / "MemberMetadata.tsv").write_text(
        "member\tarchitecture\tplatform\tminimumOS\tsdk\tsha256\n"
        + "".join("\t".join(row) + "\n" for row in sorted(rows)),
        encoding="utf-8",
    )

    probe_object = artifact_dir / "BaselineABIProbe.o"
    linked_probe = artifact_dir / "BaselineABIProbe-linked.o"
    clang = run([
        "xcrun", "clang", "-target", clang_target, "-isysroot", str(sdk_path),
        "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(artifact_dir),
        "-c", str(probe_path), "-o", str(probe_object),
    ])
    undefined_symbols = run(["xcrun", "nm", "-u", str(probe_object)]).stdout
    if "_idevice_error_free" not in undefined_symbols:
        fail(f"{target_name} C probe did not retain the expected link reference")
    run([
        "xcrun", "ld", "-r", "-arch", "arm64", "-platform_version", sdk_platform,
        "15.0", expected_sdk_version, "-o", str(linked_probe), str(probe_object), str(archive),
    ])
    linked_build = run(["xcrun", "vtool", "-show-build", str(linked_probe)]).stdout
    if expected_platform == "IOS" and "platform IOS" not in linked_build:
        fail(f"{target_name} linked ABI probe has the wrong platform")
    if expected_platform == "IOSSIMULATOR" and "platform IOSSIMULATOR" not in linked_build:
        fail(f"{target_name} linked ABI probe has the wrong platform")
    linked_symbols = run(["xcrun", "nm", "-gU", str(linked_probe)]).stdout
    if not re.search(r"\bT _idevice_error_free$", linked_symbols, re.MULTILINE):
        fail(f"{target_name} ABI link did not resolve idevice_error_free from the archive")

    report = {
        "target": target_name,
        "archiveSHA256": digest(archive),
        "archiveArchitecture": "arm64",
        "archiveMemberCount": len(rows),
        "memberMetadata": [
            {"platform": platform, "minimumOS": minimum, "sdk": sdk, "count": count}
            for (platform, minimum, sdk), count in sorted(histogram.items())
        ],
        "exportedSymbolCount": len(symbols),
        "exportedSymbolInventorySHA256": digest(artifact_dir / "PublicSymbols.txt"),
        "generatedHeaderSHA256": digest(header),
        "cABIProbe": "compiled and relocatably linked; idevice_error_free resolved; not executed",
        "featureClosureSHA256": digest(feature_path),
        "dependencyClosureSHA256": digest(closure_path),
        "runtimePackageVersionCount": len(runtime_packages),
        "buildDependencyPackageVersionCount": len(build_packages),
        "buildOnlyPackageVersions": build_only_packages,
        "redistribution": "not approved; controlled local baseline only",
    }
    (artifact_dir / "Verification.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"{target_name}: PASS; arm64 archive SHA256 {report['archiveSHA256']}; {len(rows)} members; {len(symbols)} exported symbols; minOS histogram {dict(histogram)}")

print("BST-DEV-0002 source, provenance, deployment metadata, symbols, selected features, and standalone C ABI probes: PASS.")
PY
