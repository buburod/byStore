#!/bin/bash
set -euo pipefail

if [[ $# != 2 || "$1" != /* || "$2" != /* || -e "$2" || -L "$2" ]]; then
    printf 'Usage: %s ABSOLUTE_RETAINED_IDEVICE_ROOT NEW_ABSOLUTE_PACKAGE_DIRECTORY\n' "$0" >&2
    exit 2
fi
package="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repository="$(cd -- "$package/../.." && pwd -P)"
artifacts="$1"
stage="$2"
build="$repository/Dependencies/IDevice/Build"
python="$("${BYSTORE_PYTHON-python3}" -B "$build/IDevicePython.py" resolve)"
umask 077
mkdir "$stage"
"$python" "$repository/scripts/task_workspace.py" preflight --volume "$stage" 500000000 \
    --volume "${TMPDIR:-/private/tmp}" 500000000 > "$stage/storage.json"
"$python" "$repository/scripts/tools.py" --check --json > "$stage/toolchain.json"
"$python" - "$build/QualifiedArtifactManifest.json" "$artifacts" "$stage" <<'PY'
from pathlib import Path
import hashlib
import json
import shutil
import sys

manifest, artifacts, stage = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
exact = json.loads(manifest.read_bytes())
targets = {"ios-device": "aarch64-apple-ios", "ios-simulator-arm64": "aarch64-apple-ios-sim"}
if exact["task"] != "BST-DEV-0037" or set(exact["targets"]) != set(targets):
    raise SystemExit("Unexpected IDevice qualification manifest.")
verified = {}
for target, triple in targets.items():
    record = exact["targets"][target]
    if record["rustTarget"] != triple or record["minimumDeploymentTarget"] != "15.0":
        raise SystemExit("Unexpected IDevice slice.")
    destination = stage / "selected" / target
    headers = destination / "include"
    headers.mkdir(parents=True)
    for name, binding, output in (
        ("idevice.h", "generatedHeaderSHA256", headers / "idevice.h"),
        ("libidevice_ffi.a", "archiveSHA256", destination / "libidevice_ffi.a"),
    ):
        source = artifacts / "artifacts" / target / name
        if not source.is_file() or source.is_symlink() or source.resolve() != source:
            raise SystemExit("Unexpected file in the retained IDevice input.")
        with source.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if digest != record[binding]:
            raise SystemExit("Retained IDevice bytes differ from the qualified slice.")
        shutil.copyfile(source, output)
        with output.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                raise SystemExit("The staged IDevice slice differs from the verified input.")
        verified[f"{target}/{name}"] = digest
    (headers / "module.modulemap").write_text(
        'module RepairedIDevice [system] {\n  header "idevice.h"\n  export *\n}\n'
    )
(stage / "selected-slices.json").write_text(json.dumps(verified, indent=2, sort_keys=True) + "\n")
PY
cp "$package/Package.swift" "$stage/Package.swift"
cp -R "$package/Sources" "$stage/Sources"
xcodebuild -create-xcframework \
    -library "$stage/selected/ios-device/libidevice_ffi.a" -headers "$stage/selected/ios-device/include" \
    -library "$stage/selected/ios-simulator-arm64/libidevice_ffi.a" -headers "$stage/selected/ios-simulator-arm64/include" \
    -output "$stage/RepairedIDevice.xcframework"
