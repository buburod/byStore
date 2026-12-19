#!/usr/bin/env python3
"""Select a compatible interpreter and extract Git archives consistently."""

import argparse
import pathlib
import sys
import tarfile


def require_compatible_python():
    # The build already uses tomllib. The data filter makes extraction independent
    # of Python's changing default tar extraction policy.
    if sys.version_info < (3, 11) or not callable(getattr(tarfile, "data_filter", None)):
        raise SystemExit(
            "IDevice requires Python 3.11+ with tarfile.data_filter and tomllib; "
            f"selected {sys.version.split()[0]} at {sys.executable}"
        )
    try:
        import tomllib  # noqa: F401
    except ImportError as error:
        raise SystemExit("IDevice requires Python with tomllib") from error


def extract_source_archive(stream, destination):
    require_compatible_python()
    with tarfile.open(fileobj=stream, mode="r:") as archive:
        archive.extractall(destination, filter="data")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("resolve", help="print the validated interpreter path")
    extract = commands.add_parser("extract", help="extract a verified Git source archive")
    extract.add_argument("archive", type=pathlib.Path)
    extract.add_argument("destination", type=pathlib.Path)
    args = parser.parse_args()
    require_compatible_python()
    if args.command == "resolve":
        print(sys.executable)
    else:
        with args.archive.open("rb") as stream:
            extract_source_archive(stream, args.destination)


if __name__ == "__main__":
    main()
