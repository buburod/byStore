#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(/usr/bin/dirname -- "$0")" && pwd -P)
exec "${BYSTORE_PYTHON:-python3}" -E -s -B "$script_dir/build_release_candidate.py" "$@"
