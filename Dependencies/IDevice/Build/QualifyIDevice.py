"""Record the exact local IDevice archive, ABI and component inputs after VerifyBaseline."""
from collections import defaultdict
import csv
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tomllib

BUILD = Path(__file__).resolve().parent
TARGETS = {
    "ios-device": ("aarch64-apple-ios", "iphoneos", "arm64-apple-ios15.0", "ios"),
    "ios-simulator-arm64": ("aarch64-apple-ios-sim", "iphonesimulator", "arm64-apple-ios15.0-simulator", "ios-simulator"),
}
QUERY = json.loads((BUILD / "GeneratedHeaderManifest.json").read_bytes())["querySymbols"]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def write_json(path, value):
    path.write_bytes(json_bytes(value))


def read_json(path):
    return json.loads(path.read_bytes())


def run(*arguments):
    return subprocess.check_output(arguments, text=True)


def object_digests(archive):
    """Read the BSD archive member headers without extracting paths from the archive."""
    with archive.open("rb") as stream:
        require(stream.read(8) == b"!<arch>\n", f"Unsupported archive: {archive.name}")
        limit = archive.stat().st_size
        members = {}
        while header := stream.read(60):
            require(len(header) == 60 and header[58:] == b"\x60\n", "Invalid archive member header")
            size = int(header[48:58].decode())
            end = stream.tell() + size
            require(0 <= size <= limit and end <= limit, "Archive member exceeds its file")
            name = header[:16].decode().strip()
            if name.startswith("#1/"):
                length = int(name[3:])
                require(0 < length <= min(size, 4096), "Invalid extended member name")
                name = stream.read(length).rstrip(b"\0").decode()
                size -= length
            if name.rstrip("/").endswith(".o"):
                name = name.rstrip("/")
                require(PurePosixPath(name).name == name and name not in members, "Ambiguous archive member")
                data = stream.read(size)
                require(len(data) == size, "Incomplete archive member")
                members[name] = hashlib.sha256(data).hexdigest()
            stream.seek(end + (end % 2))
        return members


def capture_notice_files(source, destination):
    digests = {}
    for path in sorted(source.rglob("*")):
        if path.is_file() and not path.is_symlink() and re.match(
                r"^(?:LICENSE|LICENCE|COPYING|COPYRIGHT|NOTICE)(?:$|[-_. ])", path.name.upper()):
            relative = path.relative_to(source)
            target = destination / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, target)
            digests[relative.as_posix()] = digest(target)
    return digests


def recovered_notices(name, source, declaration, destination):
    recovered = Path(os.environ["IDevice_RECOVERED_NOTICES"]).resolve(strict=True)
    entry = read_json(recovered / "index.json").get(name)
    revision = read_json(source / ".cargo_vcs_info.json")["git"]["sha1"]
    require(entry is not None and entry["upstreamRepository"] == declaration.get("repository")
            and entry["revision"] == revision and entry["license"] == declaration.get("license"),
            f"Missing pinned upstream notice inspection for {name}")
    texts = {}
    for filename, provenance in entry["files"].items():
        require(filename == PurePosixPath(filename).name
                and PurePosixPath(provenance["path"]).name == filename,
                "Invalid recovered notice path")
        exact = recovered / name / filename
        require(exact.is_file() and not exact.is_symlink() and digest(exact) == provenance["sha256"],
                f"Recovered notice digest differs for {name}/{filename}")
        destination.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(exact, destination / filename)
        texts[filename] = provenance["sha256"]
    return texts, entry


def registry_source(name, version, entry, cargo_home):
    require(entry.get("source") == "registry+https://github.com/rust-lang/crates.io-index",
            f"Unreviewed source for {name} {version}")
    crate = f"{name}-{version}"
    sources = list((cargo_home / "registry/src").glob("*/" + crate))
    archives = list((cargo_home / "registry/cache").glob("*/" + crate + ".crate"))
    require(len(sources) == len(archives) == 1, f"Ambiguous locked source for {crate}")
    source, archive = sources[0], archives[0]
    require(digest(archive) == entry.get("checksum"), f"Locked crate checksum differs for {crate}")
    expected = set()
    with tarfile.open(archive, "r:gz") as reader:
        for member in reader:
            if member.isdir():
                continue
            path = PurePosixPath(member.name)
            require(member.isfile() and path.parts[0] == crate and path.is_relative_to(crate)
                    and ".." not in path.parts, f"Unsupported source member in {crate}")
            relative = path.relative_to(crate)
            file = source / relative
            require(file.is_file() and not file.is_symlink(), f"Cached crate member missing in {crate}")
            with reader.extractfile(member) as payload:
                require(digest(file) == hashlib.file_digest(payload, "sha256").hexdigest(),
                        f"Cached crate differs from the locked archive in {crate}/{relative}")
            expected.add(relative)
    # A locked package can contain spelling variants of a byte-identical file
    # (README.md/README.MD). Verify each archive entry above and admit an actual
    # path alias only when it resolves to the same file on this volume.
    by_case = defaultdict(list)
    for path in expected:
        by_case[path.as_posix().casefold()].append(path)
    generated = {}
    for file in source.rglob("*"):
        relative = file.relative_to(source)
        if file.is_dir() or relative in expected or relative in {Path(".cargo-ok"), Path(".cargo-checksum.json")}:
            continue
        if crate == "plist_ffi-0.1.6" and relative == Path("plist.h"):
            require(not file.is_symlink() and file.is_file(), "Invalid generated plist header")
            generated[relative.as_posix()] = digest(file)
            continue
        require(not file.is_symlink() and any(
            file.samefile(source / path) for path in by_case[relative.as_posix().casefold()]
        ), f"Additional cached source in {crate}/{relative}")
    return source, generated


