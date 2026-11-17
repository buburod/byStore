#!/usr/bin/env python3
"""Run the private persistence integration suites and the pinned V1 writer fixture on macOS."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile


ROOT = Path(__file__).resolve().parents[1]
LEGACY_REVISION = "b324a7788c0d66e7619bac79f2edbca66e9dd347"
PACKAGES = ("ByStoreDomain", "ByStoreInfrastructure")


def make_package(directory, packages, target):
    paths = {package: json.dumps(str(packages / package), ensure_ascii=False) for package in PACKAGES}
    (directory / "Package.swift").write_text(f"""// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BSTPST0006Host",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "ByStoreDomain", path: {paths['ByStoreDomain']}),
        .package(name: "ByStoreInfrastructure", path: {paths['ByStoreInfrastructure']})
    ],
    targets: [
        {target}
    ],
    swiftLanguageModes: [.v6]
)
""")


PORTS = """dependencies: [
                .product(name: "ByStoreDomain", package: "ByStoreDomain"),
                .product(name: "ByStoreInfrastructure", package: "ByStoreInfrastructure")
            ]"""


def build_legacy_writer(output):
    legacy = output / "legacy"
    fixture_dir = legacy / "Sources/LegacyWriter"
    fixture_dir.mkdir(parents=True)
    with subprocess.Popen(
        ["git", "-C", str(ROOT), "archive", LEGACY_REVISION, *(f"Packages/{p}" for p in PACKAGES)],
        stdout=subprocess.PIPE,
    ) as git:
        with tarfile.open(fileobj=git.stdout, mode="r|") as archive:
            archive.extractall(legacy, filter="data")
        if git.wait():
            raise RuntimeError("The pinned V1 writer could not be read from Git.")
    shutil.copy2(ROOT / "Tests/Fixtures/Persistence/BSTPST0006LegacyWriterProbe.swift", fixture_dir)
    make_package(legacy, legacy / "Packages", f'.executableTarget(name: "LegacyWriter", {PORTS})')
    build = ["swift", "build", "--package-path", str(legacy), "-Xswiftc", "-enable-testing"]
    subprocess.run([*build, "--product", "LegacyWriter"], check=True, timeout=600)
    bin_dir = subprocess.check_output([*build, "--show-bin-path"], text=True).strip()
    probe = Path(bin_dir) / "LegacyWriter"
    print(f"Pinned V1 writer {LEGACY_REVISION}, executable SHA-256 {hashlib.sha256(probe.read_bytes()).hexdigest()}", flush=True)
    return probe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory outside the checkout")
    parser.add_argument("--filter", default="BSTPST000[1-6]Tests", help="XCTest filter passed to swift test")
    args = parser.parse_args()
    output = args.output.resolve()
    if sys.platform != "darwin" or output.is_relative_to(ROOT):
        parser.error("Use macOS and an output directory outside the checkout.")
    output.mkdir(mode=0o700)
    probe = build_legacy_writer(output)

    host = output / "host"
    tests = host / "Tests/PersistenceIntegration"
    tests.mkdir(parents=True)
    for task_number in range(1, 7):
        shutil.copy2(ROOT / f"Tests/Integration/BSTPST{task_number:04}Tests.swift", tests)
    shutil.copy2(ROOT / "Tests/Integration/DeterministicOperationFixtures.swift", tests)
    make_package(host, ROOT / "Packages", f'.testTarget(name: "PersistenceIntegration", {PORTS})')
    environment = {**os.environ, "BYSTORE_PST0006_LEGACY_WRITER": str(probe)}
    subprocess.run(["swift", "test", "--package-path", str(host), "--filter", args.filter],
                   env=environment, check=True, timeout=900)


if __name__ == "__main__":
    main()
