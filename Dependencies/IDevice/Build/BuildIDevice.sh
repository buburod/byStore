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
MANIFEST="${IDevice_SOURCE_PATCH_MANIFEST:-$SCRIPT_DIR/SourcePatchManifest.json}"
CARGO_MANIFEST="$IDVICE_ROOT/ffi/Cargo.toml"
EXPECTED_LOCK_SHA="3c1a7710f0cd02f9100e91b97c9f8abc6546f115f7f3255551c990628aea0e16"
EXPECTED_PLIST_FFI_LOCK_SHA="a8eb8e93279bfdf1f01ed5427c0d81dbab68ac330178fef1d364af4b31e0d13a"
EXPECTED_SOURCE_REVISION="3e55c8486b2057e40c1f74aaaa1155c82341cf76"
EXPECTED_SOURCE_ARCHIVE_SHA="c2bc0c7d442c53430f21ddda3605a437f03cc42155bcbcea0fc3ab69f752844e"
EXPECTED_RUSTC_PREFIX="rustc 1.89.0 "
EXPECTED_CARGO_PREFIX="cargo 1.89.0 "
IOS_MINIMUM="15.0"
OUTPUT_ROOT="${IDevice_OUTPUT_ROOT:-$REPOSITORY_ROOT/build/bst-dev-0032}"
mkdir -p "$OUTPUT_ROOT"
OUTPUT_ROOT="$(cd "$OUTPUT_ROOT" && pwd -P)"

fail() {
    printf 'IDevice build error: %s\n' "$*" >&2
    exit 1
}

# The native baseline projects the single canonical Apple toolchain pin.
local_pins="$("$PYTHON" - "$REPOSITORY_ROOT" "$MANIFEST" <<'PYTHON'
import json, pathlib, runpy, sys
root, manifest = map(pathlib.Path, sys.argv[1:])
pins = runpy.run_path(str(root / "scripts/tools.py"))["PINNED_TOOLCHAIN"]
native = json.loads(manifest.read_text())["baseline"]["toolchain"]
keys = {"xcodeVersion": "xcode_version", "xcodeBuild": "xcode_build", "iosSDK": "ios_sdk_version", "iosSimulatorSDK": "simulator_sdk_version"}
if any(native[key] != pins[value] for key, value in keys.items()):
    raise SystemExit("native baseline differs from canonical Apple toolchain")
print(*(pins[key] for key in ("xcode_version", "xcode_build", "ios_sdk_version", "ios_sdk_build", "simulator_sdk_version", "simulator_sdk_build")))
PYTHON
)" || fail "unable to resolve canonical toolchain pins"
read -r EXPECTED_XCODE_VERSION EXPECTED_XCODE_BUILD EXPECTED_IOS_SDK EXPECTED_IOS_BUILD EXPECTED_SIM_SDK EXPECTED_SIM_BUILD <<< "$local_pins"

[[ -f "$CARGO_MANIFEST" && -f "$IDVICE_ROOT/Cargo.lock" && -f "$MANIFEST" ]] || fail "staged IDevice manifests or provenance manifest are missing"
actual_lock_sha="$(shasum -a 256 "$IDVICE_ROOT/Cargo.lock" | awk '{print $1}')"
[[ "$actual_lock_sha" == "$EXPECTED_LOCK_SHA" ]] || fail "Cargo.lock SHA256 differs from the reviewed pin"
manifest_revision="$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["upstream"]["revision"])' "$MANIFEST")"
[[ "$manifest_revision" == "$EXPECTED_SOURCE_REVISION" ]] || fail "source revision in SourcePatchManifest.json is not the reviewed pin"
manifest_archive_sha="$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["upstream"]["sourceArchiveSHA256"])' "$MANIFEST")"
[[ "$manifest_archive_sha" == "$EXPECTED_SOURCE_ARCHIVE_SHA" ]] || fail "source archive digest in SourcePatchManifest.json is not the reviewed pin"
reference_source="$REPOSITORY_ROOT/ref/sources/idevice"
[[ "$(git -C "$reference_source" rev-parse HEAD 2>/dev/null)" == "$EXPECTED_SOURCE_REVISION" ]] || \
    fail "read-only IDevice reference checkout is not at the recorded revision"
