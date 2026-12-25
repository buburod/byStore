#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    printf '%s\n' 'Usage: BuildLocalEngine.sh SELECTION_EVIDENCE_ARCHIVE PINNED_RUSTC NEW_OUTPUT_DIRECTORY' >&2
    exit 2
fi
build_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec "${BYSTORE_PYTHON:-python3}" "$build_dir/build_local_engine.py" "$@"
