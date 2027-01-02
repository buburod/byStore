"""Inspect the locked Rust closure for the selected IDevice and optional EMProxy cells.

This command reads retained qualification artifacts. Its report grants no
runtime or release authority.
"""
import argparse
import csv
import hashlib
import io
import json
from pathlib import Path
import re
import signal
import subprocess
import sys
import tarfile
import tomllib

REFERENCES = {
    "SRC-0168": ("ref/sources/idevice", "3e55c8486b2057e40c1f74aaaa1155c82341cf76", "Cargo.lock"),
    "SRC-0197": ("ref/sources/em_proxy", "6e117e140ca7cff4ff106bdefa18147552a0e592", "Cargo.lock"),
    "SRC-0198": ("ref/sources/idevice", "3e55c8486b2057e40c1f74aaaa1155c82341cf76", "idevice/Cargo.lock"),
    "SRC-0199": ("ref/sources/idevice/cpp/plist_ffi", "66e6e6362b58bc361725c3e1b0a34af498aa2b3a", "Cargo.lock"),
    "SRC-0001": ("ref/SideStore", "cd260851ae99bf1fc946b123db24e89c8cd21dc6", "AltStore.xcodeproj/project.pbxproj"),
    "SRC-0002": ("ref/SideStore", "cd260851ae99bf1fc946b123db24e89c8cd21dc6", "Build.xcconfig"),
    "SRC-0162": ("ref/SideStore/Dependencies/SideSign", "752d1ef602aa792a432ffa1e71646dc1ecf7363c", "Package.swift"),
    "SRC-0163": ("ref/SideStore/Dependencies/minimuxer", "12be70dc2627307a16bfd2dc7a009080d5bec909", "Package.swift"),
}
GROUPS = dict(zip("IEAC", list(REFERENCES)[:4], strict=True))
HEX = r"[a-f0-9]{64}"
PACKAGE = r"[a-zA-Z0-9_-]+ v[0-9][a-zA-Z0-9.+-]*"
MISSING = "upstream-notice-missing-distribution-pending"
MEMBER_LIMIT = 8192
TEXT_LIMIT = 16 * 1024 * 1024
ARTIFACT_LIMIT = 256 * 1024 * 1024
EXPORTS = {"_bst_fixture_tunnel_new", "_bst_fixture_tunnel_step", "_bst_fixture_tunnel_free"}


class InspectionFailure(Exception):
    """A fixed diagnostic code with no private input details."""


def require(condition, code):
    if not condition:
        raise InspectionFailure(code)


def checked_file(root, relative, limit=TEXT_LIMIT):
    root = root.resolve(strict=True)
    file = (root / relative).resolve(strict=True)
    require(file.is_relative_to(root) and file.is_file(), "invalid-evidence-file")
    require(file.stat().st_size <= limit, "evidence-size-limit")
    return file


def read(root, relative):
    file = checked_file(root, relative)
    with file.open("rb") as stream:
        contents = stream.read(TEXT_LIMIT + 1)
    require(len(contents) <= TEXT_LIMIT, "evidence-size-limit")
    return contents


def digest(contents):
    return hashlib.sha256(contents).hexdigest()


def file_digest(root, relative, limit=ARTIFACT_LIMIT):
    file = checked_file(root, relative, limit)
    with file.open("rb") as stream:
        h = hashlib.sha256()
        total = 0
        while chunk := stream.read(1024 * 1024):
            total += len(chunk)
            require(total <= limit, "evidence-size-limit")
            h.update(chunk)
    return h.hexdigest()


def pinned_inputs(repo):
    inputs, trace = {}, {}
    for key, (checkout, revision, name) in REFERENCES.items():
        cwd = repo / checkout
        data = subprocess.run(
            ["git", "show", f"{revision}:{name}"], cwd=cwd,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=15,
        ).stdout
        require(data and data == read(cwd, name), "stale-source-pin")
        inputs[key] = data
        trace[key] = dict(revision=revision, path=f"{checkout}/{name}", sha256=digest(data))
    return inputs, trace


def registry_records(data):
    entries = {}
    for row in tomllib.loads(data.decode())["package"]:
        if not row.get("source", "").startswith("registry+"):
            continue
        key = f"{row['name']} v{row['version']}"
        require(re.fullmatch(PACKAGE, key) and re.fullmatch(HEX, row["checksum"]), "invalid-lock-entry")
        require(key not in entries, "ambiguous-lock-entry")
        entries[key] = row["checksum"]
    return entries


