#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
IDVICE_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
REPOSITORY_ROOT="$(cd -- "$IDVICE_ROOT/../.." && pwd)"
MANIFEST="$SCRIPT_DIR/SourcePatchManifest.json"
CARGO_MANIFEST="$IDVICE_ROOT/ffi/Cargo.toml"
EXPECTED_LOCK_SHA="3c1a7710f0cd02f9100e91b97c9f8abc6546f115f7f3255551c990628aea0e16"
EXPECTED_PLIST_FFI_LOCK_SHA="a8eb8e93279bfdf1f01ed5427c0d81dbab68ac330178fef1d364af4b31e0d13a"
EXPECTED_SOURCE_REVISION="3e55c8486b2057e40c1f74aaaa1155c82341cf76"
EXPECTED_SOURCE_ARCHIVE_SHA="c2bc0c7d442c53430f21ddda3605a437f03cc42155bcbcea0fc3ab69f752844e"
EXPECTED_RUSTC_PREFIX="rustc 1.89.0 "
EXPECTED_CARGO_PREFIX="cargo 1.89.0 "
EXPECTED_XCODE_VERSION="Xcode 27.2"
EXPECTED_XCODE_BUILD="Build version 27B52"
EXPECTED_SDK_VERSION="27.2"
IOS_MINIMUM="15.0"
OUTPUT_ROOT="${IDevice_OUTPUT_ROOT:-$REPOSITORY_ROOT/build/bst-dev-0002}"
mkdir -p "$OUTPUT_ROOT"

fail() {
    printf 'BST-DEV-0002 build error: %s\n' "$*" >&2
    exit 1
}

[[ -f "$CARGO_MANIFEST" && -f "$IDVICE_ROOT/Cargo.lock" && -f "$MANIFEST" ]] || fail "staged IDevice manifests or provenance manifest are missing"
actual_lock_sha="$(shasum -a 256 "$IDVICE_ROOT/Cargo.lock" | awk '{print $1}')"
[[ "$actual_lock_sha" == "$EXPECTED_LOCK_SHA" ]] || fail "Cargo.lock SHA256 differs from the reviewed pin"
manifest_revision="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["upstream"]["revision"])' "$MANIFEST")"
[[ "$manifest_revision" == "$EXPECTED_SOURCE_REVISION" ]] || fail "source revision in SourcePatchManifest.json is not the reviewed pin"
manifest_archive_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["upstream"]["sourceArchiveSHA256"])' "$MANIFEST")"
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
tar -xf "$source_check_root/source.tar" -C "$source_check_root/upstream"
if ! diff -qr -x .gitignore -x Build "$source_check_root/upstream" "$IDVICE_ROOT" > "$source_check_root/source-diff.txt"; then
    cat "$source_check_root/source-diff.txt" >&2
    fail "staged IDevice source differs from the pinned upstream archive outside documented staging-only paths"
fi
python3 - "$MANIFEST" "$IDVICE_ROOT/ffi/Cargo.toml" "$IDVICE_ROOT/Cargo.lock" <<'PY'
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
if manifest["sourcePatches"]:
    raise SystemExit("baseline source must remain unpatched; source repair belongs to later M10 tasks")
PY

rustc_observed="$(rustc --version 2>&1)" || fail "rustc is unavailable"
cargo_observed="$(cargo --version 2>&1)" || fail "cargo is unavailable"
[[ "$rustc_observed" == "$EXPECTED_RUSTC_PREFIX"* ]] || fail "expected Rust 1.89.0, found: $rustc_observed"
[[ "$cargo_observed" == "$EXPECTED_CARGO_PREFIX"* ]] || fail "expected Cargo 1.89.0, found: $cargo_observed"
xcode_observed="$(xcodebuild -version 2>&1)" || fail "xcodebuild is unavailable"
[[ "$xcode_observed" == *"$EXPECTED_XCODE_VERSION"* && "$xcode_observed" == *"$EXPECTED_XCODE_BUILD"* ]] || fail "Xcode pin mismatch: $xcode_observed"

common_features="$(python3 - "$MANIFEST" <<'PY'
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
    local sdk_root sdk_version cargo_root artifact_dir source_copy plist_ffi_manifest plist_ffi_lock

    sdk_root="$(xcrun --sdk "$sdk_name" --show-sdk-path 2>/dev/null)" || fail "$sdk_name SDK is unavailable"
    sdk_version="$(xcrun --sdk "$sdk_name" --show-sdk-version 2>/dev/null)" || fail "$sdk_name SDK version is unavailable"
    [[ "$sdk_version" == "$EXPECTED_SDK_VERSION" ]] || fail "$sdk_name SDK must be $EXPECTED_SDK_VERSION; found $sdk_version"
    cargo_root="$OUTPUT_ROOT/$target_name/cargo"
    artifact_dir="$OUTPUT_ROOT/artifacts/$target_name"
    source_copy="$OUTPUT_ROOT/$target_name/source"
    mkdir -p "$artifact_dir"
    rm -rf "$source_copy"
    mkdir -p "$source_copy"
    ditto "$IDVICE_ROOT" "$source_copy"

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
    )

    local archive="$cargo_root/$rust_target/release/libidevice_ffi.a"
    local header="$source_copy/ffi/idevice.h"
    [[ -s "$archive" ]] || fail "expected target-specific static archive was not produced: $archive"
    [[ -s "$header" ]] || fail "cbindgen did not produce ffi/idevice.h"
    cp "$archive" "$artifact_dir/libidevice_ffi.a"
    cp "$header" "$artifact_dir/idevice.h"
    python3 - "$MANIFEST" "$artifact_dir" "$rust_target" "$target_name" "$sdk_name" \
        "$sdk_version" "$sdk_root" "$clang_target" "$feature_list" "$rustc_observed" \
        "$cargo_observed" "$xcode_observed" "$actual_lock_sha" "$EXPECTED_SOURCE_ARCHIVE_SHA" \
        "$artifact_dir/feature-closure.txt" "$artifact_dir/dependency-closure.txt" \
        "$artifact_dir/runtime-dependency-closure.txt" "$artifact_dir/build-dependency-closure.txt" \
        "$artifact_dir/native-static-libs.txt" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

manifest_path, artifact_path, target, target_name, sdk_name, sdk_version, sdk_root, clang_target, features, rustc, cargo, xcode, lock_sha, source_archive_sha, feature_closure_path, dependency_closure_path, runtime_closure_path, build_closure_path, native_static_libs_path = sys.argv[1:]
out = pathlib.Path(artifact_path)
def digest(path):
    h=hashlib.sha256()
    with open(path,"rb") as stream:
        for block in iter(lambda:stream.read(1024*1024),b""):
            h.update(block)
    return h.hexdigest()
archive=out/"libidevice_ffi.a"
header=out/"idevice.h"
receipt={
    "component":"IDevice",
    "sourceRevision":json.load(open(manifest_path,encoding="utf-8"))["upstream"]["revision"],
    "sourceArchiveSHA256":source_archive_sha,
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
    "redistribution":"not approved; controlled local baseline only"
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

printf '\nIDevice iOS 15 baseline builds complete. These outputs are local qualification inputs, not release artifacts.\n'