source_check_root="$(mktemp -d "${TMPDIR:-/tmp}/bst-dev-0002-source.XXXXXX")"
trap 'rm -rf "$source_check_root"' EXIT
git -C "$reference_source" archive --format=tar "$EXPECTED_SOURCE_REVISION" > "$source_check_root/source.tar" || \
    fail "unable to export the pinned IDevice source for staging comparison"
observed_archive_sha="$(shasum -a 256 "$source_check_root/source.tar" | awk '{print $1}')"
[[ "$observed_archive_sha" == "$EXPECTED_SOURCE_ARCHIVE_SHA" ]] || \
    fail "pinned source archive differs from the staged provenance digest"
mkdir "$source_check_root/upstream"
"$PYTHON" -B "$SCRIPT_DIR/IDevicePython.py" extract "$source_check_root/source.tar" "$source_check_root/upstream"
"$PYTHON" - "$MANIFEST" "$REPOSITORY_ROOT" "$source_check_root/upstream" <<'PY'
import hashlib
import json
import os
import pathlib
import subprocess
import sys

manifest_path, repository_root, upstream_root = map(pathlib.Path, sys.argv[1:])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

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
            entries.append([relative, "file", hashlib.sha256(path.read_bytes()).hexdigest()])
    encoded = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()

for patch in manifest.get("sourcePatches", []):
    patch_path = repository_root / patch["path"]
    if patch.get("baseRevision") != manifest["upstream"]["revision"]:
        raise SystemExit(f"source patch base revision mismatch: {patch['id']}")
    patch_text = patch_path.read_text(encoding="utf-8")
    actual_paths = []
    for line in patch_text.splitlines():
        if not line.startswith("diff --git "):
            continue
        parts = line.split()
        if len(parts) != 4 or not parts[2].startswith("a/") or not parts[3].startswith("b/"):
            raise SystemExit(f"malformed source patch path header: {patch['id']}")
        if parts[2][2:] != parts[3][2:]:
            raise SystemExit(f"source patch changes path identity: {patch['id']}")
        actual_paths.append(parts[2][2:])
    expected_paths = patch.get("changedPaths")
    if not isinstance(expected_paths, list) or sorted(actual_paths) != sorted(expected_paths) or len(actual_paths) != len(set(actual_paths)):
        raise SystemExit(f"source patch changedPaths differ from manifest: {patch['id']}")
    actual = hashlib.sha256(patch_path.read_bytes()).hexdigest()
    if actual != patch["sha256"]:
        raise SystemExit(f"source patch digest mismatch: {patch['path']}")
    result = subprocess.run(
        ["patch", "--batch", "--forward", "-p1", "-i", str(patch_path)],
        cwd=upstream_root,
        capture_output=True,
        text=True,
    )
    if result.returncode:
        raise SystemExit(f"unable to apply {patch['id']} to pinned source:\n{result.stdout}{result.stderr}")
    actual_tree_sha = source_tree_sha256(upstream_root)
    if actual_tree_sha != patch.get("resultTreeSHA256"):
        raise SystemExit(f"patched source tree digest mismatch: {patch['id']}: {actual_tree_sha}")
PY
if ! diff -qr -x .gitignore -x Build -x target "$source_check_root/upstream" "$IDVICE_ROOT" > "$source_check_root/source-diff.txt"; then
    cat "$source_check_root/source-diff.txt" >&2
    fail "staged IDevice source differs from the pinned upstream archive outside documented staging-only paths"
fi
"$PYTHON" - "$MANIFEST" "$IDVICE_ROOT/ffi/Cargo.toml" "$IDVICE_ROOT/Cargo.lock" <<'PY'
import json
import sys
import tomllib

