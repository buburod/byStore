"""Validate canonical shelf metadata and rehearse local recovery on explicit request."""

from collections import defaultdict
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

from roadmap_lifecycle import SHA256, require


REGISTRY = "docs/roadmap/issue-shelves.json"
ARTIFACTS = ("map", "helper", "checksums", "original_verification", "base_overlay")
SPAN = re.compile(r"([a-zA-Z0-9-]+):([0-9]+):([0-9]+)")


def relative(path):
    return isinstance(path, str) and PurePosixPath(path).as_posix() == path and all(
        part not in {"/", ".", "..", ".git"} for part in PurePosixPath(path).parts
    ) and bool(PurePosixPath(path).parts)


def is_digest(value):
    return isinstance(value, str) and SHA256.fullmatch(value)


def dependency_ids(edges):
    return {(edge["provider"], edge["output"]) for edge in edges}


def validate_registry(cards, registry):
    """Check canonical references, ownership, and ordering without reading external paths."""
    declared = {key for key, card in cards.items() if "issue_shelf" in card.row}
    if registry is None:
        require(not declared, "Missing issue shelf registry")
        return
    require(registry["version"] == 2 and registry.get("root_env") == "BYSTORE_SHELF_ROOT"
            and "default_root" not in registry,
            "Invalid issue shelf registry version or embedded archive root")
    shelves, sets = registry["shelves"], registry["sets"]
    require(set(shelves) == declared, "Missing or unlinked shelf registry entries")
    require(sets.keys() == {shelf["set"] for shelf in shelves.values()}, "Missing or unused shelf set")
    order_index, occupied = {}, set()
    for name, bundle in sets.items():
        prefix = f"{name}/"
        require(relative(name) and "/" not in name and re.fullmatch(r"[0-9a-f]{40}", bundle["base_commit"]),
                f"{name}: invalid relative shelf set ID or base commit")
        for key in ARTIFACTS:
            asset = bundle[key]
            path = asset["path"]
            require(relative(path) and path.startswith(prefix) and path not in occupied and is_digest(asset["sha256"]),
                    f"{name}: missing or invalid {key} archive reference")
            occupied.add(path)
        files = bundle["base_files"]
        require(files and all(relative(p) and is_digest(m["sha256"]) and re.fullmatch(r"0[0-7]{3}", m["mode"])
                              for p, m in files.items()), f"{name}: missing or invalid recorded base files")
        order = bundle["restoration_order"]
        members = {key for key, shelf in shelves.items() if shelf["set"] == name}
        require(len(order) == len(members) and set(order) == members,
                f"{name}: missing or duplicate restoration position")
        order_index.update({key: index for index, key in enumerate(order)})

    archived_digests, spans = set(), defaultdict(list)
    for key, shelf in shelves.items():
        card = cards[key]
        require(card.row["issue_shelf"] == key, f"{key}: invalid canonical shelf link")
        name, path = shelf["name"], shelf.get("archive")
        require(re.fullmatch(re.escape(key) + r"__[a-z0-9-]+", name) and path == f"{key}/{name}.tar.gz"
                and path not in occupied and is_digest(shelf["sha256"]) and is_digest(shelf["manifest_sha256"]),
                f"{key}: missing or invalid shelf archive reference")
        require(shelf["sha256"] not in archived_digests, f"{key}: duplicate ownership of a shelf archive")
        occupied.add(path)
        archived_digests.add(shelf["sha256"])
        status = shelf["status"]
        require(status in {"PRESERVED", "INTEGRATED"} and (status != "INTEGRATED" or (
            card.row["implementation_status"] == "IMPLEMENTED" and card.row.get("implementation_acceptance")
        )), f"{key}: inconsistent shelf status")
        require(all(isinstance(shelf.get(field), str) and shelf[field].strip()
                    for field in ("description", "validation", "limitations")), f"{key}: incomplete shelf review scope")
        dependencies = dependency_ids(shelf["dependencies"])
        require(len(dependencies) == len(shelf["dependencies"]) and dependencies <= dependency_ids(card.requires["implementation"]),
                f"{key}: invalid shelf dependency reference")
        local = {provider for provider, _ in dependencies if provider in shelves}
        require(all(shelves[provider]["set"] == shelf["set"] and order_index[provider] < order_index[key]
                    for provider in local), f"{key}: invalid shelf restoration order")
        require(shelf["prerequisite_shelves"] == sorted(local, key=order_index.get),
                f"{key}: inconsistent prerequisite shelves")
        changes = shelf["changes"]
        require(changes, f"{key}: empty shelf")
        for file, owned in changes.items():
            require(relative(file) and owned, f"{key}: missing owned spans for {file}")
            for span in owned:
                match = SPAN.fullmatch(span)
                require(match, f"{key}: invalid owned span {span}")
                operation, start, end = match[1], int(match[2]), int(match[3])
                require(start <= end, f"{key}: invalid owned range {span}")
                spans[shelf["set"], file].append((start, end, operation))
    for (_, path), entries in spans.items():
        entries.sort()
        for (a_start, a_end, _), (b_start, b_end, operation) in zip(entries, entries[1:]):
            require(a_end <= b_start and (a_start, a_end) != (b_start, b_end),
                    f"{path}: duplicate ownership of a shelf fragment in {operation}")