def candidate_catalog(data, locks):
    result = {}
    for line in data.decode().splitlines():
        if not line.startswith('| <a id="crate-'):
            continue
        key, scope, license_text, _, checksum, _ = [s.strip() for s in line.strip("|").split("|")]
        subject = re.fullmatch(r'<a id="crate-(\d{3})"></a>CRATE-\1 \[([^@]+)@([^\]]+)\]\([^\)]+\)', key)
        require(subject is not None, "invalid-catalogue")
        number, name, version = subject.groups()
        if int(number) > 609:
            continue
        package = f"{name} v{version}"
        groups = [group for group, records in locks.items() if records.get(package) == checksum]
        require(groups and scope.split(";")[0] == "/".join(groups), "lock-catalogue-mismatch")
        identity = (package, checksum)
        require(identity not in result, "duplicate-catalogue-entry")
        result[identity] = dict(id=f"CRATE-{number}", package=package, checksum=checksum,
                                lockGroups=groups, declaredLicense=license_text,
                                group="main" if set(groups) & {"I", "E"} else "auxiliary-only")
    require(set(result) == {(key, sha) for records in locks.values() for key, sha in records.items()},
            "incomplete-catalogue")
    require({row["id"] for row in result.values()} == {f"CRATE-{n:03}" for n in range(1, 610)},
            "incomplete-catalogue")
    require(sum(row["group"] == "main" for row in result.values()) == 401, "catalogue-group-mismatch")
    return result


def verify_inventory(repo, evidence, manifest):
    report = evidence / "native-report"
    data = read(report, "component-inventory.json")
    require(digest(data) == manifest["componentInventorySHA256"], "stale-component-inventory")
    inventory = json.loads(data)
    local_lock = registry_records(read(repo, "Dependencies/IDevice/Cargo.lock"))
    for package, record in inventory["crates"].items():
        require(re.fullmatch(PACKAGE, package) and (record["license"] or record["declaredLicenseFile"]),
                "invalid-component")
        if record["source"].startswith("registry+"):
            require(local_lock.get(package) == record["sourceArchiveSHA256"], "stale-registry-artifact")
        else:
            require(record["source"] == manifest["sourceRevision"] and
                    record["sourceArchiveSHA256"] == manifest["sourceArchiveSHA256"], "stale-local-component")
        crate = package.replace(" v", "-", 1)
        for directory, entries in (("notices", record["noticeSHA256"]), ("generated-inputs", record["generatedSHA256"])):
            for name, sha in entries.items():
                require(file_digest(report, f"{directory}/{crate}/{name}", TEXT_LIMIT) == sha, "stale-component-material")
        require(bool(record["noticeSHA256"]) != (record["noticeStatus"] == MISSING), "incomplete-component-notice")
    for name, sha in inventory["rustLicenseSHA256"].items():
        require(file_digest(report, f"notices/rust/{name}", TEXT_LIMIT) == sha, "stale-compiler-runtime-notice")
    return inventory