manifest_path, ffi_manifest_path, lock_path = sys.argv[1:]
manifest = json.load(open(manifest_path, encoding="utf-8"))
ffi = tomllib.load(open(ffi_manifest_path, "rb"))
lock = tomllib.load(open(lock_path, "rb"))
expected = manifest["baseline"]["features"]["common"]
declared = ffi["features"]["default"]
if set(expected) != set(declared) or len(expected) != len(declared):
    raise SystemExit("pinned FFI default feature list differs from SourcePatchManifest.json")
features = set(ffi["features"]) - {"default"}
device_selected = set(expected) | set(manifest["baseline"]["features"]["iosDeviceAdditional"])
simulator_selected = set(expected) | set(manifest["baseline"]["features"]["iosSimulatorAdditional"])
if not manifest["baseline"]["features"]["noDefaultFeatures"]:
    raise SystemExit("baseline must disable Cargo's implicit default feature expansion")
if set(manifest["baseline"]["features"]["iosDeviceDisabled"]) != features - device_selected:
    raise SystemExit("device disabled-feature inventory does not match ffi/Cargo.toml")
if set(manifest["baseline"]["features"]["iosSimulatorDisabled"]) != features - simulator_selected:
    raise SystemExit("Simulator disabled-feature inventory does not match ffi/Cargo.toml")
if ffi["package"]["version"] != manifest["baseline"]["crate"].split()[-1]:
    raise SystemExit("staged FFI crate version differs from SourcePatchManifest.json")
cbindgen = [p for p in lock["package"] if p["name"] == "cbindgen"]
if not any(p["version"] == manifest["baseline"]["toolchain"]["cbindgenCargoCrate"] for p in cbindgen):
    raise SystemExit("pinned cbindgen build dependency is absent from Cargo.lock")
if manifest["buildMetadata"]["probeCrate"] != "plist_ffi 0.1.6" or manifest["buildMetadata"]["probeCrateLockSHA256"] != "a8eb8e93279bfdf1f01ed5427c0d81dbab68ac330178fef1d364af4b31e0d13a":
    raise SystemExit("pinned plist_ffi metadata-probe inputs differ from SourcePatchManifest.json")
if not isinstance(manifest["sourcePatches"], list):
    raise SystemExit("source patch provenance must be an explicit list")
PY

rustc_observed="$(rustc --version 2>&1)" || fail "rustc is unavailable"
cargo_observed="$(cargo --version 2>&1)" || fail "cargo is unavailable"
[[ "$rustc_observed" == "$EXPECTED_RUSTC_PREFIX"* ]] || fail "expected Rust 1.89.0, found: $rustc_observed"
[[ "$cargo_observed" == "$EXPECTED_CARGO_PREFIX"* ]] || fail "expected Cargo 1.89.0, found: $cargo_observed"
xcode_observed="$(xcodebuild -version 2>&1)" || fail "xcodebuild is unavailable"
[[ "$xcode_observed" == "Xcode $EXPECTED_XCODE_VERSION"$'\n'"Build version $EXPECTED_XCODE_BUILD" ]] || fail "Xcode pin mismatch: $xcode_observed"

common_features="$("$PYTHON" - "$MANIFEST" <<'PY'
import json,sys
m=json.load(open(sys.argv[1],encoding="utf-8"))
print(",".join(m["baseline"]["features"]["common"]))
PY
)"
clang="$(xcrun --find clang 2>/dev/null)" || fail "Apple clang is unavailable"
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
    rustup target list --installed | grep -Fxq "$target" || fail "Rust target $target is not installed"
done

