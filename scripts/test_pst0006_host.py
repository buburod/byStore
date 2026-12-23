#!/usr/bin/env python3
"""Run private persistence integrations with archived writer fixtures on macOS."""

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
RECOVERY_V2_REVISION = "ef074557d6dbede02c2c2adbd2a552b419e23c7d"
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


def build_writer(output, version, revision, fixture, environment):
    legacy = output / f"writer-v{version}"
    fixture_dir = legacy / "Sources/LegacyWriter"
    fixture_dir.mkdir(parents=True)
    with subprocess.Popen(
        ["git", "-C", str(ROOT), "archive", revision, *(f"Packages/{p}" for p in PACKAGES)],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=environment,
    ) as git:
        with tarfile.open(fileobj=git.stdout, mode="r|") as archive:
            archive.extractall(legacy, filter="data")
        if git.wait():
            raise RuntimeError(f"The pinned V{version} writer could not be read from Git.")
    shutil.copy2(ROOT / "Tests/Fixtures/Persistence" / fixture, fixture_dir)
    make_package(legacy, legacy / "Packages", f'.executableTarget(name: "LegacyWriter", {PORTS})')
    build = ["swift", "build", "--package-path", str(legacy), "-Xswiftc", "-enable-testing"]
    subprocess.run([*build, "--product", "LegacyWriter"], env=environment, check=True, timeout=600)
    bin_dir = subprocess.check_output([*build, "--show-bin-path"], env=environment, text=True).strip()
    probe = Path(bin_dir) / "LegacyWriter"
    print(f"Pinned V{version} writer {revision}, executable SHA-256 {hashlib.sha256(probe.read_bytes()).hexdigest()}", flush=True)
    return probe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory outside the checkout")
    parser.add_argument("--filter", default="BSTPST000[1-7]Tests", help="XCTest filter passed to swift test")
    parser.add_argument("--configuration-writer", action="store_true",
                        help="Build the pinned recovery V2 writer and include BSTCFG0003Tests")
    args = parser.parse_args()
    output = args.output.resolve()
    if sys.platform != "darwin" or output.is_relative_to(ROOT):
        parser.error("Use macOS and an output directory outside the checkout.")
    output.mkdir(mode=0o700)
    environment = {key: os.environ[key] for key in ("PATH", "HOME", "DEVELOPER_DIR", "TMPDIR", "LANG")
                   if key in os.environ}
    environment.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0")
    probe = build_writer(output, 1, LEGACY_REVISION, "BSTPST0006LegacyWriterProbe.swift", environment)
    environment["BYSTORE_PST0006_LEGACY_WRITER"] = str(probe)
    if args.configuration_writer:
        recovery_writer = build_writer(output, 2, RECOVERY_V2_REVISION, "BSTCFG0003V2WriterProbe.swift", environment)
        environment["BYSTORE_CFG0003_V2_WRITER"] = str(recovery_writer)

    host = output / "host"
    tests = host / "Tests/PersistenceIntegration"
    tests.mkdir(parents=True)
    for task_number in range(1, 8):
        shutil.copy2(ROOT / f"Tests/Integration/BSTPST{task_number:04}Tests.swift", tests)
    shutil.copy2(ROOT / "Tests/Integration/DeterministicOperationFixtures.swift", tests)
    if args.configuration_writer:
        shutil.copy2(ROOT / "Packages/ByStoreInfrastructure/Tests/BSTCFG0003Tests.swift", tests)
    make_package(host, ROOT / "Packages", f'.testTarget(name: "PersistenceIntegration", {PORTS})')
    subprocess.run(["swift", "test", "--package-path", str(host), "--filter", args.filter],
                   env=environment, check=True, timeout=900)


if __name__ == "__main__":
    main()
