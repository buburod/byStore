#!/usr/bin/env python3
"""Run the T02 host suite with the pinned local GSA product and controlled fixtures."""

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
PINS = {
    "GSACryptoKit": ("eae2590eaf17fe98ce9c76b3ec2bd42b780eb123", "LICENSE"),
    "swift-crypto": ("bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84", "LICENSE.txt"),
    "swift-asn1": ("9f542610331815e29cc3821d3b6f488db8715517", "LICENSE.txt"),
}
FIXTURES = (
    "Tests/Integration/T02ContractAcceptanceTests.swift",
    "Tests/Integration/BSTVAL0012Tests.swift",
    "Dependencies/GSACryptoKit/Tests/AuthenticationVectorsTests.swift",
    "Packages/ByStoreInfrastructure/Tests/BSTACC0002Tests.swift",
    "Tests/Integration/BSTACC0001Tests.swift",
    "Tests/Integration/BSTACC0003Tests.swift",
    "Tests/Integration/BSTACC0004Tests.swift",
    "Tests/Integration/BSTACC0005Tests.swift",
    "Tests/Integration/BSTACC0007Tests.swift",
    "Packages/ByStoreDomain/Tests/BSTACC0012Tests.swift",
    "Tests/Integration/BSTPST0001Tests.swift",
)
SUITES = tuple(Path(path).stem for path in FIXTURES if not path.endswith("/BSTPST0001Tests.swift"))


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def archive_sources(pinned: Path, environment: dict[str, str]) -> dict:
    readback = {}
    for name, (revision, license_name) in PINS.items():
        local = ROOT / "ref" / "sources" / name
        command = ["git", "-C", str(local)]
        observed = subprocess.check_output([*command, "rev-parse", "HEAD"], env=environment, text=True).strip()
        if observed != revision:
            raise RuntimeError(f"{name} must be available locally at the exact approved revision.")
        destination = pinned / name
        destination.mkdir()
        with subprocess.Popen([*command, "archive", revision], stdout=subprocess.PIPE, env=environment) as archive:
            with tarfile.open(fileobj=archive.stdout, mode="r|") as files:
                files.extractall(destination, filter="data")
            if archive.wait() != 0:
                raise RuntimeError(f"Unable to read the pinned {name} tree.")
        readback[name] = {
            "revision": revision,
            "license_sha256": digest(destination / license_name),
            "upstream_manifest_sha256": digest(destination / "Package.swift"),
        }
        if name == "GSACryptoKit":
            sources = sorted((destination / "Sources").glob("*.swift"))
            if not sources or any(digest(source) != digest(local / "Sources" / source.name) for source in sources):
                raise RuntimeError("The live GSA source checkout differs from the pinned local archive.")
            readback[name]["selected_sha256"] = {source.name: digest(source) for source in sources}

    lock = json.loads((pinned / "GSACryptoKit" / "Package.resolved").read_bytes())
    dependencies = {item["identity"]: item["state"]["revision"] for item in lock["pins"]}
    expected = {name: revision for name, (revision, _) in PINS.items() if name != "GSACryptoKit"}
    if dependencies != expected:
        raise RuntimeError("The GSA transitive resolution differs from the approved local pins.")
    return readback