def verify_idevice(evidence, manifest, inventory):
    targets = {}
    require(set(manifest["targets"]) == {"ios-device", "ios-simulator-arm64"}, "wrong-target-matrix")
    for name, row in manifest["targets"].items():
        target = evidence / "native-report" / name
        artifacts = evidence / "native-retained" / "artifacts" / name
        links = evidence / "release-link" / row["sdk"]
        verified = {}
        for folder, filename, field in (
            (target, "packages.json", "packagesSHA256"),
            (target, "objects.json", "objectProvenanceSHA256"),
            (artifacts, "libidevice_ffi.a", "archiveSHA256"),
            (artifacts, "idevice.h", "generatedHeaderSHA256"),
            (artifacts, "PublicSymbols.txt", "publicSymbolsSHA256"),
            (artifacts, "MemberMetadata.tsv", "objectMetadataSHA256"),
        ):
            verified[filename] = file_digest(folder, filename)
            require(verified[filename] == row[field], "stale-native-artifact")

        packages = json.loads(read(target, "packages.json"))
        objects = json.loads(read(target, "objects.json"))
        require(set(packages) <= set(inventory["crates"]), "incomplete-component-inventory")
        member_rows = list(csv.DictReader(io.StringIO(read(artifacts, "MemberMetadata.tsv").decode()), delimiter="\t"))
        members = {member["member"]: member["sha256"] for member in member_rows}
        require(len(member_rows) == len(members) == row["objectCount"] and set(members) == set(objects),
                "incomplete-object-inventory")
        platform = "IOS" if name == "ios-device" else "IOSSIMULATOR"
        for member in member_rows:
            builtins = objects[member["member"]]["producer"].startswith("rust-sysroot/")
            expected_minimum = ("10.0" if name == "ios-device" else "14.0") if builtins else "15.0"
            sdk = "17.2" if builtins else row["sdkVersion"]
            require(member["architecture"] == "arm64" and member["platform"] == platform
                    and member["minimumOS"] == expected_minimum and member["sdk"] in {"n/a", sdk},
                    "wrong-native-platform")
        require(all(objects[key]["sha256"] == sha for key, sha in members.items()), "stale-object-provenance")
        link_map = read(links, "link-map.txt")
        exports = read(links, "exported-symbols.txt")
        public = {line.split()[-1] for line in read(artifacts, "PublicSymbols.txt").splitlines() if line.strip()}
        linked = {member.decode("ascii") for member in re.findall(rb"libidevice_ffi\.a\(([^)]+)\)", link_map)}
        require(linked and linked <= set(members) and b"# Arch: arm64" in link_map, "wrong-linked-object-closure")
        require(b"MinimuxerIDevice.o" in link_map, "missing-native-consumer")
        require(not re.search(rb"em_proxy|boringtun|RemotePairingKit|libimobiledevice", link_map, re.I),
                "unexpected-linked-backend")
        queries = {"_" + name for name in row["querySymbols"]}
        query_bytes = {name.encode("ascii") for name in queries}
        require(query_bytes and query_bytes <= public and query_bytes <= set(exports.splitlines()), "wrong-native-symbols")
        deploy = read(links, "deployment.txt")
        require(row["minimumDeploymentTarget"] == "15.0" and b"minos 15.0" in deploy, "wrong-linked-deployment")
        member_provenance = {label: dict(row, linked=label in linked) for label, row in objects.items()}
        for package, metadata in packages.items():
            producer = package.split(" v")[0] + "/"
            require(metadata["reachability"] in {"selected-runtime-LTO-input", "host-build-input", "selected-graph-only"},
                    "invalid-package-reachability")
            require(metadata["nativeObjects"] == sum(x["producer"].startswith(producer) for x in objects.values()),
                    "wrong-producer-membership")
            metadata["linkedNativeObjects"] = sum(objects[obj]["producer"].startswith(producer) for obj in linked)
        targets[name] = dict(artifact=verified, sdk=row["sdk"], sdkVersion=row["sdkVersion"],
                             minimumOS=row["minimumDeploymentTarget"], features=row["features"],
                             disabledFeatures=row["disabledFeatures"], packages=packages, members=member_provenance,
                             requiredQuerySymbols=sorted(queries), linkMapSHA256=digest(link_map),
                             exportsSHA256=digest(exports))
    return targets


def cargo_tree(data, entries, edge_scope):
    packages = {}
    root_count = 0
    for line in data.decode().splitlines():
        label, features = line.removesuffix(" (*)").split("|")
        label = label.removesuffix(" (proc-macro)")
        if label.startswith("em_proxy v0.1.0 (") and label.endswith(")"):
            root_count += 1
            continue
        require(label in entries, "wrong-emproxy-lock-graph")
        enabled = set(features.split(",")) if features else set()
        packages.setdefault(label, set()).update(enabled)
    require(root_count == 1 and "boringtun v0.7.1" in packages, "wrong-emproxy-cell")
    return {name: dict(features=sorted(features), edgeScope=edge_scope) for name, features in packages.items()}


def crate_notices(root, package, sha):
    name = package.replace(" v", "-", 1)
    archive = checked_file(root, name + ".crate", ARTIFACT_LIMIT)
    require(file_digest(root, name + ".crate") == sha, "wrong-emproxy-crate-archive")
    notices = {}
    with tarfile.open(archive, "r:gz") as tar:
        for index, member in enumerate(tar):
            require(index < MEMBER_LIMIT, "crate-member-limit")
            path = Path(member.name)
            if not (member.isfile() and re.match(r"^(LICENSE|LICENCE|COPYING|NOTICE|UNLICENSE|COPYRIGHT)", path.name, re.I)):
                continue
            require(path.parts[0] == name and ".." not in path.parts and member.size <= TEXT_LIMIT,
                    "invalid-crate-notice")
            label = str(Path(*path.parts[1:]))
            require(label not in notices, "duplicate-crate-notice")
            with tar.extractfile(member) as stream:
                data = stream.read(TEXT_LIMIT + 1)
            require(len(data) == member.size, "truncated-crate-notice")
            notices[label] = digest(data)
    return notices