def selected_packages(root, target, features, edges):
    lines = run("cargo", "tree", "--locked", "--offline", "--target", target, "--package", "idevice-ffi",
                "--manifest-path", str(root / "ffi/Cargo.toml"), "--no-default-features",
                "--features", ",".join(features), "--edges", edges, "--prefix", "none", "--format", "{p}|{f}")
    result = defaultdict(set)
    for line in lines.splitlines():
        match = re.fullmatch(r"([\w-]+) v([0-9][\w.+-]*)(?: \([^)]+\))?\|([\w,/-]*)(?: \(\*\))?", line)
        require(match is not None, "Unrecognized cargo tree entry")
        name, version, enabled = match.groups()
        result[name, version].update(flag for flag in enabled.split(",") if flag)
    require(("idevice-ffi", "0.1.68") in result, "The FFI crate is absent from the locked closure")
    return result


def compiled_packages(dep_info_root, source, full):
    """Distinguish target Rust inputs from proc macros and host build dependencies."""
    packages = {f"{name}-{version}": (name, version) for name, version in full}
    found = set()
    for path in dep_info_root.glob("*.d"):
        text = path.read_text().partition("\n")[0]
        for crate in re.findall(r"/registry/src/[^ /]+/([\w.+-]+)/", text):
            if crate in packages:
                found.add(packages[crate])
        for directory, crate in (("ffi", "idevice-ffi"), ("idevice", "idevice")):
            if f"{source}/{directory}/src/" in text or re.search(r"\s" + directory + "/src/", text):
                found.update(key for key in full if key[0] == crate)
    return found


def archive_object_origins(cargo_target, rust_target, members):
    # Rust crate objects merge under LTO. C/assembly members still have exact
    # bytes in the selected native build output or the pinned Rust sysroot.
    inputs = defaultdict(set)
    name_and_digest = {(name, sha) for name, sha in members.items()}
    for path in sorted(cargo_target.glob(f"{rust_target}/release/build/*/out/*.a")):
        name = path.parents[1].name.rsplit("-", 1)[0]
        for member in object_digests(path).items():
            if member in name_and_digest:
                inputs[member].add(name + "/" + path.name)
    sysroot = Path(run("rustc", "--print", "sysroot").strip())
    for path in sorted((sysroot / "lib/rustlib" / rust_target / "lib").glob("*.rlib")):
        for member in object_digests(path).items():
            if member in name_and_digest:
                inputs[member].add("rust-sysroot/" + path.name)

    result = {}
    for name, sha in members.items():
        producers = inputs.get((name, sha))
        if producers:
            require(len(producers) == 1, f"Ambiguous native member source for {name}")
            producer, = producers
        else:
            require(re.fullmatch(r"idevice_ffi-[\w.]+-cgu\.\d+\.rcgu\.o", name) is not None,
                    f"Unattributed IDevice archive object: {name}")
            producer = "idevice-ffi Rust LTO (merged selected runtime crates)"
        result[name] = {"producer": producer, "sha256": sha}
    require(any(value["producer"].startswith("aws-lc-sys/") for value in result.values()),
            "Selected AWS-LC objects are absent from the archive")
    return result