def build_manifests(pinned: Path, host: Path) -> None:
    gsa = pinned / "GSACryptoKit"
    (gsa / "Package.swift").rename(gsa / "Pinned-upstream-Package.swift")
    crypto = json.dumps(str(pinned / "swift-crypto"))
    # Select the unchanged source product. The upstream binary test target is not a T02 input.
    (gsa / "Package.swift").write_text(f"""// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GSACryptoKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "GSACryptoKit", targets: ["GSACryptoKit"])],
    dependencies: [.package(path: {crypto})],
    targets: [.target(name: "GSACryptoKit", dependencies: [
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "CryptoExtras", package: "swift-crypto")
    ], path: "Sources")],
    swiftLanguageModes: [.v5]
)
""")
    dependencies = ",\n        ".join(f".package(path: {json.dumps(str(path))})" for path in (
        ROOT / "Packages" / "ByStoreDomain",
        ROOT / "Packages" / "ByStoreWorkflows",
        ROOT / "Dependencies" / "AnisetteKit",
        ROOT / "Dependencies" / "ZIPFoundation",
        gsa,
    ))
    (host / "Package.swift").write_text(f"""// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BSTT02Host",
    platforms: [.macOS(.v14)],
    dependencies: [
        {dependencies}
    ],
    targets: [
        .binaryTarget(name: "OpenSSLCrypto", path: "Vendor/OpenSSL/libcrypto.xcframework"),
        .target(name: "OpenSSLShim", dependencies: ["OpenSSLCrypto"], path: "Sources/OpenSSLShim",
                publicHeadersPath: "include"),
        .target(name: "ByStoreInfrastructure", dependencies: [
            .product(name: "ByStoreDomain", package: "ByStoreDomain"),
            .product(name: "GSACryptoKit", package: "GSACryptoKit"),
            .product(name: "ByStoreAnisetteRemote", package: "AnisetteKit"),
            .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            "OpenSSLCrypto", "OpenSSLShim"
        ], path: "Sources", exclude: ["OpenSSLShim"]),
        .testTarget(name: "BSTT02Tests", dependencies: [
            "ByStoreInfrastructure", "OpenSSLCrypto",
            .product(name: "ByStoreDomain", package: "ByStoreDomain"),
            .product(name: "ByStoreWorkflows", package: "ByStoreWorkflows")
        ], path: "Tests")
    ],
    swiftLanguageModes: [.v6]
)
""")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory outside the checkout")
    args = parser.parse_args()
    output = args.output.resolve()
    if sys.platform != "darwin" or output.is_relative_to(ROOT):
        parser.error("Use macOS and a new output directory outside the checkout.")
    output.mkdir(mode=0o700)
    temporary = output / "tmp"
    temporary.mkdir()
    environment = {key: os.environ[key] for key in ("PATH", "HOME", "DEVELOPER_DIR", "LANG")
                   if key in os.environ}
    environment.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0",
                       SWIFTCI_USE_LOCAL_DEPS="1", TMPDIR=str(temporary))
    pinned = output / "Pinned"
    pinned.mkdir()
    readback = archive_sources(pinned, environment)
    host = output / "Host"
    tests = host / "Tests"
    tests.mkdir(parents=True)
    infrastructure = ROOT / "Packages" / "ByStoreInfrastructure"
    for name in ("Sources", "Vendor"):
        (host / name).symlink_to(infrastructure / name, target_is_directory=True)
    fixture_hashes = {}
    for path in FIXTURES:
        source = ROOT / path
        copied = tests / source.name
        shutil.copyfile(source, copied)
        fixture_hashes[path] = digest(source)
        if digest(copied) != fixture_hashes[path]:
            raise RuntimeError(f"The T02 fixture copy differs from {path}.")
    build_manifests(pinned, host)
    command = ["xcrun", "swift", "test", "--package-path", str(host), "--scratch-path", str(host / "Build"),
               "--jobs", "8", "--disable-automatic-resolution", "--filter", "|".join(SUITES)]
    (output / "inputs.json").write_text(json.dumps({
        "reference_pins": readback,
        "fixtures_sha256": fixture_hashes,
        "local_gsa_manifest_sha256": digest(pinned / "GSACryptoKit" / "Package.swift"),
        "host_manifest_sha256": digest(host / "Package.swift"),
        "vendor_libcrypto_sha256": digest(infrastructure / "Vendor/OpenSSL/libcrypto.xcframework/macos-arm64_x86_64/libcrypto.a"),
        "xcode": subprocess.check_output(["xcodebuild", "-version"], env=environment, text=True).strip(),
        "command": command,
    }, indent=2) + "\n")
    subprocess.run(command, env=environment, check=True, timeout=1_200)


if __name__ == "__main__":
    main()
