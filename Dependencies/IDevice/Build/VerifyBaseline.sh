#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Select once, then use the same validated interpreter for every subprocess.
PYTHON="$("${BYSTORE_PYTHON-python3}" -B "$SCRIPT_DIR/IDevicePython.py" resolve)" || {
    printf 'IDevice requires a compatible BYSTORE_PYTHON or python3 on PATH.\n' >&2
    exit 1
}
export BYSTORE_PYTHON="$PYTHON" PYTHONDONTWRITEBYTECODE=1
IDVICE_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
REPOSITORY_ROOT="$(cd -- "$IDVICE_ROOT/../.." && pwd)"
OUTPUT_ROOT="${IDevice_OUTPUT_ROOT:-$REPOSITORY_ROOT/build/bst-dev-0032}"

"$PYTHON" - "$SCRIPT_DIR/SourcePatchManifest.json" "$IDVICE_ROOT" "$REPOSITORY_ROOT" "$OUTPUT_ROOT" "$SCRIPT_DIR/BaselineABIProbe.c" <<'PY'
import collections
import hashlib
import json
import os
import pathlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile

manifest_path, staged_root, repository_root, output_root, probe_path = map(pathlib.Path, sys.argv[1:])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
upstream = manifest["upstream"]
baseline = manifest["baseline"]
# Verify the native projection against the canonical Apple toolchain authority.
pins = runpy.run_path(str(repository_root / "scripts/tools.py"))["PINNED_TOOLCHAIN"]
for native_key, pin_key in {"xcodeVersion": "xcode_version", "xcodeBuild": "xcode_build", "iosSDK": "ios_sdk_version", "iosSimulatorSDK": "simulator_sdk_version"}.items():
    if baseline["toolchain"][native_key] != pins[pin_key]:
        raise SystemExit("IDevice artifact verification FAILED: native baseline differs from canonical Apple toolchain")
expected_lock = upstream["cargoLockSHA256"]
expected_source = upstream["revision"]
expected_archive = upstream["sourceArchiveSHA256"]
output_root.mkdir(parents=True, exist_ok=True)
output_root = output_root.resolve()

def fail(message):
    raise SystemExit(f"IDevice artifact verification FAILED: {message}")

def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()

def source_tree_sha256(root):
    entries = []
    generated = {"ffi/idevice.h", "cpp/include/idevice.h"}
    for path in sorted(root.rglob("*"), key=lambda item: item.relative_to(root).as_posix()):
        relative_path = path.relative_to(root)
        relative = relative_path.as_posix()
        if relative_path.parts[0] in {"Build", "target"} or relative == ".gitignore" or relative in generated:
            continue
        if path.is_symlink():
            entries.append([relative, "symlink", os.readlink(path)])
        elif path.is_file():
            entries.append([relative, "file", digest(path)])
    encoded = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()

def run(args, *, check=True, cwd=None, umask=-1):
    try:
        result = subprocess.run(args, cwd=cwd, capture_output=True, text=True, errors="replace", umask=umask)
    except OSError as error:
        fail(f"{args[0]} could not start (filesystem error {error.errno})")
    if check and result.returncode:
        fail(f"{args[0]} exited {result.returncode}")
    return result

def source_entries(root):
    entries = {}
    for path in root.rglob("*"):
        rel = path.relative_to(root)
        if rel.parts[0] in ("Build", "target") or rel.parts == (".gitignore",) or rel.as_posix() in ("ffi/idevice.h", "cpp/include/idevice.h"):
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
    fail(f"pinned source archive command exited {archive_result.returncode}")
archive_sha = hashlib.sha256(archive_result.stdout).hexdigest()
if archive_sha != expected_archive:
    fail(f"pinned Git archive digest mismatch: {archive_sha}")
with tempfile.TemporaryDirectory(prefix="bst-dev-0002-source-check-") as temp:
    extracted = pathlib.Path(temp) / "upstream"
    extracted.mkdir()
    extract_source_archive = runpy.run_path(str(manifest_path.parent / "IDevicePython.py"))["extract_source_archive"]
    # macOS applies the umask when creating symbolic links. Reconstruct the
    # pinned projection's modes inside the private temporary directory.
    caller_umask = os.umask(0o022)
    try:
        extract_source_archive(__import__("io").BytesIO(archive_result.stdout), extracted)
    finally:
        os.umask(caller_umask)
    for patch in manifest.get("sourcePatches", []):
        patch_path = repository_root / patch["path"]
        if patch.get("baseRevision") != expected_source:
            fail(f"source patch base revision mismatch: {patch['id']}")
        patch_text = patch_path.read_text(encoding="utf-8")
        actual_paths = []
        for line in patch_text.splitlines():
            if not line.startswith("diff --git "):
                continue
            parts = line.split()
            if len(parts) != 4 or not parts[2].startswith("a/") or not parts[3].startswith("b/"):
                fail(f"malformed source patch path header: {patch['id']}")
            if parts[2][2:] != parts[3][2:]:
                fail(f"source patch changes path identity: {patch['id']}")
            actual_paths.append(parts[2][2:])
        expected_paths = patch.get("changedPaths")
        if not isinstance(expected_paths, list) or sorted(actual_paths) != sorted(expected_paths) or len(actual_paths) != len(set(actual_paths)):
            fail(f"source patch changedPaths differ from manifest: {patch['id']}")
        if digest(patch_path) != patch["sha256"]:
            fail(f"source patch digest mismatch: {patch['path']}")
        # patch rewrites files under the caller's umask. Use the same source
        # mode convention as the pinned checkout inside this private tree.
        result = run(["patch", "--batch", "--forward", "-p1", "-i", str(patch_path)],
                     cwd=extracted, check=False, umask=0o022)
        if result.returncode:
            fail(f"patch {patch['id']} exited {result.returncode}")
        actual_tree_sha = source_tree_sha256(extracted)
        if actual_tree_sha != patch.get("resultTreeSHA256"):
            fail(f"patched source tree digest mismatch for {patch['id']}: {actual_tree_sha}")
    if source_entries(extracted) != source_entries(staged_root):
        fail("staged source differs from exact pin plus verified source patches outside Build/ and the documented .gitignore staging adjustment")
    expected_source_tree_sha = manifest["sourcePatches"][-1]["resultTreeSHA256"]
    if source_tree_sha256(staged_root) != expected_source_tree_sha:
        fail("staged source tree digest differs from the exact reviewed patch output")