def verify_emproxy(root, fixture, graph, registry, entries, ring_sha):
    retained = json.loads(read(root / "evidence", "retained-native.json"))
    filename = "libem_proxy.dylib"
    binary = file_digest(root / "native-validated", filename)
    require(retained["files"] == {filename: binary}, "stale-emproxy-fixture")
    symbols = read(root / "evidence", "wireguard-current-symbols.txt")
    require(set(symbols.decode().splitlines()) == EXPORTS, "wrong-emproxy-symbols")
    platform = read(root / "evidence", "wireguard-current-native-platform.txt").decode()
    require("MACOS" in platform and "27.3" in platform, "wrong-emproxy-platform")
    original_log = read(root / "evidence", "wireguard-native-build.log")
    current_log = read(root / "evidence", "wireguard-current-native-build.log")
    trace = json.loads(read(root / "evidence", "source-trace.json"))
    require(trace["cargo_lock_sha256"] == digest(fixture), "stale-emproxy-lock")
    for path, sha in trace["fixture_sources"].items():
        require(file_digest(root / "probes", path, TEXT_LIMIT) == sha, "stale-emproxy-fixture-source")
    normal = read(graph, "emproxy-runtime.tree")
    combined = read(graph, "emproxy-normal-build.tree")
    runtime = cargo_tree(normal, entries, "normal")
    build = cargo_tree(combined, entries, "normal-or-build")
    require(set(runtime) <= set(build), "incomplete-emproxy-graph")
    compiled = {p.decode() for p in re.findall(
        rb"Compiling ([A-Za-z0-9_-]+ v[0-9][A-Za-z0-9.+-]*)", original_log + current_log
    )} - {"em_proxy v0.1.0"}
    require(set(runtime) <= compiled <= set(build), "wrong-emproxy-compiled-closure")
    require(all(b"Finished " in log for log in (original_log, current_log)), "incomplete-emproxy-build-evidence")
    upstream = read(graph, "BoringTun-LICENSE.md")
    require(digest(upstream) == "6dbef24708bad8c727bd80cca58ba8aa1637cdcb2cc6e9a31ea49235717e9391", "stale-boringtun-notice")
    missing = []
    packages = {}
    for package, item in build.items():
        if package not in compiled:
            packages[package] = dict(item, sha256=entries[package], disposition="excluded",
                                     reason="graph-only, absent from the controlled build log")
            continue
        notices = crate_notices(registry, package, entries[package])
        if package == "boringtun v0.7.1":
            notices["upstream@051c9d47dc9c5cb36e461b7d36dcd673820dc98b/LICENSE.md"] = digest(upstream)
        if not notices:
            missing.append(package)
        selected = package in runtime
        packages[package] = dict(item, sha256=entries[package], disposition="selected" if selected else "build-only",
                                 runtimeFeatures=runtime.get(package, {}).get("features", []), notices=notices)
    old_ring = crate_notices(registry, "ring v0.17.8", ring_sha)
    require("LICENSE" in old_ring, "missing-old-ring-composite-grant")
    require({"LICENSE", "LICENSE-BoringSSL", "LICENSE-other-bits"} <= set(packages["ring v0.17.14"]["notices"]),
            "missing-ring-notices")
    return dict(controlledCell="arm64 macOS optional loopback fixture", artifactSHA256=binary,
                pinnedLockSHA256=digest(fixture), graphSHA256=[digest(normal), digest(combined)],
                originalBuildLogSHA256=digest(original_log), currentBuildLogSHA256=digest(current_log),
                symbols=sorted(EXPORTS), packages=packages, missingNotices=sorted(missing),
                excludedOldRing=dict(package="ring v0.17.8", sha256=ring_sha, compositeNotices=old_ring),
                selectedIOSAppLinkage=False)


