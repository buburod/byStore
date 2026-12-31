#!/bin/bash
set -euo pipefail

if [[ $# != 3 || ! "$1" =~ ^(build|inspect|verify)$ ]]; then
    printf 'Usage: %s {build|inspect|verify} ABSOLUTE_BUILD_ROOT NEW_REPORT_DIRECTORY\n' "$0" >&2
    exit 2
fi

mode="$1"
output="$2"
report="$3"
if [[ "$output" != /* || "$report" != /* || -e "$report" || -L "$report" ]]; then
    printf 'Use an absolute build root and a new absolute report directory.\n' >&2
    exit 2
fi

scripts="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repository="$(cd -- "$scripts/../../.." && pwd -P)"
python="$("${BYSTORE_PYTHON-python3}" -B "$scripts/IDevicePython.py" resolve)"
export BYSTORE_PYTHON="$python" PYTHONDONTWRITEBYTECODE=1 CARGO_NET_OFFLINE=true
export IDevice_SOURCE_PATCH_MANIFEST="$scripts/SourcePatchManifest.json"
export IDevice_OUTPUT_ROOT="$output"
umask 077

# The builder replaces per-target intermediates. Require a newly created root.
if [[ "$mode" == build ]]; then
    if [[ -e "$output" || -L "$output" ]]; then
        printf 'The build root must be new.\n' >&2
        exit 2
    fi
    mkdir "$output"
elif [[ ! -d "$output" || -L "$output" ]]; then
    printf 'The verification root must be an existing controlled build directory.\n' >&2
    exit 2
fi
mkdir "$report"
peak=1000000000
if [[ "$mode" == build ]]; then
    peak=12000000000
fi
"$python" "$repository/scripts/task_workspace.py" preflight \
    --volume "$output" "$peak" --volume "$report" 500000000 \
    --volume "${TMPDIR:-/private/tmp}" 500000000 > "$report/storage.json"
"$python" "$repository/scripts/tools.py" --check --json > "$report/toolchain.json"
if [[ "$mode" == build ]]; then
    "$scripts/BuildIDevice.sh" > "$report/build.log" 2>&1
fi
"$scripts/VerifyBaseline.sh" > "$report/baseline.log" 2>&1
"$python" "$scripts/QualifyIDevice.py" "$output" "$report"
if [[ "$mode" != inspect ]]; then
    cmp "$scripts/QualifiedArtifactManifest.json" "$report/QualifiedArtifactManifest.json"
fi
printf 'PASS: repaired IDevice build, ABI and component inventories\n'