build_target() {
    local rust_target="$1"
    local target_name="$2"
    local sdk_name="$3"
    local clang_target="$4"
    local target_key="$5"
    local deployment_flag="$6"
    local feature_list="$7"
    local sdk_root sdk_version sdk_build expected_sdk expected_build cargo_root artifact_dir source_copy plist_ffi_manifest plist_ffi_lock
    local source_tree_sha dependency_info

    sdk_root="$(xcrun --sdk "$sdk_name" --show-sdk-path 2>/dev/null)" || fail "$sdk_name SDK is unavailable"
    sdk_version="$(xcrun --sdk "$sdk_name" --show-sdk-version 2>/dev/null)" || fail "$sdk_name SDK version is unavailable"
    sdk_build="$(xcrun --sdk "$sdk_name" --show-sdk-build-version 2>/dev/null)" || fail "$sdk_name SDK build is unavailable"
    if [[ "$sdk_name" == "iphoneos" ]]; then
        expected_sdk="$EXPECTED_IOS_SDK"; expected_build="$EXPECTED_IOS_BUILD"
    else
        expected_sdk="$EXPECTED_SIM_SDK"; expected_build="$EXPECTED_SIM_BUILD"
    fi
    [[ "$sdk_version" == "$expected_sdk" && "$sdk_build" == "$expected_build" ]] || fail "$sdk_name SDK must be $expected_sdk/$expected_build; found $sdk_version/$sdk_build"
    cargo_root="$OUTPUT_ROOT/$target_name/cargo"
    artifact_dir="$OUTPUT_ROOT/artifacts/$target_name"
    source_copy="$OUTPUT_ROOT/$target_name/source"
    # Each target starts with empty build state and artifact outputs so Cargo
    # fingerprints or archives from a prior invocation cannot be reused.
    rm -rf "$cargo_root" "$artifact_dir" "$source_copy"
    mkdir -p "$artifact_dir" "$source_copy"
    /usr/bin/rsync -a --exclude=/target/ --exclude=/Build/ --exclude=/.gitignore \
        "$IDVICE_ROOT/" "$source_copy/" || fail "unable to stage the verified source for Cargo"
    source_tree_sha="$("$PYTHON" - "$MANIFEST" "$source_copy" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

manifest_path, root_path = map(pathlib.Path, sys.argv[1:])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
entries = []
generated = {"ffi/idevice.h", "cpp/include/idevice.h"}
for path in sorted(root_path.rglob("*"), key=lambda item: item.relative_to(root_path).as_posix()):
    relative_path = path.relative_to(root_path)
    relative = relative_path.as_posix()
    if relative_path.parts[0] in {"Build", "target"} or relative == ".gitignore" or relative in generated:
        continue
    if path.is_symlink():
        entries.append([relative, "symlink", os.readlink(path)])
    elif path.is_file():
        entries.append([relative, "file", hashlib.sha256(path.read_bytes()).hexdigest()])
encoded = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
actual = hashlib.sha256(encoded).hexdigest()
patch = next(item for item in manifest["sourcePatches"] if item["id"] == "BST-DEV-0032")
if actual != patch.get("resultTreeSHA256"):
    raise SystemExit(f"compiled source tree differs from the reviewed patch output: {actual}")
print(actual)
PY
)" || fail "unable to hash the source passed to Cargo"
    dependency_info=""

    printf '\n=== IDevice %s target (%s), iOS %s ===\n' "$target_name" "$rust_target" "$IOS_MINIMUM"
    printf 'Rust: %s\nCargo: %s\nXcode: %s\nSDK: %s (%s)\nFeatures: %s\n' \
        "$rustc_observed" "$cargo_observed" "$xcode_observed" "$sdk_name $sdk_version" "$sdk_root" "$feature_list"

    (
        cd "$source_copy"
        export SDKROOT="$sdk_root"
        export IPHONEOS_DEPLOYMENT_TARGET="$IOS_MINIMUM"
        export CMAKE_OSX_SYSROOT="$sdk_root"
        export CMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MINIMUM"
        export CMAKE_OSX_ARCHITECTURES="arm64"
        export BINDGEN_EXTRA_CLANG_ARGS="--target=$clang_target -isysroot $sdk_root"
        mkdir -p "$cargo_root"
        source_root_real="$(cd "$source_copy" && pwd -P)"
        cargo_root_real="$(cd "$cargo_root" && pwd -P)"
        cargo_home_real="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd -P)"
        rustflags_sep=$'\x1f'
        unset RUSTFLAGS
        export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=${source_root_real}=IDeviceSource${rustflags_sep}--remap-path-prefix=${cargo_root_real}=IDeviceTarget${rustflags_sep}--remap-path-prefix=${cargo_home_real}/registry/src=RustRegistry${rustflags_sep}--remap-path-prefix=${cargo_home_real}/git/checkouts=RustGit"
        export CARGO_TARGET_DIR="$cargo_root"
        cc_name="CC_$target_key"
        cflags_name="CFLAGS_$target_key"
        export "$cc_name=$clang"
        export "$cflags_name=--target=$clang_target -isysroot $sdk_root $deployment_flag"
        # The pinned plist_ffi build script invokes cargo metadata from the workspace root.
        # Fetch every exact root-lock package explicitly so those metadata probes can run
        # offline; Cargo tree receipts below separate the selected linked closure.
        cargo fetch --locked --manifest-path "$source_copy/ffi/Cargo.toml" \
            2>&1 | tee "$artifact_dir/fetch.log"
        plist_ffi_manifest="$(find "${CARGO_HOME:-$HOME/.cargo}/registry/src" \
            -path '*/plist_ffi-0.1.6/Cargo.toml' -type f -print -quit)"
        [[ -n "$plist_ffi_manifest" ]] || fail "locked plist_ffi 0.1.6 registry source is unavailable after Cargo fetch"
        plist_ffi_lock="$(dirname "$plist_ffi_manifest")/Cargo.lock"
        [[ -s "$plist_ffi_lock" ]] || fail "the exact plist_ffi crate lockfile required by cbindgen metadata is missing"
        actual_plist_ffi_lock_sha="$(shasum -a 256 "$plist_ffi_lock" | awk '{print $1}')"
        [[ "$actual_plist_ffi_lock_sha" == "$EXPECTED_PLIST_FFI_LOCK_SHA" ]] || \
            fail "plist_ffi metadata probe Cargo.lock SHA256 differs from the reviewed pin"
        cargo fetch --locked --manifest-path "$plist_ffi_manifest" \
            2>&1 | tee "$artifact_dir/fetch-plist-ffi-metadata.log"
        CARGO_NET_OFFLINE=true cargo tree --locked --offline --target "$rust_target" \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi \
            --no-default-features --features "$feature_list" --edges normal,build,features \
            > "$artifact_dir/feature-closure.txt"
        CARGO_NET_OFFLINE=true cargo tree --locked --offline --target "$rust_target" \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi \
            --no-default-features --features "$feature_list" --edges normal,build \
            --format '{p}' | sort -u > "$artifact_dir/dependency-closure.txt"
        CARGO_NET_OFFLINE=true cargo tree --locked --offline --target "$rust_target" \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi \
            --no-default-features --features "$feature_list" --edges normal \
            --format '{p}' | sort -u > "$artifact_dir/runtime-dependency-closure.txt"
        CARGO_NET_OFFLINE=true cargo tree --locked --offline --target "$rust_target" \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi \
            --no-default-features --features "$feature_list" --edges build \
            --format '{p}' | sort -u > "$artifact_dir/build-dependency-closure.txt"
        CARGO_NET_OFFLINE=true CARGO_TARGET_DIR="$cargo_root" cargo build --locked --offline \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi --release \
            --target "$rust_target" --no-default-features --features "$feature_list" \
            2>&1 | tee "$artifact_dir/build.log"
        set +e
        CARGO_NET_OFFLINE=true CARGO_TARGET_DIR="$cargo_root" cargo rustc --locked --offline \
            --manifest-path "$source_copy/ffi/Cargo.toml" --package idevice-ffi --release \
            --target "$rust_target" --no-default-features --features "$feature_list" \
            -- --print=native-static-libs > "$artifact_dir/native-static-libs.txt" 2>&1
        native_status=$?
        set -e
        if [[ "$native_status" -ne 0 ]]; then
            printf 'native-static-libs inspection returned %s; see %s/native-static-libs.txt\n' \
                "$native_status" "$artifact_dir" >&2
        fi
        post_build_source_sha="$("$PYTHON" - "$MANIFEST" "$source_copy" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

manifest_path, root_path = map(pathlib.Path, sys.argv[1:])
entries = []
generated = {"ffi/idevice.h", "cpp/include/idevice.h"}
for path in sorted(root_path.rglob("*"), key=lambda item: item.relative_to(root_path).as_posix()):
    relative_path = path.relative_to(root_path)
    relative = relative_path.as_posix()
    if relative_path.parts[0] in {"Build", "target"} or relative == ".gitignore" or relative in generated:
        continue
    if path.is_symlink():
        entries.append([relative, "symlink", os.readlink(path)])
    elif path.is_file():
        entries.append([relative, "file", hashlib.sha256(path.read_bytes()).hexdigest()])
encoded = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
print(hashlib.sha256(encoded).hexdigest())
PY
)"
        [[ "$post_build_source_sha" == "$source_tree_sha" ]] || fail "Cargo modified source inputs during compilation"
        dependency_info="$(find "$cargo_root/$rust_target/release/deps" -maxdepth 1 -type f -name 'idevice-*.d' -print -quit)"
        [[ -n "$dependency_info" ]] || fail "Cargo dependency info does not record the compiled idevice source"
        grep -Fq "idevice/src/services/lockdown.rs" "$dependency_info" || \
            fail "Cargo dependency info does not prove Lockdown source compilation"
    )

    dependency_info="$(find "$cargo_root/$rust_target/release/deps" -maxdepth 1 -type f -name 'idevice-*.d' -print -quit)"
    [[ -n "$dependency_info" ]] || fail "Cargo dependency info does not record the compiled idevice source"
    grep -Fq "idevice/src/services/lockdown.rs" "$dependency_info" || \
        fail "Cargo dependency info does not prove Lockdown source compilation"

    local archive="$cargo_root/$rust_target/release/libidevice_ffi.a"
    local header="$source_copy/ffi/idevice.h"
    [[ -s "$archive" ]] || fail "expected target-specific static archive was not produced: $archive"
    [[ -s "$header" ]] || fail "cbindgen did not produce ffi/idevice.h"
    cp "$archive" "$artifact_dir/libidevice_ffi.a"
    cp "$header" "$artifact_dir/idevice.h"
    "$PYTHON" - "$MANIFEST" "$artifact_dir" "$rust_target" "$target_name" "$sdk_name" \
        "$sdk_version" "$sdk_root" "$clang_target" "$feature_list" "$rustc_observed" \
        "$cargo_observed" "$xcode_observed" "$actual_lock_sha" "$EXPECTED_SOURCE_ARCHIVE_SHA" \
        "$source_tree_sha" "$target_name/source" "$target_name/source/ffi/Cargo.toml" \
        "$target_name/cargo" "$target_name/cargo/$rust_target/release/deps/$(basename "$dependency_info")" \
        "$artifact_dir/feature-closure.txt" "$artifact_dir/dependency-closure.txt" \
        "$artifact_dir/runtime-dependency-closure.txt" "$artifact_dir/build-dependency-closure.txt" \
        "$artifact_dir/native-static-libs.txt" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