def classify(candidates, targets, inventory, emproxy):
    for (package, sha), row in candidates.items():
        cells = {}
        for name, target in targets.items():
            item = target["packages"].get(package)
            exact = item is not None and inventory["crates"][package]["sourceArchiveSHA256"] == sha
            if exact:
                role = item["reachability"]
                disposition = {"selected-runtime-LTO-input": "selected", "host-build-input": "build-only",
                               "selected-graph-only": "excluded"}[role]
                cells[name] = dict(item, disposition=disposition)
            else:
                cells[name] = dict(disposition="excluded", reason="absent from exact chosen crate/target graph")
        item = emproxy["packages"].get(package)
        cells["emproxy-host"] = item if item and item["sha256"] == sha else dict(
            disposition="excluded", reason="absent from exact optional host crate/target graph")
        dispositions = {c["disposition"] for c in cells.values()}
        row["cells"] = cells
        row["disposition"] = next(role for role in ("selected", "build-only", "excluded") if role in dispositions)
    return sorted(candidates.values(), key=lambda row: row["id"])


def qualify(args):
    repo = args.repo
    inputs, trace = pinned_inputs(repo)
    locks = {group: registry_records(inputs[key]) for group, key in GROUPS.items()}
    require([len(v) for v in locks.values()] == [359, 145, 195, 79], "wrong-candidate-input-count")
    candidates = candidate_catalog(read(repo, "docs/ARCHITECTURE.md"), locks)
    manifest_path = "Dependencies/IDevice/Build/QualifiedArtifactManifest.json"
    manifest_bytes = read(repo, manifest_path)
    require(manifest_bytes == read(args.idevice / "native-report", "QualifiedArtifactManifest.json"),
            "stale-native-manifest")
    manifest = json.loads(manifest_bytes)
    require(manifest["formatVersion"] == 1 and manifest["sourceRevision"] == REFERENCES["SRC-0168"][1],
            "unsupported-native-manifest")
    require(digest(read(repo, "Dependencies/IDevice/Cargo.lock")) == manifest["cargoLockSHA256"] and
            digest(read(repo, "Dependencies/IDevice/Build/SourcePatchManifest.json")) == manifest["sourcePatchManifestSHA256"],
            "stale-selected-source-inputs")
    components = verify_inventory(repo, args.idevice, manifest)
    targets = verify_idevice(args.idevice, manifest, components)
    proxy = verify_emproxy(args.emproxy, inputs["SRC-0197"], args.graph, args.registry, locks["E"],
                           locks["A"]["ring v0.17.8"])
    rows = classify(candidates, targets, components, proxy)
    require(components["crates"]["aws-lc-sys v0.39.0"]["noticeSHA256"].keys() >=
            {"aws-lc/LICENSE", "aws-lc/third_party/fiat/LICENSE"}, "missing-aws-lc-notices")
    require(components["crates"]["webpki-roots v1.0.6"]["license"] == "CDLA-Permissive-2.0"
            and components["crates"]["cbindgen v0.29.2"]["license"] == "MPL-2.0", "wrong-data-or-generator-grant")
    return dict(formatVersion=1, scope="controlled local qualification", releaseAuthorized=False,
                pendingDistributionGates=["DG-001", "DG-002", "DG-003", "DG-004", "DG-005", "DG-009", "DG-010"],
                unresolvedIDeviceNotices=sorted(k for k, v in components["crates"].items() if v["noticeStatus"] == MISSING),
                candidates=rows, counts=dict(total=609, main=401, auxiliaryOnly=208), sourceTrace=trace,
                manifestSHA256=digest(manifest_bytes), compiler=manifest["rustCompiler"],
                selectedTargets=targets, optionalEMProxy=proxy, exactComponents=components,
                disclosure="Runtime packages enter optimization; individual Rust symbols may be removed by LTO or final linking.")


def expired(_signal, _frame):
    raise InspectionFailure("deadline-exceeded")


def cancelled(_signal, _frame):
    raise InspectionFailure("cancelled")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[1])
    for name in ("idevice", "emproxy", "graph", "registry"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--deadline-seconds", type=int, default=120, choices=range(1, 301), metavar="1..300")
    try:
        args = parser.parse_args()
        signal.signal(signal.SIGALRM, expired)
        signal.signal(signal.SIGTERM, cancelled)
        signal.signal(signal.SIGINT, cancelled)
        signal.setitimer(signal.ITIMER_REAL, args.deadline_seconds)
        result = json.dumps(qualify(args), indent=2, sort_keys=True) + "\n"
    except InspectionFailure as failure:
        print("rustclosure:", str(failure), file=sys.stderr)
        return 2
    except subprocess.TimeoutExpired:
        print("rustclosure: deadline-exceeded", file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, KeyError, tarfile.TarError, subprocess.SubprocessError):
        print("rustclosure: malformed-or-unavailable-evidence", file=sys.stderr)
        return 2
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
    sys.stdout.write(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