def configured_root(registry, explicit=None, environ=None):
    """Resolve an archive root from an explicit option or configured environment."""
    variable = registry["root_env"]
    environment = os.environ if environ is None else environ
    value = explicit or environment.get(variable)
    require(isinstance(value, (str, Path)) and str(value).strip(),
            f"Set {variable} or pass --shelf-root to locate preserved archives")
    return Path(value).expanduser().resolve()


def checked_file(root, reference):
    path = root / reference["path"]
    require(path.resolve().is_relative_to(root) and path.is_file(), f"Missing shelf artifact: {path}")
    require(hashlib.sha256(path.read_bytes()).hexdigest() == reference["sha256"], f"Shelf SHA-256 mismatch: {path}")
    return path


def member_contents(archive, name):
    member = archive.getmember(name)
    require(member.isfile(), f"Shelf member is not a regular file: {name}")
    with archive.extractfile(member) as file:
        return file.read()


def inspect_set(registry, root, name):
    """Verify the archived instructions, ownership manifest, and every referenced payload."""
    bundle = registry["sets"][name]
    assets = {key: checked_file(root, bundle[key]) for key in ARTIFACTS}
    order = bundle["restoration_order"]
    shelves = registry["shelves"]
    mapping = json.loads(assets["map"].read_text())
    require(mapping["restoration_order"] == order and mapping["base_commit"] == bundle["base_commit"],
            f"{name}: reconstruction map order or base commit differs")
    require(all(relative(p) for p in mapping["files"]), f"{name}: invalid reconstruction path")
    checksums = dict(line.split(maxsplit=1)[::-1] for line in assets["checksums"].read_text().splitlines())
    require(checksums == {Path(shelves[key]["archive"]).name: shelves[key]["sha256"] for key in order},
            f"{name}: recorded archive checksum list differs")

    fragments = defaultdict(dict)
    for operation in mapping["operations"]:
        require(operation["path"] in mapping["files"], f"{name}: unregistered reconstruction path")
        for fragment in operation["fragments"]:
            key = fragment["issue"]
            require(key in order, f"{name}: unregistered reconstruction owner {key}")
            archive = fragment["archive"]
            require(archive["name"] == Path(shelves[key]["archive"]).name and archive["member"].startswith(f"{key}/"),
                    f"{key}: invalid reconstruction archive member")
            selector = f"{operation['id']}:{fragment['start']}:{fragment['end']}"
            identity = operation["path"], selector
            require(identity not in fragments[key], f"{key}: duplicate reconstruction fragment")
            fragments[key][identity] = (archive["member"], fragment["sha256"])

    archives = {}
    for key in order:
        shelf = shelves[key]
        path = checked_file(root, {"path": shelf["archive"], "sha256": shelf["sha256"]})
        archives[key] = path
        expected = {(file, span) for file, spans in shelf["changes"].items() for span in spans}
        require(expected == fragments[key].keys(), f"{key}: reconstruction ownership differs from registry")
        with tarfile.open(path, "r:gz") as archive:
            data = member_contents(archive, f"{key}/manifest.json")
            require(hashlib.sha256(data).hexdigest() == shelf["manifest_sha256"], f"{key}: manifest hash differs")
            manifest = json.loads(data)
            require(manifest["task_id"] == key and manifest["shelf_name"] == shelf["name"]
                    and manifest["base_commit"] == bundle["base_commit"] and manifest["restoration_order"] == order
                    and dependency_ids(manifest["dependencies"]) == dependency_ids(shelf["dependencies"])
                    and manifest["source_changes_are_not_completion_evidence"] is True,
                    f"{key}: archive manifest disagrees with the task, base, order or dependencies")
            declared = {}
            for fragment in manifest["fragments"]:
                start, end = fragment["target_lines"]
                selector = f"{fragment['operation_id']}:{start}:{end}"
                identity = fragment["path"], selector
                member = f"{key}/{fragment['payload']}"
                require(identity not in declared, f"{key}: duplicate archive fragment")
                digest = fragment["sha256"]
                data = member_contents(archive, member)
                require(len(data) == fragment["size"] and hashlib.sha256(data).hexdigest() == digest,
                        f"{key}: payload verification failed for {member}")
                declared[identity] = (member, digest)
            require(declared == fragments[key], f"{key}: archive fragments disagree with reconstruction map")

    with tarfile.open(assets["base_overlay"]) as archive:
        names = archive.getnames()
        require(len(names) == len(bundle["base_files"]) and set(names) == bundle["base_files"].keys(),
                f"{name}: frozen migration base file inventory differs")
        for path, metadata in bundle["base_files"].items():
            require(hashlib.sha256(member_contents(archive, path)).hexdigest() == metadata["sha256"]
                    and archive.getmember(path).mode == int(metadata["mode"], 8),
                    f"{name}: frozen migration base hash or mode differs at {path}")
    return assets, archives, len(mapping["files"]), sum(len(s) for s in fragments.values())