manifest_path, artifact_path, target, target_name, sdk_name, sdk_version, sdk_root, clang_target, features, rustc, cargo, xcode, lock_sha, source_archive_sha, source_tree_sha, source_directory_relative, cargo_manifest_relative, cargo_target_relative, dependency_info_relative, feature_closure_path, dependency_closure_path, runtime_closure_path, build_closure_path, native_static_libs_path = sys.argv[1:]
out = pathlib.Path(artifact_path)
def digest(path):
    h=hashlib.sha256()
    with open(path,"rb") as stream:
        for block in iter(lambda:stream.read(1024*1024),b""):
            h.update(block)
    return h.hexdigest()
archive=out/"libidevice_ffi.a"
header=out/"idevice.h"
output_root=out.parent.parent
dependency_info=output_root/dependency_info_relative
receipt={
    "component":"IDevice",
    "sourceRevision":json.load(open(manifest_path,encoding="utf-8"))["upstream"]["revision"],
    "sourceArchiveSHA256":source_archive_sha,
    "sourcePatches":[{"id":p["id"],"path":p["path"],"sha256":p["sha256"]} for p in json.load(open(manifest_path,encoding="utf-8"))["sourcePatches"]],
    "compiledSourceTreeSHA256":source_tree_sha,
    "compiledSourceDirectoryRelativePath":source_directory_relative,
    "cargoManifestRelativePath":cargo_manifest_relative,
    "cargoTargetDirectoryRelativePath":cargo_target_relative,
    "cargoDependencyInfoRelativePath":dependency_info_relative,
    "cargoDependencyInfoSHA256":digest(dependency_info),
    "cargoTargetDirectoryCleanedBeforeBuild":True,
    "cargoBuildInvocation":["cargo","build","--locked","--offline","--manifest-path",cargo_manifest_relative,"--package","idevice-ffi","--release","--target",target,"--no-default-features","--features",features],
    "cargoLockSHA256":lock_sha,
    "plistFFIMetadataLockSHA256":json.load(open(manifest_path,encoding="utf-8"))["buildMetadata"]["probeCrateLockSHA256"],
    "targetTriple":target,
    "targetName":target_name,
    "architecture":"arm64",
    "platformSDK":sdk_name,
    "platformSDKVersion":sdk_version,
    "platformSDKPath":sdk_root,
    "clangTargetTriple":clang_target,
    "minimumDeploymentTarget":"15.0",
    "features":features.split(","),
    "noDefaultFeatures":True,
    "disabledFeatures":json.load(open(manifest_path,encoding="utf-8"))["baseline"]["features"]["iosDeviceDisabled" if target_name == "ios-device" else "iosSimulatorDisabled"],
    "linkage":"static archive",
    "crateType":"staticlib",
    "rustc":rustc,
    "cargo":cargo,
    "xcodebuild":xcode,
    "reproducibility":json.load(open(manifest_path,encoding="utf-8"))["reproducibility"],
    "artifact":{"path":str(archive),"bytes":archive.stat().st_size,"sha256":digest(archive)},
    "generatedHeader":{"path":str(header),"bytes":header.stat().st_size,"sha256":digest(header)},
    "featureClosure":{"path":feature_closure_path,"sha256":digest(pathlib.Path(feature_closure_path))},
    "dependencyClosure":{"path":dependency_closure_path,"sha256":digest(pathlib.Path(dependency_closure_path))},
    "runtimeDependencyClosure":{"path":runtime_closure_path,"sha256":digest(pathlib.Path(runtime_closure_path))},
    "buildDependencyClosure":{"path":build_closure_path,"sha256":digest(pathlib.Path(build_closure_path))},
    "nativeStaticLibraries":{"path":native_static_libs_path,"sha256":digest(pathlib.Path(native_static_libs_path))},
    "redistribution":"not approved; controlled local qualification input only"
}
(out/"BuildReceipt.json").write_text(json.dumps(receipt,indent=2)+"\n",encoding="utf-8")
PY
    printf 'artifact_sha256=%s\n' "$(shasum -a 256 "$artifact_dir/libidevice_ffi.a" | awk '{print $1}')"
    printf 'header_sha256=%s\n' "$(shasum -a 256 "$artifact_dir/idevice.h" | awk '{print $1}')"
}

build_target "aarch64-apple-ios" "ios-device" "iphoneos" \
    "arm64-apple-ios15.0" "aarch64_apple_ios" "-miphoneos-version-min=$IOS_MINIMUM" \
    "$common_features,obfuscate"
build_target "aarch64-apple-ios-sim" "ios-simulator-arm64" "iphonesimulator" \
    "arm64-apple-ios15.0-simulator" "aarch64_apple_ios_sim" "-mios-simulator-version-min=$IOS_MINIMUM" \
    "$common_features"

printf '\nRepaired IDevice iOS 15 builds complete. These outputs are local qualification inputs, not release artifacts.\n'