def run_abi_probe(artifacts, target_report, clang_target, sdk, linker_platform):
    probe = target_report / "query-abi.o"
    linked = target_report / "query-abi-linked.o"
    sysroot = run("xcrun", "--sdk", sdk, "--show-sdk-path").strip()
    compiler = ["xcrun", "clang", "-target", clang_target, "-isysroot", sysroot,
                "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(artifacts)]
    run(*compiler, "-c", str(BUILD / "QualifiedABIProbe.c"), "-o", str(probe))
    archive = artifacts / "libidevice_ffi.a"
    run("xcrun", "ld", "-r", "-arch", "arm64", "-platform_version", linker_platform,
        "15.0", "27.3", "-o", str(linked), str(probe), str(archive))
    exported = set(run("xcrun", "nm", "-gUj", str(linked)).splitlines())
    required_symbols = sorted(QUERY + ["idevice_error_free"])
    require(all("_" + name in exported for name in required_symbols), "Query probe has unresolved ABI symbols")
    if sdk == "iphonesimulator":
        executable = target_report / "query-abi-simulator"
        run(*compiler, str(probe), str(archive), "-liconv", "-o", str(executable))
        require("IOSSIMULATOR" in run("xcrun", "vtool", "-show-build", str(executable)),
                "Query probe is not a Simulator executable")
    return required_symbols


def main():
    root, report = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    source_manifest = read_json(BUILD / "SourcePatchManifest.json")
    lock_path = BUILD.parent / "Cargo.lock"
    lock = tomllib.loads(lock_path.read_text())
    lock_entries = {(entry["name"], entry["version"]): entry for entry in lock["package"]}
    require(len(lock_entries) == len(lock["package"]), "Ambiguous Cargo lock package versions")
    cargo_home = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo"))
    notice_root = report / "notices"
    notice_root.mkdir()
    packages = {}
    targets = {}
    sysroot = Path(run("rustc", "--print", "sysroot").strip())
    rust_docs = sysroot / "share/doc/rust"
    rust_licenses = notice_root / "rust"
    rust_licenses.mkdir()
    rust_notice = {}
    license_dir = rust_docs / "licenses"
    (rust_licenses / "licenses").mkdir()
    for path in sorted(license_dir.glob("*.txt")):
        relative = Path("licenses") / path.name
        shutil.copyfile(path, rust_licenses / relative)
        rust_notice[relative.as_posix()] = digest(path)
    require(rust_notice, "The pinned Rust sysroot license texts are unavailable")
    for item in ("COPYRIGHT.html", "COPYRIGHT-library.html"):
        shutil.copyfile(rust_docs / item, rust_licenses / item)
        rust_notice[item] = digest(rust_licenses / item)
    for target, (rust_target, sdk, clang_target, linker_platform) in TARGETS.items():
        artifacts = root / "artifacts" / target
        target_report = report / target
        target_report.mkdir()
        built = read_json(artifacts / "BuildReceipt.json")
        verified = read_json(artifacts / "Verification.json")
        archive = artifacts / "libidevice_ffi.a"
        header = artifacts / "idevice.h"
        require(digest(archive) == verified["archiveSHA256"] == built["artifact"]["sha256"]
                and digest(header) == verified["generatedHeaderSHA256"] == built["generatedHeader"]["sha256"],
                "Archive or header differs from the verified build")
        require(built["compiledSourceTreeSHA256"] == source_manifest["sourcePatches"][-1]["resultTreeSHA256"],
                "Archive receipt is not for the repaired source tree")
        require(built["cargoLockSHA256"] == digest(lock_path) and built["targetTriple"] == rust_target,
                "Archive receipt is not for the selected lock and target")
        members = object_digests(archive)
        with (artifacts / "MemberMetadata.tsv").open() as stream:
            rows = {r["member"]: r["sha256"] for r in csv.DictReader(stream, delimiter="\t")}
        require(members == rows and len(members) == verified["archiveMemberCount"],
                "Object inventory differs from the verified archive")
        objects = archive_object_origins(root / target / "cargo", rust_target, members)
        write_json(target_report / "objects.json", objects)
        features = built["features"]
        source = root / target / "source"
        runtime = selected_packages(source, rust_target, features, "normal")
        full = selected_packages(source, rust_target, features, "normal,build")
        require(set(runtime) <= set(full) <= set(lock_entries), "Unbound Cargo package in selected target closure")
        cargo_target = root / target / "cargo"
        target_compiled = compiled_packages(cargo_target / rust_target / "release/deps", source, full)
        host_compiled = compiled_packages(cargo_target / "release/deps", source, full)
        require(("idevice", "0.1.68") in target_compiled
                and ("idevice-ffi", "0.1.68") in target_compiled
                and not (target_compiled - set(runtime)),
                "Compiled target crates disagree with the selected runtime closure")
        package_report = {}
        for (name, version), enabled in sorted(full.items()):
            package = f"{name} v{version}"
            if package not in packages:
                entry = lock_entries[name, version]
                generated = {}
                if name in {"idevice", "idevice-ffi"} and "source" not in entry:
                    package_root = source / ("ffi" if name.endswith("-ffi") else "idevice")
                    license_root = BUILD.parent
                else:
                    package_root, generated = registry_source(name, version, entry, cargo_home)
                    license_root = package_root
                declaration = tomllib.loads((package_root / "Cargo.toml").read_text())["package"]
                crate = f"{name}-{version}"
                notice_destination = notice_root / crate
                notices = capture_notice_files(license_root, notice_destination)
                provenance = None
                if not notices:
                    notices, provenance = recovered_notices(crate, package_root, declaration, notice_destination)
                for filename, sha in generated.items():
                    copy = report / "generated-inputs" / crate / filename
                    copy.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(package_root / filename, copy)
                    require(digest(copy) == sha, f"Generated file changed while recording {crate}/{filename}")
                license_id = declaration.get("license", "MIT" if license_root == BUILD.parent else None)
                require(license_id or declaration.get("license-file"), f"No license declaration for {crate}")
                packages[package] = {
                    "source": entry.get("source", source_manifest["upstream"]["revision"]),
                    "sourceArchiveSHA256": entry.get("checksum", source_manifest["upstream"]["sourceArchiveSHA256"]),
                    "manifestSHA256": digest(package_root / "Cargo.toml"),
                    "license": license_id,
                    "declaredAuthors": declaration.get("authors", []),
                    "declaredLicenseFile": declaration.get("license-file"),
                    "noticeStatus": ("recovered-pinned-upstream" if provenance else "packaged")
                        if notices else "upstream-notice-missing-distribution-pending",
                    "noticeSHA256": notices,
                    "generatedSHA256": generated,
                    "upstreamNoticeInspection": provenance,
                }
            package_report[package] = {
                "features": sorted(enabled),
                "reachability": "selected-runtime-LTO-input" if (name, version) in target_compiled
                    else "host-build-input" if (name, version) in host_compiled
                    else "selected-graph-only",
                "nativeObjects": sum(x["producer"].startswith(name + "/") for x in objects.values()),
            }
        write_json(target_report / "packages.json", package_report)
        symbols = run_abi_probe(artifacts, target_report, clang_target, sdk, linker_platform)
        targets[target] = {
            "rustTarget": rust_target,
            "sdk": sdk,
            "sdkVersion": built["platformSDKVersion"],
            "minimumDeploymentTarget": built["minimumDeploymentTarget"],
            "generatedHeaderSHA256": digest(header),
            "archiveSHA256": digest(archive),
            "publicSymbolsSHA256": digest(artifacts / "PublicSymbols.txt"),
            "objectMetadataSHA256": digest(artifacts / "MemberMetadata.tsv"),
            "objectProvenanceSHA256": digest(target_report / "objects.json"),
            "packagesSHA256": digest(target_report / "packages.json"),
            "querySymbols": symbols,
            "features": features,
            "disabledFeatures": built["disabledFeatures"],
            "objectCount": len(objects),
            "runtimePackageCount": len(target_compiled),
            "hostOnlyPackageCount": len(host_compiled - target_compiled),
            "selectedGraphOnlyPackageCount": len(set(full) - (target_compiled | host_compiled)),
        }
    require(len({target["generatedHeaderSHA256"] for target in targets.values()}) == 1,
            "Target headers do not provide the same ABI")
    require(packages["plist_ffi v0.1.6"]["generatedSHA256"].keys() == {"plist.h"},
            "The cbindgen input used by the compiled plist shim is unrecorded")
    write_json(report / "component-inventory.json", {"crates": packages, "rustLicenseSHA256": rust_notice})
    manifest = {
        "formatVersion": 1,
        "task": "BST-DEV-0037",
        "scope": "Controlled local qualification. Production and distribution remain gated.",
        "sourceRevision": source_manifest["upstream"]["revision"],
        "sourceArchiveSHA256": source_manifest["upstream"]["sourceArchiveSHA256"],
        "patchedSourceTreeSHA256": source_manifest["sourcePatches"][-1]["resultTreeSHA256"],
        "sourcePatchManifestSHA256": digest(BUILD / "SourcePatchManifest.json"),
        "cargoLockSHA256": digest(lock_path),
        "headerGenerator": source_manifest["baseline"]["toolchain"]["cbindgenCargoCrate"],
        "toolchain": read_json(report / "toolchain.json")["observed_toolchain"],
        "rustCompiler": run("rustc", "-Vv").splitlines(),
        "cargo": run("cargo", "--version").strip(),
        "componentInventorySHA256": digest(report / "component-inventory.json"),
        "targets": targets,
    }
    write_json(report / "QualifiedArtifactManifest.json", manifest)


if __name__ == "__main__":
    main()