def restore_reference(repository, registry, root, name, output):
    """Rebuild the frozen pre-isolation tree for review in a new external directory."""
    require(name in registry["sets"], f"Unknown shelf set: {name}")
    output = output.resolve()
    require(not output.is_relative_to(repository) and not output.is_relative_to(root) and not output.exists(),
            "Choose a new reconstruction directory outside the checkout and shelf root")
    assets, archives, paths, fragments = inspect_set(registry, root, name)
    bundle = registry["sets"][name]
    with tempfile.TemporaryDirectory(prefix="bystore-shelf-rehearsal-", dir=output.parent) as scratch:
        working = Path(scratch)
        base, flat = working / "base", working / "shelves"
        base.mkdir()
        flat.mkdir()
        with subprocess.Popen(["git", "-C", str(repository), "archive", bundle["base_commit"]], stdout=subprocess.PIPE) as git:
            with tarfile.open(fileobj=git.stdout, mode="r|") as archive:
                archive.extractall(base, filter="data")
            require(git.wait() == 0, f"Base commit is not available: {bundle['base_commit']}")
        with tarfile.open(assets["base_overlay"]) as overlay:
            for path, metadata in bundle["base_files"].items():
                destination = base / path
                require(destination.resolve().is_relative_to(base) and not destination.is_symlink(), f"Conflicting frozen base path: {path}")
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(member_contents(overlay, path))
                destination.chmod(int(metadata["mode"], 8))
        shutil.copy2(assets["map"], flat / "reconstruction-map.json")
        for path in archives.values():
            shutil.copy2(path, flat / path.name)
        subprocess.check_call([sys.executable, str(assets["helper"]), "--base", str(base),
                               "--shelves", str(flat), "--output", str(output)], stdout=sys.stderr)
    return {"output": str(output), "paths": paths, "fragments": fragments}