lock_path = staged_root / "Cargo.lock"
if digest(lock_path) != expected_lock:
    fail("staged Cargo.lock differs from the reviewed lock digest")
if manifest["redistribution"]["approved"]:
    fail("local IDevice artifacts must not approve redistribution")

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
        "sourcePatches": [{"id": p["id"], "path": p["path"], "sha256": p["sha256"]} for p in manifest["sourcePatches"]],
        "cargoLockSHA256": expected_lock,
        "targetTriple": rust_target,
        "targetName": target_name,
        "architecture": "arm64",
        "platformSDK": sdk_name,
        "clangTargetTriple": clang_target,
        "minimumDeploymentTarget": "15.0",
        "linkage": "static archive",
        "crateType": "staticlib",
        "compiledSourceTreeSHA256": expected_source_tree_sha,
        "compiledSourceDirectoryRelativePath": f"{target_name}/source",
        "cargoManifestRelativePath": f"{target_name}/source/ffi/Cargo.toml",
        "cargoTargetDirectoryRelativePath": f"{target_name}/cargo",
        "cargoTargetDirectoryCleanedBeforeBuild": True,
        "cargoBuildInvocation": [
            "cargo", "build", "--locked", "--offline", "--manifest-path",
            f"{target_name}/source/ffi/Cargo.toml", "--package", "idevice-ffi",
            "--release", "--target", rust_target, "--no-default-features", "--features",
            ",".join(baseline["features"]["common"] + baseline["features"]["iosDeviceAdditional" if target_name == "ios-device" else "iosSimulatorAdditional"]),
        ],
    }
    for key, expected in required_receipt.items():
        if receipt.get(key) != expected:
            fail(f"{target_name} receipt {key} differs from the required value")
    compiled_source = output_root / receipt["compiledSourceDirectoryRelativePath"]
    cargo_manifest = output_root / receipt["cargoManifestRelativePath"]
    cargo_target = output_root / receipt["cargoTargetDirectoryRelativePath"]
    dependency_info = output_root / receipt.get("cargoDependencyInfoRelativePath", "")
    for path, name in (
        (compiled_source, "compiled source"),
        (cargo_manifest, "Cargo manifest"),
        (cargo_target, "Cargo target"),
        (dependency_info, "Cargo dependency info"),
    ):
        try:
            path.resolve().relative_to(output_root)
        except ValueError:
            fail(f"{target_name} {name} path escapes the verified output root")
        if not path.exists():
            fail(f"{target_name} is missing {name}")
    if source_tree_sha256(compiled_source) != expected_source_tree_sha:
        fail(f"{target_name} compiled source tree has changed since the archive was built")
    if source_entries(compiled_source) != source_entries(staged_root):
        fail(f"{target_name} compiled source differs from the verified staged source")
    if not dependency_info.name.startswith("idevice-") or dependency_info.suffix != ".d":
        fail(f"{target_name} Cargo dependency info is not for the idevice crate")
    if digest(dependency_info) != receipt.get("cargoDependencyInfoSHA256"):
        fail(f"{target_name} Cargo dependency info digest differs from its receipt")
    dependency_text = dependency_info.read_text(encoding="utf-8")
    if "idevice/src/services/lockdown.rs" not in dependency_text:
        fail(f"{target_name} Cargo dependency info does not include Lockdown source")
    if not (compiled_source / "idevice/src/services/lockdown.rs").is_file():
        fail(f"{target_name} compiled Lockdown source is absent from its source directory")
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
    if receipt.get("redistribution") != "not approved; controlled local qualification input only":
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
        fail(f"{target_name} archive is not arm64")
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
                fail(f"{target_name} contains a non-arm64 Mach-O archive member")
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
        "compiledSourceTreeSHA256": receipt["compiledSourceTreeSHA256"],
        "cargoDependencyInfoSHA256": receipt["cargoDependencyInfoSHA256"],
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
        "redistribution": "not approved; controlled local qualification input only",
    }
    (artifact_dir / "Verification.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"{target_name}: PASS; arm64 archive SHA256 {report['archiveSHA256']}; {len(rows)} members; {len(symbols)} exported symbols; minOS histogram {dict(histogram)}")

print("Repaired IDevice source, provenance, deployment metadata, symbols, selected features, and standalone C ABI probes: PASS.")
PY
