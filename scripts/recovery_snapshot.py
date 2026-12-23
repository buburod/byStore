#!/usr/bin/env python3
"""Create, verify, and rehearse a recoverable Git working-state snapshot.

Snapshots cover exact repository refs and every linked worktree. They preserve
each worktree's raw index, supported index flags, staged and unstaged binary
patches, tracked physical contents, and non-ignored untracked regular files and
symlinks. Ignored files are deliberately excluded.
"""

from __future__ import annotations

import argparse
import base64
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from typing import Any, Callable
import uuid


FORMAT_VERSION = 2
LEGACY_FORMAT_VERSION = 1
SOURCE_FINGERPRINT_VERSION = 2
DARWIN_RENAME_EXCL = 0x00000004
LINUX_RENAME_NOREPLACE = 0x00000001
PATCH_OPTIONS = (
    "--binary", "--full-index", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames"
)
GIT_ENVIRONMENT = (
    "PATH", "HOME", "XDG_CONFIG_HOME", "TMPDIR",
    "GIT_CONFIG_SYSTEM", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM",
)
FaultHook = Callable[[str, Path | None], None]
SENSITIVE_UNTRACKED_NAMES = {
    ".env", ".env.local", ".env.production", "credentials.json", "credentials.plist",
    "secrets.json", "secrets.plist", "id_rsa", "id_ed25519", "id_ecdsa",
}
SENSITIVE_UNTRACKED_SUFFIXES = {".p12", ".pfx", ".mobileprovision", ".provisionprofile", ".pem", ".key"}
REPLAY_CONFIG_VALUES = {
    "core.autocrlf": {"true", "false", "input"},
    "core.eol": {"lf", "crlf", "native"},
    "core.filemode": {"true", "false"},
    "core.symlinks": {"true", "false"},
    "core.ignorecase": {"true", "false"},
    "core.precomposeunicode": {"true", "false"},
    "core.quotepath": {"true", "false"},
}


class SnapshotError(Exception):
    """A snapshot could not be safely created, verified, or rehearsed."""


def _environment(*, isolate_config: bool = False) -> dict[str, str]:
    # Git inspects local paths and the source's ordinary configuration. It does
    # not need credentials, trace settings, repository redirects, or lazy fetches.
    env = {key: os.environ[key] for key in GIT_ENVIRONMENT if key in os.environ}
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    if isolate_config:
        env.pop("GIT_CONFIG_SYSTEM", None)
        env.update({
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_NO_REPLACE_OBJECTS": "1", "GIT_ATTR_NOSYSTEM": "1",
        })
    return env


def _git(root: Path, *args: str, input_bytes: bytes | None = None, isolate_config: bool = False) -> bytes:
    try:
        result = subprocess.run(
            ["git", *args], cwd=root, env=_environment(isolate_config=isolate_config), input=input_bytes,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
    except OSError as error:
        raise SnapshotError(f"could not execute Git ({error.errno})") from None
    if result.returncode != 0:
        raise SnapshotError(f"Git {args[0] if args else 'command'} failed ({result.returncode})")
    return result.stdout


def _run_git(
    arguments: list[str], *, cwd: Path | None = None, input_bytes: bytes | None = None,
    isolate_config: bool = False,
) -> bytes:
    try:
        result = subprocess.run(
            ["git", *arguments], cwd=cwd, env=_environment(isolate_config=isolate_config), input=input_bytes,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
    except OSError as error:
        raise SnapshotError(f"could not execute Git ({error.errno})") from None
    if result.returncode != 0:
        raise SnapshotError(f"Git {arguments[0] if arguments else 'command'} failed ({result.returncode})")
    return result.stdout


def _verify_bundle(bundle: Path) -> bytes:
    temporary_root = os.environ.get("BYSTORE_TASK_TMP_ROOT")
    temp_parent = Path(temporary_root).resolve(strict=True) if temporary_root else None
    try:
        with tempfile.TemporaryDirectory(prefix="bystore-recovery-bundle-check-", dir=temp_parent) as directory:
            repository = Path(directory)
            _run_git(["init", "--bare", "--quiet"], cwd=repository, isolate_config=True)
            return _run_git(["bundle", "verify", str(bundle)], cwd=repository, isolate_config=True)
    except OSError as error:
        raise SnapshotError(f"could not verify Git bundle ({error.errno})") from None


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _hash_file(path: Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    try:
        before_lstat = os.lstat(path)
        if not stat.S_ISREG(before_lstat.st_mode):
            raise SnapshotError("snapshot artifact changed type during verification")
        descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        try:
            before = os.fstat(descriptor)
            if not stat.S_ISREG(before.st_mode) or _file_identity(before) != _file_identity(before_lstat):
                raise SnapshotError("snapshot artifact changed during verification")
            while chunk := os.read(descriptor, 1024 * 1024):
                digest.update(chunk)
                size += len(chunk)
            after = os.fstat(descriptor)
            after_lstat = os.lstat(path)
            if _file_identity(before) != _file_identity(after) or _file_identity(after) != _file_identity(after_lstat):
                raise SnapshotError("snapshot artifact changed during verification")
        finally:
            os.close(descriptor)
    except SnapshotError:
        raise
    except OSError as error:
        raise SnapshotError(f"could not read snapshot artifact ({error.errno})") from None
    return digest.hexdigest(), size


def _ensure_private_parents(path: Path) -> None:
    missing = []
    current = path
    while not current.exists():
        missing.append(current)
        if current.parent == current:
            raise SnapshotError("could not locate a private snapshot parent")
        current = current.parent
    if current.is_symlink() or not current.is_dir():
        raise SnapshotError("snapshot parent is not a real directory")
    for directory in reversed(missing):
        try:
            os.mkdir(directory, 0o700)
        except OSError as error:
            raise SnapshotError(f"could not create private snapshot directory ({error.errno})") from None


def _write_new(path: Path, data: bytes, mode: int = 0o600, *, private_parent: bool = True) -> None:
    if private_parent:
        _ensure_private_parents(path.parent)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(path, mode)
    except OSError as error:
        raise SnapshotError(f"could not preserve snapshot content ({error.errno})") from None


def _write_json(path: Path, value: Any) -> bytes:
    data = (json.dumps(value, ensure_ascii=True, sort_keys=True, indent=2) + "\n").encode("utf-8")
    _write_new(path, data)
    return data


def _safe_relative_bytes(value: bytes) -> str:
    if not value or value.startswith(b"/") or b"\0" in value:
        raise SnapshotError("Git reported an unsafe relative path")
    components = value.split(b"/")
    if any(component in {b"", b".", b".."} or component.lower() == b".git" for component in components):
        raise SnapshotError("Git reported an unsafe relative path")
    return os.fsdecode(value)


def _validate_branch_name(branch: str, cwd: Path) -> None:
    if not branch or branch.startswith("-") or any(ord(character) < 0x20 for character in branch):
        raise SnapshotError("manifest contains an unsafe branch name")
    _run_git(["check-ref-format", "--branch", branch], cwd=cwd)


def _sensitive_path_candidate(value: bytes) -> bool:
    name = os.fsdecode(value.rsplit(b"/", 1)[-1]).lower()
    return (
        name in SENSITIVE_UNTRACKED_NAMES
        or name.startswith(".env")
        or Path(name).suffix in SENSITIVE_UNTRACKED_SUFFIXES
        or name.endswith(".p8")
    )


def _path_bytes(relative_path_b64: str) -> bytes:
    try:
        value = base64.b64decode(relative_path_b64, validate=True)
    except (ValueError, TypeError):
        raise SnapshotError("manifest contains an invalid encoded repository path") from None
    _safe_relative_bytes(value)
    return value


def _file_identity(info: os.stat_result) -> tuple[int, int, int, int, int, int]:
    return (
        info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns,
        info.st_ctime_ns, stat.S_IMODE(info.st_mode),
    )


def _absolute_without_symlink_components(path: Path, *, allow_missing: bool) -> Path:
    supplied = Path(path).expanduser()
    if ".." in supplied.parts:
        raise SnapshotError("path contains a parent-directory component")
    absolute = Path(os.path.abspath(supplied))
    current = Path(absolute.anchor)
    parts = absolute.parts[1:]
    missing = False
    for index, part in enumerate(parts):
        current = current / part
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            missing = True
            if not allow_missing:
                raise SnapshotError("path is unavailable") from None
            continue
        except OSError as error:
            raise SnapshotError(f"path cannot be inspected ({error.errno})") from None
        if missing:
            raise SnapshotError("path has an existing component below a missing parent")
        if stat.S_ISLNK(info.st_mode):
            raise SnapshotError("symbolic link in path components is not allowed")
        if index < len(parts) - 1 and not stat.S_ISDIR(info.st_mode):
            raise SnapshotError("path parent is not a directory")
    return absolute


def _open_relative_parent(root: Path, relative_path: bytes) -> tuple[int, bytes]:
    _safe_relative_bytes(relative_path)
    components = relative_path.split(b"/")
    directory_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        parent = os.open(os.fsencode(root), directory_flags)
        for component in components[:-1]:
            child = os.open(component, directory_flags, dir_fd=parent)
            os.close(parent)
            parent = child
        return parent, components[-1]
    except OSError as error:
        if "parent" in locals():
            os.close(parent)
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise SnapshotError("repository path contains a symbolic-link or non-directory parent") from None
        if error.errno == errno.ENOENT:
            raise FileNotFoundError from None
        raise SnapshotError(f"could not inspect repository path ({error.errno})") from None


def _read_relative_state(root: Path, relative_path: bytes) -> dict[str, Any]:
    try:
        parent, name = _open_relative_parent(root, relative_path)
    except FileNotFoundError:
        return {"type": "missing", "mode": None, "size": None, "sha256": None, "_identity": None}
    try:
        try:
            before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            return {"type": "missing", "mode": None, "size": None, "sha256": None, "_identity": None}
        mode = stat.S_IMODE(before.st_mode)
        if mode & ~0o777:
            raise SnapshotError("tracked file has unsupported special permission bits")
        identity = _file_identity(before)
        if stat.S_ISREG(before.st_mode):
            descriptor = os.open(name, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0), dir_fd=parent)
            try:
                opened = os.fstat(descriptor)
                if not stat.S_ISREG(opened.st_mode) or _file_identity(opened) != identity:
                    raise SnapshotError("tracked file changed during discovery")
                digest = hashlib.sha256()
                size = 0
                while chunk := os.read(descriptor, 1024 * 1024):
                    digest.update(chunk)
                    size += len(chunk)
                after = os.fstat(descriptor)
                path_after = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if _file_identity(opened) != _file_identity(after) or _file_identity(after) != _file_identity(path_after):
                    raise SnapshotError("tracked file changed during discovery")
                if size != opened.st_size:
                    raise SnapshotError("tracked file read was incomplete")
            finally:
                os.close(descriptor)
            return {
                "type": "regular", "mode": mode, "size": size,
                "sha256": digest.hexdigest(), "_identity": identity,
            }
        if stat.S_ISLNK(before.st_mode):
            target = os.readlink(name, dir_fd=parent)
            target_bytes = target if isinstance(target, bytes) else os.fsencode(target)
            after = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if _file_identity(before) != _file_identity(after):
                raise SnapshotError("tracked symbolic link changed during discovery")
            return {
                "type": "symlink", "mode": mode, "size": len(target_bytes),
                "sha256": _sha256(target_bytes), "_target": target_bytes,
                "_identity": identity,
            }
        raise SnapshotError("tracked path has an unsupported filesystem type")
    except FileNotFoundError:
        return {"type": "missing", "mode": None, "size": None, "sha256": None, "_identity": None}
    except OSError as error:
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise SnapshotError("tracked path was substituted with a symbolic link or non-directory") from None
        raise SnapshotError(f"could not inspect tracked path ({error.errno})") from None
    finally:
        os.close(parent)


def _tracked_inventory(root: Path, raw_paths: bytes) -> list[dict[str, Any]]:
    records = []
    seen: set[bytes] = set()
    for relative_path in sorted(item for item in raw_paths.split(b"\0") if item):
        _safe_relative_bytes(relative_path)
        if relative_path in seen:
            raise SnapshotError("Git reported duplicate tracked paths")
        seen.add(relative_path)
        state = _read_relative_state(root, relative_path)
        records.append({
            "path_b64": base64.b64encode(relative_path).decode("ascii"),
            **state,
        })
    return records


def _hash_source_file(root: Path, relative_path: bytes) -> tuple[str, int, tuple[int, ...], int]:
    state = _read_relative_state(root, relative_path)
    if state["type"] != "regular":
        raise SnapshotError("untracked file changed type during discovery")
    return state["sha256"], state["size"], state["_identity"], state["mode"]


def _discover_worktrees(repository: Path) -> list[dict[str, str | None]]:
    output = _git(repository, "worktree", "list", "--porcelain", "-z")
    records: list[dict[str, str | None]] = []
    current: dict[str, str | None] = {}
    for field in output.split(b"\0"):
        if not field:
            if current:
                records.append(current)
                current = {}
            continue
        key, separator, value = field.partition(b" ")
        if not separator:
            value = b""
        name = key.decode("ascii")
        decoded = os.fsdecode(value)
        if name == "worktree":
            current["path"] = decoded
        elif name == "HEAD":
            current["head"] = decoded
        elif name == "branch":
            current["branch"] = decoded.removeprefix("refs/heads/")
        elif name == "detached":
            current["branch"] = None
        elif name == "bare":
            raise SnapshotError("bare repositories are outside the recovery scope")
    if current:
        records.append(current)
    if not records or not records[0].get("path"):
        raise SnapshotError("Git did not report the active worktree")
    paths = [str(record["path"]) for record in records]
    if len(set(paths)) != len(paths):
        raise SnapshotError("Git reported duplicate worktree paths")
    return records


def _capture_untracked(root: Path, raw_paths: bytes) -> list[dict[str, Any]]:
    entries = []
    seen: set[bytes] = set()
    for raw_path in (item for item in raw_paths.split(b"\0") if item):
        path_text = _safe_relative_bytes(raw_path)
        if _sensitive_path_candidate(raw_path):
            raise SnapshotError("credential-like or signing-key-like untracked paths are outside the recovery scope")
        if raw_path in seen:
            raise SnapshotError("Git reported duplicate untracked paths")
        seen.add(raw_path)
        try:
            state = _read_relative_state(root, raw_path)
        except SnapshotError as error:
            if "unsupported filesystem type" in str(error):
                raise SnapshotError("special untracked filesystem objects are outside the recovery scope") from None
            raise
        if state["type"] == "missing":
            raise SnapshotError("untracked file disappeared during discovery")
        if state["type"] == "regular":
            digest, size, identity, mode = _hash_source_file(root, raw_path)
            entries.append({
                "path_b64": base64.b64encode(raw_path).decode("ascii"),
                "display_path": path_text.encode("unicode_escape").decode("ascii"),
                "type": "regular", "mode": mode, "size": size, "sha256": digest,
                "_identity": identity,
            })
        elif state["type"] == "symlink":
            target_bytes = state["_target"]
            entries.append({
                "path_b64": base64.b64encode(raw_path).decode("ascii"),
                "display_path": path_text.encode("unicode_escape").decode("ascii"),
                "type": "symlink", "mode": state["mode"],
                "size": len(target_bytes), "sha256": state["sha256"],
                "_target": base64.b64encode(target_bytes).decode("ascii"),
                "_identity": state["_identity"],
            })
        else:
            raise SnapshotError("special untracked filesystem objects are outside the recovery scope")
    return entries


def _replay_config(root: Path) -> dict[str, str | None]:
    result: dict[str, str | None] = {}
    for key, allowed in REPLAY_CONFIG_VALUES.items():
        process = subprocess.run(
            ["git", "config", "--get", key], cwd=root, env=_environment(),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        if process.returncode == 1:
            result[key] = None
            continue
        if process.returncode != 0:
            raise SnapshotError("could not inspect safe Git replay configuration")
        try:
            value = process.stdout.decode("ascii", "strict").strip().lower()
        except UnicodeDecodeError:
            raise SnapshotError("Git replay configuration contains an unsupported value") from None
        if value not in allowed:
            raise SnapshotError("Git replay configuration contains an unsupported value")
        result[key] = value
    return result


def _reject_external_filter_attributes(root: Path, tracked_paths: bytes) -> None:
    if not tracked_paths:
        return
    output = _git(root, "check-attr", "-z", "filter", "--stdin", input_bytes=tracked_paths)
    fields = output.split(b"\0")
    if fields and fields[-1] == b"":
        fields.pop()
    if len(fields) % 3:
        raise SnapshotError("Git returned a malformed filter-attribute inventory")
    for index in range(2, len(fields), 3):
        if fields[index] not in {b"unspecified", b"unset", b""}:
            raise SnapshotError("tracked files use an external clean or smudge filter")


def _reject_intent_to_add(root: Path) -> None:
    output = _git(root, "ls-files", "--debug", "-z")
    if not output:
        return
    segments = output.split(b"\0")
    metadata = segments[1::2]
    if len(metadata) != len(segments) // 2:
        raise SnapshotError("Git returned a malformed index-debug inventory")
    for segment in metadata:
        match = re.search(rb"\tflags: ([0-9a-fA-F]+)\n", segment)
        if match is None:
            raise SnapshotError("Git returned a malformed index-debug record")
        if int(match.group(1), 16) & 0x20000000:
            raise SnapshotError("intent-to-add index entries are outside the recovery scope")


def _capture_worktree(record: dict[str, str | None], ordinal: int) -> dict[str, Any]:
    root = Path(str(record["path"])).resolve(strict=True)
    head = _git(root, "rev-parse", "HEAD").decode("ascii").strip()
    branch_result = subprocess.run(
        ["git", "symbolic-ref", "-q", "--short", "HEAD"], cwd=root,
        env=_environment(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    branch = branch_result.stdout.decode("utf-8").strip() if branch_result.returncode == 0 else None
    index_path = Path(_git(root, "rev-parse", "--path-format=absolute", "--git-path", "index").decode().strip())
    if not index_path.is_file():
        raise SnapshotError("worktree index is missing")
    if not stat.S_ISREG(os.lstat(index_path).st_mode):
        raise SnapshotError("worktree index is not a regular file")
    index_before = index_path.read_bytes()
    shared_value = _git(root, "rev-parse", "--shared-index-path").decode().strip()
    shared_path = Path(shared_value) if shared_value else None
    if shared_path is not None and not shared_path.is_absolute():
        shared_path = root / shared_path
    if shared_path and not shared_path.is_file():
        raise SnapshotError("split index references a missing shared index")
    if shared_path and not stat.S_ISREG(os.lstat(shared_path).st_mode):
        raise SnapshotError("shared index is not a regular file")
    shared_index = shared_path.read_bytes() if shared_path else b""
    if _git(root, "ls-files", "--unmerged", "-z"):
        raise SnapshotError("unmerged index states are outside the recovery scope")
    index_entries = _git(root, "ls-files", "--stage", "--full-name", "-z")
    index_flags = _git(root, "ls-files", "-v", "-z")
    cached_paths = _git(root, "ls-files", "--cached", "-z")
    for entry in index_entries.split(b"\0"):
        if not entry:
            continue
        metadata, separator, _raw_path = entry.partition(b"\t")
        fields = metadata.split(b" ")
        if not separator or len(fields) != 3:
            raise SnapshotError("semantic index contains an unsupported entry")
        if fields[0] in {b"040000", b"160000"}:
            raise SnapshotError("sparse-index or Git submodule entries are outside the recovery scope")
    _reject_intent_to_add(root)
    replay_config = _replay_config(root)
    sparse_config = subprocess.run(
        ["git", "config", "--bool", "--get", "core.sparseCheckout"],
        cwd=root, env=_environment(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if sparse_config.returncode == 0 and sparse_config.stdout.strip().lower() == b"true":
        raise SnapshotError("sparse-checkout configuration is outside the recovery scope")
    if sparse_config.returncode not in (0, 1):
        raise SnapshotError("could not inspect sparse-checkout configuration")
    _reject_external_filter_attributes(root, cached_paths)
    status = _git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all")
    staged_patch = _git(root, "diff", *PATCH_OPTIONS, "--cached", "HEAD")
    unstaged_patch = _git(root, "diff", *PATCH_OPTIONS)
    tracked = _tracked_inventory(root, cached_paths)
    untracked_paths = _git(root, "ls-files", "--others", "--exclude-standard", "-z")
    untracked = _capture_untracked(root, untracked_paths)
    index_after = index_path.read_bytes()
    if index_before != index_after:
        raise SnapshotError("Git index changed during state discovery")
    ignored = _git(root, "ls-files", "--others", "--ignored", "--exclude-standard", "-z")
    gitdir = _git(root, "rev-parse", "--path-format=absolute", "--git-dir").decode().strip()
    return {
        "ordinal": ordinal, "source_path": str(root), "head": head, "branch": branch,
        "gitdir_path": str(Path(gitdir).resolve(strict=True)),
        "index": index_before, "index_mode": stat.S_IMODE(index_path.stat().st_mode),
        "shared_index": shared_index, "shared_index_name": shared_path.name if shared_index and shared_path else None,
        "status": status, "staged_patch": staged_patch, "unstaged_patch": unstaged_patch,
        "index_entries": index_entries, "index_flags": index_flags,
        "replay_config": replay_config,
        "tracked": tracked, "untracked_paths": untracked_paths, "untracked": untracked,
        "ignored_count": len([item for item in ignored.split(b"\0") if item]),
    }


def _reference_inventory_bytes(repository: Path) -> bytes:
    return _git(repository, "for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)")


def _refs_state(repository: Path) -> bytes:
    refs = _reference_inventory_bytes(repository)
    worktrees = _git(repository, "worktree", "list", "--porcelain", "-z")
    return len(refs).to_bytes(8, "big") + refs + worktrees


def _parse_reference_records(raw: bytes) -> list[dict[str, str | None]]:
    records = []
    names: set[str] = set()
    for line in raw.splitlines():
        fields = line.split(b"\0")
        if len(fields) != 3:
            raise SnapshotError("Git returned an invalid reference inventory")
        try:
            name = fields[0].decode("utf-8", "strict")
            object_id = fields[1].decode("ascii", "strict")
            symbolic_target = fields[2].decode("utf-8", "strict") or None
        except UnicodeDecodeError:
            raise SnapshotError("Git returned an unsupported reference name") from None
        if not name.startswith("refs/") or name in names or not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", object_id):
            raise SnapshotError("Git returned an invalid or duplicate reference")
        check = subprocess.run(
            ["git", "check-ref-format", name], env=_environment(),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        if check.returncode:
            raise SnapshotError("Git returned an invalid reference name")
        if symbolic_target is not None:
            target_check = subprocess.run(
                ["git", "check-ref-format", symbolic_target], env=_environment(),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
            )
            if target_check.returncode:
                raise SnapshotError("Git returned an invalid symbolic reference target")
        records.append({"name": name, "object_id": object_id, "symbolic_target": symbolic_target})
        names.add(name)
    if records != sorted(records, key=lambda item: item["name"]):
        raise SnapshotError("Git reference inventory is not deterministically ordered")
    if any(record["symbolic_target"] not in names for record in records if record["symbolic_target"] is not None):
        raise SnapshotError("symbolic reference target is not present in the reference inventory")
    return records


def _reference_artifact_bytes(raw_refs_and_worktrees: bytes) -> bytes:
    if len(raw_refs_and_worktrees) < 8:
        raise SnapshotError("snapshot reference inventory is malformed")
    size = int.from_bytes(raw_refs_and_worktrees[:8], "big")
    if size > len(raw_refs_and_worktrees) - 8:
        raise SnapshotError("snapshot reference inventory is malformed")
    return raw_refs_and_worktrees[8:8 + size]


def _signature(
    states: list[dict[str, Any]], refs: bytes, *, version: int = SOURCE_FINGERPRINT_VERSION,
) -> str:
    if version not in {1, SOURCE_FINGERPRINT_VERSION}:
        raise SnapshotError("unsupported source fingerprint version")
    normalized = []
    for state in states:
        untracked = []
        for item in state["untracked"]:
            untracked.append({
                key: item[key] for key in ("path_b64", "type", "mode", "size", "sha256", "_identity") if key in item
            })
        normalized.append({
            "source_path": state["source_path"], "head": state["head"], "branch": state["branch"],
            "index": _sha256(state["index"]), "shared_index": _sha256(state["shared_index"]),
            "status": _sha256(state["status"]), "staged": _sha256(state["staged_patch"]),
            "unstaged": _sha256(state["unstaged_patch"]), "entries": _sha256(state["index_entries"]),
            "index_flags": _sha256(state["index_flags"]),
            "tracked": [
                {
                    key: entry[key]
                    for key in ("path_b64", "type", "mode", "size", "sha256", "_identity")
                    if key in entry
                }
                for entry in state["tracked"]
            ],
            "untracked_paths": _sha256(state["untracked_paths"]), "untracked": untracked,
            "ignored_count": state["ignored_count"],
        })
        if version >= SOURCE_FINGERPRINT_VERSION:
            normalized[-1].update({
                "gitdir_path": state["gitdir_path"],
                "replay_config": state["replay_config"],
                "index_mode": state["index_mode"],
                "shared_index_name": state["shared_index_name"],
            })
    payload = {"refs": _sha256(refs), "worktrees": normalized}
    if version >= SOURCE_FINGERPRINT_VERSION:
        payload["source_fingerprint_version"] = SOURCE_FINGERPRINT_VERSION
    return _sha256(json.dumps(payload, sort_keys=True, separators=(",", ":")).encode())


def _artifact_parts(relative: str) -> tuple[str, ...]:
    candidate = PurePosixPath(relative)
    if candidate.is_absolute() or candidate.as_posix() != relative or not candidate.parts or any(part in {"", ".", ".."} for part in candidate.parts):
        raise SnapshotError("manifest contains an unsafe artifact path")
    return candidate.parts


def _open_artifact(snapshot: Path, relative: str) -> tuple[int, os.stat_result]:
    parts = _artifact_parts(relative)
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        parent = os.open(os.fsencode(snapshot), flags)
        for component in parts[:-1]:
            child = os.open(os.fsencode(component), flags, dir_fd=parent)
            os.close(parent)
            parent = child
        descriptor = os.open(
            os.fsencode(parts[-1]),
            os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0), dir_fd=parent,
        )
        os.close(parent)
        parent = None
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode):
            os.close(descriptor)
            raise SnapshotError("snapshot artifact is not a regular file")
        if info.st_nlink != 1:
            os.close(descriptor)
            raise SnapshotError("hard-linked snapshot artifacts are outside the recovery scope")
        return descriptor, info
    except SnapshotError:
        raise
    except FileNotFoundError:
        if "parent" in locals() and parent is not None:
            os.close(parent)
        raise SnapshotError("required snapshot artifact is missing") from None
    except OSError as error:
        if "parent" in locals() and parent is not None:
            os.close(parent)
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise SnapshotError("symbolic link or non-directory in snapshot artifact path") from None
        raise SnapshotError(f"could not open snapshot artifact ({error.errno})") from None


def _read_artifact_with_info(snapshot: Path, relative: str) -> tuple[bytes, os.stat_result]:
    descriptor, before = _open_artifact(snapshot, relative)
    try:
        chunks = []
        while chunk := os.read(descriptor, 1024 * 1024):
            chunks.append(chunk)
        after = os.fstat(descriptor)
        if _file_identity(before) != _file_identity(after):
            raise SnapshotError("snapshot artifact changed while it was read")
        return b"".join(chunks), before
    finally:
        os.close(descriptor)


def _read_artifact(snapshot: Path, relative: str) -> bytes:
    return _read_artifact_with_info(snapshot, relative)[0]


def _hash_artifact(snapshot: Path, relative: str) -> tuple[str, int, os.stat_result]:
    descriptor, before = _open_artifact(snapshot, relative)
    digest = hashlib.sha256()
    size = 0
    try:
        while chunk := os.read(descriptor, 1024 * 1024):
            digest.update(chunk)
            size += len(chunk)
        after = os.fstat(descriptor)
        if _file_identity(before) != _file_identity(after) or size != before.st_size:
            raise SnapshotError("snapshot artifact changed while it was verified")
        return digest.hexdigest(), size, before
    finally:
        os.close(descriptor)


def _safe_artifact_path(snapshot: Path, relative: str) -> Path:
    descriptor, _ = _open_artifact(snapshot, relative)
    os.close(descriptor)
    return snapshot.joinpath(*_artifact_parts(relative))


def _artifact_inventory(snapshot: Path) -> list[dict[str, Any]]:
    records = []
    def fail_walk(error: OSError) -> None:
        raise SnapshotError(f"could not traverse snapshot artifact tree ({error.errno})") from None

    for root, directories, filenames in os.walk(snapshot, followlinks=False, onerror=fail_walk):
        root_path = Path(root)
        for directory in list(directories):
            item = root_path / directory
            info = os.lstat(item)
            if stat.S_ISLNK(info.st_mode):
                raise SnapshotError("symbolic link found in snapshot artifact tree")
            if not stat.S_ISDIR(info.st_mode):
                raise SnapshotError("unsupported filesystem object found in snapshot artifact tree")
            if hasattr(os, "getuid") and info.st_uid != os.getuid():
                raise SnapshotError("snapshot directory is not owned by the current user")
            if stat.S_IMODE(info.st_mode) & 0o077:
                raise SnapshotError("snapshot directory permissions are broader than owner-only")
        for filename in filenames:
            path = root_path / filename
            relative = path.relative_to(snapshot).as_posix()
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode):
                raise SnapshotError("symbolic link found in snapshot artifact tree")
            if not stat.S_ISREG(info.st_mode):
                raise SnapshotError("unsupported filesystem object found in snapshot artifact tree")
            if info.st_nlink != 1:
                raise SnapshotError("hard-linked snapshot artifacts are outside the recovery scope")
            if relative in {"manifest.json", "manifest.sha256", "INCOMPLETE", "failure.json"}:
                continue
            if stat.S_IMODE(info.st_mode) & 0o077:
                raise SnapshotError("snapshot artifact permissions are broader than owner-only")
            digest, size = _hash_file(path)
            records.append({"path": relative, "size": size, "sha256": digest})
    return sorted(records, key=lambda item: item["path"])


def _write_manifest(snapshot: Path, manifest: dict[str, Any]) -> bytes:
    data = (json.dumps(manifest, ensure_ascii=True, sort_keys=True, indent=2) + "\n").encode()
    manifest_path = snapshot / "manifest.json"
    temp_path = snapshot / "manifest.json.tmp"
    _write_new(temp_path, data)
    os.replace(temp_path, manifest_path)
    sidecar = snapshot / "manifest.sha256"
    if sidecar.exists():
        sidecar.unlink()
    _write_new(sidecar, f"{_sha256(data)}  manifest.json\n".encode())
    return data


def verify_snapshot(snapshot_path: Path, *, allow_incomplete: bool = False) -> dict[str, Any]:
    supplied_snapshot = _absolute_without_symlink_components(Path(snapshot_path), allow_missing=False)
    try:
        root_info = os.lstat(supplied_snapshot)
    except OSError as error:
        raise SnapshotError(f"snapshot directory is unavailable ({error.errno})") from None
    if stat.S_ISLNK(root_info.st_mode) or not stat.S_ISDIR(root_info.st_mode):
        raise SnapshotError("snapshot path is not a real directory")
    snapshot = supplied_snapshot
    directory_mode = stat.S_IMODE(root_info.st_mode)
    if directory_mode & 0o077 or (hasattr(os, "getuid") and root_info.st_uid != os.getuid()):
        raise SnapshotError("snapshot directory permissions are broader than owner-only")
    try:
        manifest_bytes, manifest_stat = _read_artifact_with_info(snapshot, "manifest.json")
        sidecar_bytes, sidecar_stat = _read_artifact_with_info(snapshot, "manifest.sha256")
    except SnapshotError as error:
        if "missing" in str(error):
            raise SnapshotError("snapshot manifest or checksum is missing") from None
        raise
    if (
        stat.S_IMODE(manifest_stat.st_mode) & 0o077
        or stat.S_IMODE(sidecar_stat.st_mode) & 0o077
        or (hasattr(os, "getuid") and (manifest_stat.st_uid != os.getuid() or sidecar_stat.st_uid != os.getuid()))
    ):
        raise SnapshotError("snapshot manifest permissions are broader than owner-only")
    try:
        manifest = json.loads(manifest_bytes)
    except (json.JSONDecodeError, UnicodeDecodeError):
        raise SnapshotError("snapshot manifest is invalid JSON") from None
    format_version = manifest.get("format_version") if isinstance(manifest, dict) else None
    if type(format_version) is not int or format_version not in {LEGACY_FORMAT_VERSION, FORMAT_VERSION}:
        raise SnapshotError("unsupported snapshot manifest version")
    if not isinstance(manifest.get("snapshot_id"), str) or not isinstance(manifest.get("created_at_utc"), str):
        raise SnapshotError("snapshot manifest is missing identity or creation metadata")
    verification = manifest.get("verification")
    if not isinstance(verification, dict):
        raise SnapshotError("snapshot verification metadata is missing")
    fingerprint_version = verification.get("source_fingerprint_version", 1)
    if type(fingerprint_version) is not int or fingerprint_version not in {1, SOURCE_FINGERPRINT_VERSION}:
        raise SnapshotError("snapshot source fingerprint version is unsupported")
    try:
        checksum = sidecar_bytes.decode("ascii", "strict").split()
    except (OSError, UnicodeDecodeError):
        raise SnapshotError("snapshot manifest checksum file is invalid") from None
    if len(checksum) != 2 or checksum[1] != "manifest.json" or checksum[0] != _sha256(manifest_bytes):
        raise SnapshotError("snapshot manifest checksum mismatch")
    if not allow_incomplete:
        if any((snapshot / name).exists() or (snapshot / name).is_symlink() for name in ("INCOMPLETE", "failure.json")) or verification.get("state") != "verified":
            raise SnapshotError("snapshot is incomplete or has not passed recovery rehearsal")
        if manifest["snapshot_id"] != snapshot.name:
            raise SnapshotError("snapshot identifier does not match its published directory")
        if verification.get("rehearsal") != "passed":
            raise SnapshotError("snapshot recovery rehearsal is not recorded as passed")
    repository_identity = manifest.get("repository_identity")
    if not isinstance(repository_identity, dict):
        raise SnapshotError("repository identity metadata is missing")
    if not isinstance(repository_identity.get("worktree_root"), str) or not isinstance(repository_identity.get("common_git_dir"), str):
        raise SnapshotError("repository identity paths are invalid")
    head_pattern = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")
    if not isinstance(repository_identity.get("head"), str) or not head_pattern.fullmatch(repository_identity["head"]):
        raise SnapshotError("repository HEAD identity is invalid")
    if repository_identity.get("branch") is not None and not isinstance(repository_identity.get("branch"), str):
        raise SnapshotError("repository branch identity is invalid")
    if repository_identity.get("branch") is not None:
        _validate_branch_name(repository_identity["branch"], snapshot)
    recovery_scope = manifest.get("recovery_scope")
    if not isinstance(recovery_scope, dict) or not all(
        isinstance(recovery_scope.get(field), list) and all(isinstance(value, str) for value in recovery_scope[field])
        for field in ("included", "excluded")
    ) or not isinstance(recovery_scope.get("consistency"), str):
        raise SnapshotError("recovery scope metadata is missing")
    artifact_records = manifest.get("artifacts")
    if not isinstance(artifact_records, list):
        raise SnapshotError("manifest artifact inventory is missing")
    expected: dict[str, dict[str, Any]] = {}
    for record in artifact_records:
        if not isinstance(record, dict) or not isinstance(record.get("path"), str):
            raise SnapshotError("manifest has an invalid artifact entry")
        rel = record["path"]
        if rel in expected:
            raise SnapshotError("manifest has duplicate artifact paths")
        if not isinstance(record.get("size"), int) or record["size"] < 0:
            raise SnapshotError("manifest has an invalid artifact size")
        if not isinstance(record.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", record["sha256"]):
            raise SnapshotError("manifest has an invalid artifact digest")
        expected[rel] = record
        _safe_artifact_path(snapshot, rel)
        digest, size, artifact_stat = _hash_artifact(snapshot, rel)
        if stat.S_IMODE(artifact_stat.st_mode) & 0o077 or (hasattr(os, "getuid") and artifact_stat.st_uid != os.getuid()):
            raise SnapshotError("snapshot artifact permissions are broader than owner-only")
        if digest != record["sha256"] or size != record["size"]:
            raise SnapshotError("snapshot artifact digest or size mismatch")
    actual = {item["path"] for item in _artifact_inventory(snapshot)}
    if actual != set(expected):
        raise SnapshotError("snapshot contains missing or unreferenced artifacts")
    worktrees = manifest.get("worktrees")
    if not isinstance(worktrees, list) or not worktrees:
        raise SnapshotError("manifest worktree inventory is missing")
    if format_version == FORMAT_VERSION:
        replay_config = manifest.get("replay_config")
        if not isinstance(replay_config, dict) or replay_config != worktrees[0].get("replay_config"):
            raise SnapshotError("repository Git replay configuration conflicts with its worktrees")
        if any(item.get("replay_config") != replay_config for item in worktrees):
            raise SnapshotError("worktrees have conflicting Git replay configurations")
    seen_source_paths = set()
    for ordinal, worktree in enumerate(worktrees):
        if not isinstance(worktree, dict) or worktree.get("ordinal") != ordinal:
            raise SnapshotError("manifest worktree ordering is invalid")
        source_path = worktree.get("source_path")
        if not isinstance(source_path, str) or not Path(source_path).is_absolute() or source_path in seen_source_paths:
            raise SnapshotError("manifest worktree path is invalid or duplicated")
        seen_source_paths.add(source_path)
        if format_version == FORMAT_VERSION:
            gitdir_path = worktree.get("gitdir_path")
            if not isinstance(gitdir_path, str) or not Path(gitdir_path).is_absolute():
                raise SnapshotError("worktree Git directory identity is invalid")
            replay_config = worktree.get("replay_config")
            if not isinstance(replay_config, dict) or set(replay_config) != set(REPLAY_CONFIG_VALUES):
                raise SnapshotError("safe Git replay configuration is missing or invalid")
            for key, allowed in REPLAY_CONFIG_VALUES.items():
                value = replay_config.get(key)
                if value is not None and (not isinstance(value, str) or value not in allowed):
                    raise SnapshotError("safe Git replay configuration contains an unsupported value")
        if not isinstance(worktree.get("head"), str) or not head_pattern.fullmatch(worktree["head"]):
            raise SnapshotError("worktree HEAD identity is invalid")
        if worktree.get("branch") is not None and not isinstance(worktree.get("branch"), str):
            raise SnapshotError("worktree branch identity is invalid")
        if worktree.get("branch") is not None:
            _validate_branch_name(worktree["branch"], snapshot)
        if type(worktree.get("index_mode")) is not int or worktree["index_mode"] < 0 or worktree["index_mode"] > 0o777:
            raise SnapshotError("worktree index mode is invalid")
        referenced_hashes = (
            ("status_artifact", "status_sha256"),
            ("index_entries_artifact", "index_entries_sha256"),
            ("index_artifact", "index_sha256"),
            ("staged_patch_artifact", "staged_patch_sha256"),
            ("unstaged_patch_artifact", "unstaged_patch_sha256"),
        )
        if format_version == FORMAT_VERSION:
            referenced_hashes += (("index_flags_artifact", "index_flags_sha256"),)
        for artifact_key, digest_key in referenced_hashes:
            reference = worktree.get(artifact_key)
            if not isinstance(reference, str) or reference not in expected:
                raise SnapshotError("worktree references an unlisted required artifact")
            digest = worktree.get(digest_key)
            if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest) or digest != expected[reference]["sha256"]:
                raise SnapshotError("worktree artifact digest reference is invalid")
        shared_reference = worktree.get("shared_index_artifact")
        if shared_reference is not None:
            shared_name = worktree.get("shared_index_name")
            if (
                not isinstance(shared_reference, str) or shared_reference not in expected
                or not isinstance(shared_name, str)
                or not re.fullmatch(r"sharedindex\.[0-9a-f]+", shared_name)
            ):
                raise SnapshotError("worktree shared index artifact reference is invalid")
            if worktree.get("shared_index_sha256") != expected[shared_reference]["sha256"]:
                raise SnapshotError("worktree shared index digest reference is invalid")
        elif worktree.get("shared_index_name") is not None or worktree.get("shared_index_sha256") is not None:
            raise SnapshotError("worktree shared index metadata is inconsistent")
        if format_version == FORMAT_VERSION:
            tracked_entries = worktree.get("tracked")
            if not isinstance(tracked_entries, list):
                raise SnapshotError("tracked physical-content inventory is missing")
            tracked_paths: set[bytes] = set()
            for entry in tracked_entries:
                if not isinstance(entry, dict):
                    raise SnapshotError("tracked physical-content entry is invalid")
                raw_path = _path_bytes(entry.get("path_b64"))
                if raw_path in tracked_paths:
                    raise SnapshotError("tracked physical-content paths are duplicated")
                tracked_paths.add(raw_path)
                entry_type = entry.get("type")
                if entry_type not in {"regular", "symlink", "missing"}:
                    raise SnapshotError("tracked physical-content type is unsupported")
                if entry_type == "missing":
                    if any(entry.get(key) is not None for key in ("mode", "size", "sha256", "artifact")):
                        raise SnapshotError("missing tracked path metadata is inconsistent")
                    if type(entry.get("apply_physical_state")) is not bool:
                        raise SnapshotError("missing tracked physical-state instruction is invalid")
                    continue
                if type(entry.get("mode")) is not int or not 0 <= entry["mode"] <= 0o777:
                    raise SnapshotError("tracked physical-content mode is invalid")
                if type(entry.get("size")) is not int or entry["size"] < 0:
                    raise SnapshotError("tracked physical-content size is invalid")
                if not isinstance(entry.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]):
                    raise SnapshotError("tracked physical-content digest is invalid")
                artifact = entry.get("artifact")
                apply_physical_state = entry.get("apply_physical_state")
                if type(apply_physical_state) is not bool:
                    raise SnapshotError("tracked physical-state instruction is invalid")
                if not apply_physical_state and artifact is not None:
                    raise SnapshotError("unexpected tracked payload artifact is not bound to a recovery instruction")
                if apply_physical_state and entry_type == "symlink" and artifact is None:
                    raise SnapshotError("tracked symbolic-link recovery payload is missing")
                if artifact is not None:
                    if not isinstance(artifact, str) or artifact not in expected:
                        raise SnapshotError("tracked physical-content payload is not listed")
                    payload_digest, payload_size, _ = _hash_artifact(snapshot, artifact)
                    if payload_digest != entry["sha256"] or payload_size != entry["size"]:
                        raise SnapshotError("tracked physical-content payload digest or size mismatch")
            index_records = _read_artifact(snapshot, worktree["index_entries_artifact"])
            index_paths = set()
            for raw_record in (item for item in index_records.split(b"\0") if item):
                _metadata, separator, raw_path = raw_record.partition(b"\t")
                if not separator:
                    raise SnapshotError("semantic index artifact is malformed")
                _safe_relative_bytes(raw_path)
                index_paths.add(raw_path)
            if tracked_paths != index_paths:
                raise SnapshotError("tracked physical inventory does not cover the semantic index")
        entries = worktree.get("untracked")
        if not isinstance(entries, list):
            raise SnapshotError("worktree untracked inventory is invalid")
        paths = set()
        for entry in entries:
            if not isinstance(entry, dict):
                raise SnapshotError("untracked entry is invalid")
            raw_path = _path_bytes(entry.get("path_b64"))
            if raw_path in paths:
                raise SnapshotError("worktree has duplicate untracked paths")
            paths.add(raw_path)
            if entry.get("type") not in {"regular", "symlink"}:
                raise SnapshotError("worktree contains an unsupported untracked file type")
            if type(entry.get("mode")) is not int or entry["mode"] < 0 or entry["mode"] > 0o777:
                raise SnapshotError("untracked entry mode is invalid")
            if type(entry.get("size")) is not int or entry["size"] < 0:
                raise SnapshotError("untracked entry size is invalid")
            if not isinstance(entry.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]):
                raise SnapshotError("untracked content digest is invalid")
            artifact = entry.get("artifact")
            if not isinstance(artifact, str) or artifact not in expected:
                raise SnapshotError("untracked entry has no recoverable content artifact")
            digest, size, _ = _hash_artifact(snapshot, artifact)
            if digest != entry.get("sha256") or size != entry["size"]:
                raise SnapshotError("untracked content digest or size mismatch")
    bundle_ref = manifest.get("repository_bundle_artifact")
    if not isinstance(bundle_ref, str) or bundle_ref not in expected:
        raise SnapshotError("repository bundle artifact is missing")
    _safe_artifact_path(snapshot, bundle_ref)
    if _hash_artifact(snapshot, bundle_ref)[0] != manifest.get("repository_bundle_sha256"):
        raise SnapshotError("repository bundle digest mismatch")
    refs_ref = manifest.get("repository_refs_artifact")
    if not isinstance(refs_ref, str) or refs_ref not in expected or _hash_artifact(snapshot, refs_ref)[0] != manifest.get("repository_refs_sha256"):
        raise SnapshotError("repository refs artifact is missing or corrupt")
    if format_version == FORMAT_VERSION:
        references = manifest.get("references")
        if not isinstance(references, list):
            raise SnapshotError("exact Git reference inventory is missing")
        raw_state = _read_artifact(snapshot, refs_ref)
        reference_bytes = _reference_artifact_bytes(raw_state)
        parsed_references = _parse_reference_records(reference_bytes)
        if references != parsed_references:
            raise SnapshotError("Git reference manifest conflicts with the preserved reference artifact")
        fingerprint = verification.get("source_fingerprint_sha256")
        if not isinstance(fingerprint, str) or not re.fullmatch(r"[0-9a-f]{64}", fingerprint):
            raise SnapshotError("current-source fingerprint is missing or invalid")
    for field in ("bundle_heads_artifact", "bundle_verification_artifact"):
        reference = manifest.get(field)
        if not isinstance(reference, str) or reference not in expected:
            raise SnapshotError("repository bundle verification evidence is missing")
    bundle_path = _safe_artifact_path(snapshot, bundle_ref)
    _verify_bundle(bundle_path)
    report_ref = manifest.get("rehearsal_report_artifact")
    if report_ref is not None and not isinstance(report_ref, str):
        raise SnapshotError("recovery rehearsal artifact reference is invalid")
    if not allow_incomplete and (not isinstance(report_ref, str) or report_ref not in expected or not verification.get("rehearsal_report_sha256")):
        raise SnapshotError("recovery rehearsal evidence is missing")
    if report_ref in expected:
        try:
            report = json.loads(_read_artifact(snapshot, report_ref).decode("utf-8", "strict"))
        except (OSError, json.JSONDecodeError, UnicodeDecodeError):
            raise SnapshotError("recovery rehearsal report is invalid") from None
        if not isinstance(report, dict) or report.get("status") != "passed":
            raise SnapshotError("recovery rehearsal report is invalid")
        if _hash_artifact(snapshot, report_ref)[0] != verification.get("rehearsal_report_sha256"):
            raise SnapshotError("recovery rehearsal report digest mismatch")
    if type(verification.get("artifact_count")) is not int or verification["artifact_count"] != len(expected):
        raise SnapshotError("manifest artifact count mismatch")
    return manifest


def _safe_recovery_destination(root: Path, raw_relative: bytes) -> Path:
    _safe_relative_bytes(raw_relative)
    components = raw_relative.split(b"/")
    current = root
    for component in components[:-1]:
        current = current / os.fsdecode(component)
        if current.exists() or current.is_symlink():
            info = os.lstat(current)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
                raise SnapshotError("untracked parent path conflicts with a file or symbolic link")
        else:
            current.mkdir(mode=0o700)
    target = current / os.fsdecode(components[-1])
    effective_root = root.resolve(strict=True)
    effective_target = target.resolve(strict=False)
    if effective_target != effective_root and not effective_target.is_relative_to(effective_root):
        raise SnapshotError("untracked path escapes the rehearsal destination")
    return target


def _restore_symbolic_link(payload: bytes, target: Path, mode: int) -> None:
    try:
        os.symlink(os.fsdecode(payload), target)
        if stat.S_IMODE(os.lstat(target).st_mode) != mode:
            if not hasattr(os, "lchmod"):
                raise SnapshotError("host cannot restore the symbolic-link mode")
            # A different umask changes link mode on Darwin. Never chmod the link target.
            os.lchmod(target, mode)
    except OSError as error:
        raise SnapshotError(f"could not restore symbolic link ({error.errno})") from None


def _write_untracked(snapshot: Path, record: dict[str, Any], destination: Path) -> None:
    for entry in record["untracked"]:
        raw_path = _path_bytes(entry["path_b64"])
        target = _safe_recovery_destination(destination, raw_path)
        if target.exists() or target.is_symlink():
            raise SnapshotError("untracked recovery path collides with tracked content")
        if entry["type"] == "regular":
            _copy_artifact_to_file(snapshot, entry["artifact"], target, entry["mode"], entry)
        else:
            content = _read_artifact(snapshot, entry["artifact"])
            if len(content) != entry["size"] or _sha256(content) != entry["sha256"]:
                raise SnapshotError("symbolic-link payload digest or size mismatch")
            _restore_symbolic_link(content, target, entry["mode"])


def _copy_artifact_to_file(
    snapshot: Path, artifact: str, destination: Path, mode: int, expected: dict[str, Any],
) -> None:
    parent = destination.parent
    if not parent.is_dir() or stat.S_ISLNK(os.lstat(parent).st_mode):
        raise SnapshotError("recovery file parent is not a real directory")
    temporary = parent / f".recovery-payload-{uuid.uuid4().hex}"
    source_fd, before = _open_artifact(snapshot, artifact)
    digest = hashlib.sha256()
    size = 0
    try:
        output_fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            while chunk := os.read(source_fd, 1024 * 1024):
                digest.update(chunk)
                size += len(chunk)
                view = memoryview(chunk)
                while view:
                    written = os.write(output_fd, view)
                    if written <= 0:
                        raise SnapshotError("recovery payload write made no progress")
                    view = view[written:]
            os.fsync(output_fd)
            os.fchmod(output_fd, mode)
        finally:
            os.close(output_fd)
        after = os.fstat(source_fd)
        if _file_identity(before) != _file_identity(after):
            raise SnapshotError("snapshot payload changed during recovery")
        if digest.hexdigest() != expected["sha256"] or size != expected["size"]:
            raise SnapshotError("recovery payload digest or size mismatch")
        os.replace(temporary, destination)
    except OSError as error:
        raise SnapshotError(f"could not restore recovery file ({error.errno})") from None
    finally:
        os.close(source_fd)
        if temporary.exists() or temporary.is_symlink():
            temporary.unlink()


def _apply_patch(destination: Path, patch: bytes, *, staged: bool) -> None:
    if not patch:
        return
    arguments = ["apply", "--binary", "--whitespace=nowarn"]
    if staged:
        arguments.append("--index")
    _run_git(arguments + ["-"], cwd=destination, input_bytes=patch, isolate_config=True)


def _path_overlaps(first: Path, second: Path) -> bool:
    return first == second or first.is_relative_to(second) or second.is_relative_to(first)


def _configured_protected_roots() -> list[Path]:
    roots = []
    for key in ("BYSTORE_EVIDENCE_ROOT", "BYSTORE_RECOVERY_SNAPSHOT_ROOT"):
        value = os.environ.get(key)
        if value:
            roots.append(Path(value).expanduser().resolve(strict=False))
    return roots


def _planned_recovery_destinations(
    destination: Path, worktrees: list[dict[str, Any]], manifest: dict[str, Any], snapshot: Path,
) -> list[Path]:
    primary = _absolute_without_symlink_components(destination, allow_missing=True)
    plans = [primary]
    plans.extend(primary.parent / f"{primary.name}-worktree-{ordinal:03d}" for ordinal in range(1, len(worktrees)))
    plans = [_absolute_without_symlink_components(path, allow_missing=True) for path in plans]
    if len(set(plans)) != len(plans):
        raise SnapshotError("recovery destination plan contains duplicate paths")
    for path in plans:
        try:
            os.lstat(path)
        except FileNotFoundError:
            pass
        except OSError as error:
            raise SnapshotError(f"recovery destination cannot be inspected ({error.errno})") from None
        else:
            raise SnapshotError("recovery destination already exists")

    repository_identity = manifest.get("repository_identity", {})
    protected = [Path(snapshot).resolve(strict=True)]
    for worktree in worktrees:
        for field in ("source_path", "gitdir_path"):
            value = worktree.get(field)
            if isinstance(value, str) and Path(value).is_absolute():
                protected.append(Path(value).resolve(strict=False))
    common_dir = repository_identity.get("common_git_dir")
    if isinstance(common_dir, str) and Path(common_dir).is_absolute():
        protected.append(Path(common_dir).resolve(strict=False))
    protected.extend(_configured_protected_roots())
    for path in plans:
        if any(_path_overlaps(path, root) for root in protected):
            raise SnapshotError("recovery destination overlaps an active worktree, Git directory, snapshot or protected evidence root")
    for index, path in enumerate(plans):
        for other in plans[index + 1:]:
            if _path_overlaps(path, other):
                raise SnapshotError("recovery destination plan contains overlapping paths")
    return plans


def _open_directory_tree(path: Path, *, create_missing: bool) -> int:
    absolute = _absolute_without_symlink_components(path, allow_missing=create_missing)
    if os.open not in os.supports_dir_fd or os.mkdir not in os.supports_dir_fd:
        raise SnapshotError("descriptor-relative recovery directory operations are unavailable")
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(os.fsencode(absolute.anchor), flags)
        for component in absolute.parts[1:]:
            try:
                child = os.open(os.fsencode(component), flags, dir_fd=descriptor)
            except FileNotFoundError:
                if not create_missing:
                    raise SnapshotError("recovery destination parent is unavailable") from None
                try:
                    os.mkdir(os.fsencode(component), 0o700, dir_fd=descriptor)
                except FileExistsError:
                    pass
                child = os.open(os.fsencode(component), flags, dir_fd=descriptor)
            info = os.fstat(child)
            if not stat.S_ISDIR(info.st_mode):
                os.close(child)
                raise SnapshotError("recovery destination parent is not a real directory")
            os.close(descriptor)
            descriptor = child
        return descriptor
    except SnapshotError:
        if "descriptor" in locals():
            os.close(descriptor)
        raise
    except OSError as error:
        if "descriptor" in locals():
            os.close(descriptor)
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise SnapshotError("symbolic link or non-directory in recovery destination path") from None
        raise SnapshotError(f"could not open recovery destination parent ({error.errno})") from None


def _create_private_empty_directory(path: Path, *, create_missing_parents: bool = True) -> tuple[int, int]:
    parent_descriptor = _open_directory_tree(path.parent, create_missing=create_missing_parents)
    created = False
    complete = False
    created_identity: tuple[int, int] | None = None
    child_descriptor = None
    try:
        os.mkdir(os.fsencode(path.name), 0o700, dir_fd=parent_descriptor)
        created = True
        created_info = os.stat(path.name, dir_fd=parent_descriptor, follow_symlinks=False)
        if stat.S_ISDIR(created_info.st_mode):
            created_identity = (created_info.st_dev, created_info.st_ino)
        child_descriptor = os.open(
            os.fsencode(path.name),
            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
            dir_fd=parent_descriptor,
        )
        os.fchmod(child_descriptor, 0o700)
        info = os.fstat(child_descriptor)
        path_info = os.stat(path.name, dir_fd=parent_descriptor, follow_symlinks=False)
        if (
            not stat.S_ISDIR(info.st_mode) or not stat.S_ISDIR(path_info.st_mode)
            or (info.st_dev, info.st_ino) != (path_info.st_dev, path_info.st_ino)
            or stat.S_IMODE(info.st_mode) != 0o700
            or (hasattr(os, "getuid") and info.st_uid != os.getuid())
        ):
            raise SnapshotError("recovery directory is not owner-only")
        complete = True
        return info.st_dev, info.st_ino
    except SnapshotError:
        raise
    except OSError as error:
        if error.errno == errno.EEXIST:
            raise SnapshotError("recovery destination already exists") from None
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise SnapshotError("recovery destination was substituted with a symbolic link") from None
        raise SnapshotError(f"could not create private recovery directory ({error.errno})") from None
    finally:
        if child_descriptor is not None:
            os.close(child_descriptor)
        if created and not complete:
            try:
                current = os.stat(path.name, dir_fd=parent_descriptor, follow_symlinks=False)
                if (
                    stat.S_ISDIR(current.st_mode)
                    and (current.st_dev, current.st_ino) == created_identity
                ):
                    os.rmdir(os.fsencode(path.name), dir_fd=parent_descriptor)
            except OSError:
                pass
        os.close(parent_descriptor)


def _rename_directory_exclusive(
    parent: Path,
    source_name: str,
    destination_name: str,
    expected_identity: tuple[int, int],
) -> None:
    if (
        not source_name or not destination_name
        or "/" in source_name or "/" in destination_name
        or source_name in {".", ".."} or destination_name in {".", ".."}
    ):
        raise SnapshotError("snapshot publication contains an invalid directory name")
    parent_descriptor = _open_directory_tree(parent, create_missing=False)
    try:
        source_info = os.stat(source_name, dir_fd=parent_descriptor, follow_symlinks=False)
        if (
            not stat.S_ISDIR(source_info.st_mode)
            or (source_info.st_dev, source_info.st_ino) != expected_identity
            or stat.S_IMODE(source_info.st_mode) != 0o700
        ):
            raise SnapshotError("snapshot staging directory changed before publication")
        try:
            os.stat(destination_name, dir_fd=parent_descriptor, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise SnapshotError("snapshot destination already exists")

        library = ctypes.CDLL(None, use_errno=True)
        if sys.platform == "darwin":
            rename_exclusive = getattr(library, "renameatx_np", None)
            if rename_exclusive is None:
                raise SnapshotError("exclusive snapshot publication is unavailable")
            rename_exclusive.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            rename_exclusive.restype = ctypes.c_int
            result = rename_exclusive(
                parent_descriptor, os.fsencode(source_name),
                parent_descriptor, os.fsencode(destination_name), DARWIN_RENAME_EXCL,
            )
        elif sys.platform.startswith("linux"):
            rename_exclusive = getattr(library, "renameat2", None)
            if rename_exclusive is None:
                raise SnapshotError("exclusive snapshot publication is unavailable")
            rename_exclusive.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            rename_exclusive.restype = ctypes.c_int
            result = rename_exclusive(
                parent_descriptor, os.fsencode(source_name),
                parent_descriptor, os.fsencode(destination_name), LINUX_RENAME_NOREPLACE,
            )
        else:
            raise SnapshotError("exclusive snapshot publication is unsupported on this platform")
        if result != 0:
            error_number = ctypes.get_errno()
            if error_number == errno.EEXIST:
                raise SnapshotError("snapshot destination already exists")
            if error_number in (errno.ELOOP, errno.ENOTDIR):
                raise SnapshotError("snapshot publication path changed unexpectedly")
            raise SnapshotError(f"snapshot publication failed ({error_number})")
    except SnapshotError:
        raise
    except OSError as error:
        if error.errno == errno.ENOENT:
            raise SnapshotError("snapshot staging directory disappeared before publication") from None
        raise SnapshotError(f"snapshot publication failed ({error.errno})") from None
    finally:
        os.close(parent_descriptor)


def _matches_directory_identity(path: Path, identity: tuple[int, int] | None) -> bool:
    if identity is None:
        return False
    try:
        info = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISDIR(info.st_mode) and (info.st_dev, info.st_ino) == identity


def _reference_records(repository: Path) -> list[dict[str, str | None]]:
    return _parse_reference_records(_reference_inventory_bytes(repository))


def _delete_reference(repository: Path, record: dict[str, str | None]) -> None:
    if record["symbolic_target"] is not None:
        _run_git(["symbolic-ref", "--delete", str(record["name"])], cwd=repository, isolate_config=True)
    else:
        _run_git(["update-ref", "--no-deref", "-d", str(record["name"])], cwd=repository, isolate_config=True)


def _restore_reference_inventory(repository: Path, expected: list[dict[str, str | None]], worktrees: list[dict[str, Any]]) -> None:
    object_ids = {record["object_id"] for record in expected if record["symbolic_target"] is None}
    object_ids.update(record["head"] for record in worktrees)
    for object_id in object_ids:
        if not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", object_id):
            raise SnapshotError("snapshot contains an invalid required object identity")
        _run_git(["cat-file", "-e", f"{object_id}^{{object}}"], cwd=repository, isolate_config=True)

    current = _reference_records(repository)
    expected_by_name = {str(record["name"]): record for record in expected}
    current_by_name = {str(record["name"]): record for record in current}
    for name, record in current_by_name.items():
        if name not in expected_by_name:
            _delete_reference(repository, record)

    current_by_name = {str(record["name"]): record for record in _reference_records(repository)}
    for record in expected:
        name = str(record["name"])
        if record["symbolic_target"] is not None:
            continue
        existing = current_by_name.get(name)
        if existing is not None and existing["symbolic_target"] is not None:
            _delete_reference(repository, existing)
            existing = None
        if existing is None or existing["object_id"] != record["object_id"]:
            _run_git(
                ["update-ref", "--no-deref", name, str(record["object_id"])],
                cwd=repository, isolate_config=True,
            )

    current_by_name = {str(record["name"]): record for record in _reference_records(repository)}
    for record in expected:
        name = str(record["name"])
        target = record["symbolic_target"]
        if target is None:
            continue
        existing = current_by_name.get(name)
        if existing is not None and existing["symbolic_target"] is None:
            _delete_reference(repository, existing)
            existing = None
        if existing is None or existing["symbolic_target"] != target:
            if existing is not None:
                _delete_reference(repository, existing)
            _run_git(["symbolic-ref", name, str(target)], cwd=repository, isolate_config=True)

    if _reference_records(repository) != expected:
        raise SnapshotError("recovered Git references do not match the original inventory")


def _tracked_state_matches(expected: dict[str, Any], actual: dict[str, Any]) -> bool:
    return all(expected.get(key) == actual.get(key) for key in ("type", "mode", "size", "sha256"))


def _apply_tracked_physical_state(snapshot: Path, entry: dict[str, Any], destination: Path) -> None:
    raw_path = _path_bytes(entry["path_b64"])
    target = _safe_recovery_destination(destination, raw_path)
    apply_state = entry.get("apply_physical_state", False)
    if not apply_state:
        return
    entry_type = entry["type"]
    try:
        current = os.lstat(target)
    except FileNotFoundError:
        current = None
    if entry_type == "missing":
        if current is not None:
            if not (stat.S_ISREG(current.st_mode) or stat.S_ISLNK(current.st_mode)):
                raise SnapshotError("tracked missing path conflicts with an unsupported recovered filesystem object")
            os.unlink(target)
        return
    if entry_type == "regular":
        artifact = entry.get("artifact")
        if artifact is not None:
            _copy_artifact_to_file(snapshot, artifact, target, entry["mode"], entry)
            return
        if current is None or not stat.S_ISREG(current.st_mode):
            raise SnapshotError("tracked physical state requires a regular-file payload")
        os.chmod(target, entry["mode"], follow_symlinks=False)
        return
    artifact = entry.get("artifact")
    if not isinstance(artifact, str):
        raise SnapshotError("tracked symbolic-link physical state has no target payload")
    if current is not None:
        if not (stat.S_ISREG(current.st_mode) or stat.S_ISLNK(current.st_mode)):
            raise SnapshotError("tracked symbolic link conflicts with an unsupported recovered filesystem object")
        os.unlink(target)
    content = _read_artifact(snapshot, artifact)
    if len(content) != entry["size"] or _sha256(content) != entry["sha256"]:
        raise SnapshotError("tracked symbolic-link payload digest or size mismatch")
    _restore_symbolic_link(content, target, entry["mode"])


def _replay_snapshot_into(
    snapshot: Path, manifest: dict[str, Any], planned: list[Path], *, allow_tracked_mismatches: bool = False,
    created_identities: list[tuple[int, int]], fault_hook: FaultHook | None = None,
) -> dict[str, Any]:
    worktrees = manifest["worktrees"]
    for path in planned:
        created_identities.append(_create_private_empty_directory(path))
    _call_hook(fault_hook, "after_private_destination_creation", planned[0] if planned else None)
    first = worktrees[0]
    bundle = _safe_artifact_path(snapshot, manifest["repository_bundle_artifact"])
    expected_references = manifest.get("references") if manifest.get("format_version") == FORMAT_VERSION else None
    clone_options = ["clone", "--quiet", "--template", os.devnull]
    if first.get("branch"):
        _run_git(
            clone_options + ["--branch", first["branch"], str(bundle), str(planned[0])],
            isolate_config=True,
        )
    else:
        _run_git(
            clone_options + ["--no-checkout", str(bundle), str(planned[0])],
            isolate_config=True,
        )
        _run_git(["checkout", "--quiet", "--detach", first["head"]], cwd=planned[0], isolate_config=True)
    if stat.S_IMODE(os.lstat(planned[0]).st_mode) != 0o700:
        os.chmod(planned[0], 0o700)
    replay_config = manifest.get("replay_config") if manifest.get("format_version") == FORMAT_VERSION else None
    if replay_config is not None:
        for key, value in replay_config.items():
            if value is not None:
                _run_git(["config", "--local", "--replace-all", key, value], cwd=planned[0], isolate_config=True)
    results = []
    worktree_paths = []
    tracked_mismatches = []
    for ordinal, record in enumerate(worktrees):
        worktree_path = planned[ordinal]
        worktree_paths.append(worktree_path)
        if ordinal > 0:
            branch = record.get("branch")
            if branch:
                _run_git(
                    ["worktree", "add", "--quiet", "--force", "--", str(worktree_path), branch],
                    cwd=planned[0], isolate_config=True,
                )
            else:
                _run_git(
                    ["worktree", "add", "--quiet", "--force", "--detach", str(worktree_path), record["head"]],
                    cwd=planned[0], isolate_config=True,
                )
        os.chmod(worktree_path, 0o700)
        if _git(worktree_path, "rev-parse", "HEAD", isolate_config=True).decode().strip() != record["head"]:
            raise SnapshotError("rehearsed worktree HEAD differs")
        staged = _read_artifact(snapshot, record["staged_patch_artifact"])
        unstaged = _read_artifact(snapshot, record["unstaged_patch_artifact"])
        _apply_patch(worktree_path, staged, staged=True)
        _apply_patch(worktree_path, unstaged, staged=False)
        _write_untracked(snapshot, record, worktree_path)
        index = Path(_git(worktree_path, "rev-parse", "--path-format=absolute", "--git-path", "index", isolate_config=True).decode().strip())
        index_content = _read_artifact(snapshot, record["index_artifact"])
        index.write_bytes(index_content)
        os.chmod(index, record["index_mode"])
        if record.get("shared_index_artifact"):
            common_dir = Path(_git(worktree_path, "rev-parse", "--path-format=absolute", "--git-common-dir", isolate_config=True).decode().strip())
            (common_dir / record["shared_index_name"]).write_bytes(_read_artifact(snapshot, record["shared_index_artifact"]))
        # Check raw bytes before a Git read can refresh stat-cache extensions.
        if _sha256(index.read_bytes()) != record["index_sha256"]:
            raise SnapshotError("rehearsed raw index did not restore exactly")
        entries = _git(worktree_path, "ls-files", "--stage", "--full-name", "-z", isolate_config=True)
        if _sha256(entries) != record["index_entries_sha256"]:
            raise SnapshotError("rehearsed semantic index differs")
        if manifest.get("format_version") == FORMAT_VERSION:
            flags = _git(worktree_path, "ls-files", "-v", "-z", isolate_config=True)
            if _sha256(flags) != record["index_flags_sha256"]:
                raise SnapshotError("rehearsed index flags differ")
        worktree_mismatches = []
        for tracked in record.get("tracked", []):
            raw_path = _path_bytes(tracked["path_b64"])
            actual = _read_relative_state(worktree_path, raw_path)
            if tracked.get("apply_physical_state"):
                _apply_tracked_physical_state(snapshot, tracked, worktree_path)
                actual = _read_relative_state(worktree_path, raw_path)
            if not _tracked_state_matches(tracked, actual):
                mismatch = {"ordinal": ordinal, "path_b64": tracked["path_b64"], "actual": actual}
                worktree_mismatches.append(mismatch)
                tracked_mismatches.append(mismatch)
        if worktree_mismatches and allow_tracked_mismatches:
            results.append({"ordinal": ordinal, "head": record["head"], "result": "tracked-content-probe"})
            continue
        if worktree_mismatches:
            raise SnapshotError("rehearsed tracked physical contents differ")
        if _sha256(_git(worktree_path, "diff", *PATCH_OPTIONS, "--cached", "HEAD", isolate_config=True)) != record["staged_patch_sha256"]:
            raise SnapshotError("rehearsed staged state differs")
        if _sha256(_git(worktree_path, "diff", *PATCH_OPTIONS, isolate_config=True)) != record["unstaged_patch_sha256"]:
            raise SnapshotError("rehearsed unstaged state differs")
        untracked = _git(worktree_path, "ls-files", "--others", "--exclude-standard", "-z", isolate_config=True)
        expected_untracked = b"".join(_path_bytes(entry["path_b64"]) + b"\0" for entry in record["untracked"])
        if untracked != expected_untracked:
            raise SnapshotError("rehearsed untracked paths differ")
        status = _git(worktree_path, "status", "--porcelain=v1", "-z", "--untracked-files=all", isolate_config=True)
        saved_status = _read_artifact(snapshot, record["status_artifact"])
        if status != saved_status:
            raise SnapshotError("rehearsed Git status differs")
        for entry in record["untracked"]:
            raw_path = _path_bytes(entry["path_b64"])
            target = os.path.join(os.fsencode(worktree_path), raw_path)
            info = os.lstat(target)
            if stat.S_IMODE(info.st_mode) != entry["mode"]:
                raise SnapshotError("rehearsed untracked file mode differs")
            if entry["type"] == "regular":
                digest, size = _hash_file(Path(os.fsdecode(target)))
            else:
                link_target = os.readlink(target)
                link_bytes = link_target if isinstance(link_target, bytes) else os.fsencode(link_target)
                digest, size = _sha256(link_bytes), len(link_bytes)
            if digest != entry["sha256"] or size != entry["size"]:
                raise SnapshotError("rehearsed untracked content differs")
        results.append({
            "ordinal": ordinal, "head": record["head"], "branch": record.get("branch"),
            "index_sha256_before_git_reads": record["index_sha256"],
            "staged_patch_sha256": record["staged_patch_sha256"],
            "unstaged_patch_sha256": record["unstaged_patch_sha256"],
            "status_sha256": _sha256(status), "untracked_count": len(record["untracked"]),
            "result": "passed",
        })
    if expected_references is not None:
        remote = subprocess.run(
            ["git", "remote", "remove", "origin"], cwd=planned[0], env=_environment(isolate_config=True),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        if remote.returncode not in (0, 1):
            raise SnapshotError("rehearsal recovery remote could not be removed")
        _restore_reference_inventory(planned[0], expected_references, worktrees)
        for path, record in zip(worktree_paths, worktrees):
            if _git(path, "rev-parse", "HEAD", isolate_config=True).decode().strip() != record["head"]:
                raise SnapshotError("recovered reference update changed a worktree HEAD")
            branch_result = subprocess.run(
                ["git", "symbolic-ref", "-q", "--short", "HEAD"], cwd=path,
                env=_environment(isolate_config=True), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
            )
            branch = branch_result.stdout.decode().strip() if branch_result.returncode == 0 else None
            if branch != record.get("branch"):
                raise SnapshotError("recovered worktree branch identity differs")
    return {"status": "passed" if not tracked_mismatches else "tracked-content-mismatch", "worktrees": results,
            "tracked_mismatches": [{"ordinal": item["ordinal"], "path_b64": item["path_b64"]} for item in tracked_mismatches]}


def _remove_private_recovery_root(path: Path, parent: Path, identity: tuple[int, int]) -> None:
    if path.parent != parent:
        raise SnapshotError("refusing to remove a recovery path outside its private parent")
    parent_descriptor = _open_directory_tree(parent, create_missing=False)
    try:
        try:
            info = os.stat(path.name, dir_fd=parent_descriptor, follow_symlinks=False)
        except FileNotFoundError:
            return
        if (
            not stat.S_ISDIR(info.st_mode)
            or (info.st_dev, info.st_ino) != identity
            or stat.S_IMODE(info.st_mode) != 0o700
            or (hasattr(os, "getuid") and info.st_uid != os.getuid())
        ):
            raise SnapshotError("recovery directory changed identity or is no longer private")
        shutil.rmtree(path.name, dir_fd=parent_descriptor)
    finally:
        os.close(parent_descriptor)


def _replay_snapshot(
    snapshot: Path, manifest: dict[str, Any], destination: Path, *, allow_tracked_mismatches: bool = False,
    rehearsal_paths: list[Path] | None = None, destination_identities: list[tuple[int, int]] | None = None,
    fault_hook: FaultHook | None = None,
    cleanup_on_success: bool = False,
) -> dict[str, Any]:
    planned = _planned_recovery_destinations(destination, manifest["worktrees"], manifest, snapshot)
    _call_hook(fault_hook, "after_destination_preflight", planned[0] if planned else None)
    # Revalidate the complete plan after the hook and immediately before creating any destination.
    planned = _planned_recovery_destinations(destination, manifest["worktrees"], manifest, snapshot)
    if rehearsal_paths is not None:
        rehearsal_paths.extend(planned)
    created_identities: list[tuple[int, int]] = []
    try:
        result = _replay_snapshot_into(
            snapshot, manifest, planned, allow_tracked_mismatches=allow_tracked_mismatches,
            created_identities=created_identities, fault_hook=fault_hook,
        )
        if destination_identities is not None:
            destination_identities.extend(created_identities)
        if cleanup_on_success:
            for path, identity in reversed(list(zip(planned, created_identities))):
                _remove_private_recovery_root(path, path.parent, identity)
        return result
    except BaseException:
        for path, identity in reversed(list(zip(planned, created_identities))):
            try:
                _remove_private_recovery_root(path, path.parent, identity)
            except Exception:
                pass
        raise


def _verify_rehearsed_state(
    snapshot: Path, manifest: dict[str, Any], worktree_paths: list[Path],
) -> dict[str, Any]:
    if len(worktree_paths) != len(manifest["worktrees"]):
        raise SnapshotError("rehearsal worktree count differs from the snapshot")
    results = []
    expected_refs = manifest.get("references") if manifest.get("format_version") == FORMAT_VERSION else None
    for path, record in zip(worktree_paths, manifest["worktrees"]):
        if _git(path, "rev-parse", "HEAD", isolate_config=True).decode().strip() != record["head"]:
            raise SnapshotError("rehearsed worktree HEAD differs")
        branch_result = subprocess.run(
            ["git", "symbolic-ref", "-q", "--short", "HEAD"], cwd=path,
            env=_environment(isolate_config=True), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        branch = branch_result.stdout.decode().strip() if branch_result.returncode == 0 else None
        if branch != record.get("branch"):
            raise SnapshotError("rehearsed worktree branch identity differs")
        entries = _git(path, "ls-files", "--stage", "--full-name", "-z", isolate_config=True)
        if _sha256(entries) != record["index_entries_sha256"]:
            raise SnapshotError("rehearsed semantic index differs")
        if manifest.get("format_version") == FORMAT_VERSION:
            flags = _git(path, "ls-files", "-v", "-z", isolate_config=True)
            if _sha256(flags) != record["index_flags_sha256"]:
                raise SnapshotError("rehearsed index flags differ")
        for tracked in record.get("tracked", []):
            actual = _read_relative_state(path, _path_bytes(tracked["path_b64"]))
            if not _tracked_state_matches(tracked, actual):
                raise SnapshotError("rehearsed tracked physical contents differ")
        staged = _git(path, "diff", *PATCH_OPTIONS, "--cached", "HEAD", isolate_config=True)
        if _sha256(staged) != record["staged_patch_sha256"]:
            raise SnapshotError("rehearsed staged state differs")
        unstaged = _git(path, "diff", *PATCH_OPTIONS, isolate_config=True)
        if _sha256(unstaged) != record["unstaged_patch_sha256"]:
            raise SnapshotError("rehearsed unstaged state differs")
        untracked = _git(path, "ls-files", "--others", "--exclude-standard", "-z", isolate_config=True)
        expected_untracked = b"".join(_path_bytes(entry["path_b64"]) + b"\0" for entry in record["untracked"])
        if untracked != expected_untracked:
            raise SnapshotError("rehearsed untracked paths differ")
        for entry in record["untracked"]:
            actual = _read_relative_state(path, _path_bytes(entry["path_b64"]))
            if not _tracked_state_matches(entry, actual):
                raise SnapshotError("rehearsed untracked content differs")
        status = _git(path, "status", "--porcelain=v1", "-z", "--untracked-files=all", isolate_config=True)
        if status != _read_artifact(snapshot, record["status_artifact"]):
            raise SnapshotError("rehearsed Git status differs")
        results.append({
            "ordinal": record["ordinal"], "head": record["head"], "branch": record.get("branch"),
            "index_sha256_before_git_reads": record["index_sha256"],
            "staged_patch_sha256": record["staged_patch_sha256"],
            "unstaged_patch_sha256": record["unstaged_patch_sha256"],
            "status_sha256": _sha256(status), "untracked_count": len(record["untracked"]),
            "tracked_count": len(record.get("tracked", [])), "result": "passed",
        })
    if expected_refs is not None and _reference_records(worktree_paths[0]) != expected_refs:
        raise SnapshotError("recovered Git references do not match the original inventory")
    return {"status": "passed", "worktrees": results, "tracked_mismatches": []}


def _artifact_records(snapshot: Path) -> list[dict[str, Any]]:
    records = []
    for root, directories, files in os.walk(snapshot, followlinks=False):
        root_path = Path(root)
        directories.sort()
        for name in files:
            path = root_path / name
            relative = path.relative_to(snapshot).as_posix()
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
                raise SnapshotError("unsupported artifact filesystem object")
            if info.st_nlink != 1:
                raise SnapshotError("hard-linked snapshot artifacts are outside the recovery scope")
            if relative in {"manifest.json", "manifest.sha256", "INCOMPLETE", "failure.json"}:
                continue
            digest, size = _hash_file(path)
            records.append({"path": relative, "size": size, "sha256": digest})
    return sorted(records, key=lambda item: item["path"])


def _call_hook(hook: FaultHook | None, point: str, path: Path | None = None) -> None:
    if hook is not None:
        hook(point, path)


def create_snapshot(
    repository_path: Path,
    destination_path: Path,
    *,
    rehearsal_parent: Path | None = None,
    fault_hook: FaultHook | None = None,
    preserve_rehearsal: bool = False,
) -> dict[str, Any]:
    repository = _absolute_without_symlink_components(Path(repository_path), allow_missing=False)
    if not repository.is_dir() or _git(repository, "rev-parse", "--show-toplevel").decode().strip() != str(repository):
        raise SnapshotError("repository path is not a Git worktree root")
    worktree_records = _discover_worktrees(repository)
    source_roots = [
        _absolute_without_symlink_components(Path(str(item["path"])), allow_missing=False)
        for item in worktree_records
    ]
    destination = _absolute_without_symlink_components(Path(destination_path), allow_missing=True)
    parent = destination.parent
    if not parent.exists() or not parent.is_dir():
        raise SnapshotError("snapshot destination parent must already exist")
    try:
        os.lstat(destination)
    except FileNotFoundError:
        pass
    else:
        raise SnapshotError("snapshot destination already exists")
    if any(destination == root or destination.is_relative_to(root) for root in source_roots):
        raise SnapshotError("snapshot destination must be outside every active worktree")
    common_dir = Path(_git(repository, "rev-parse", "--path-format=absolute", "--git-common-dir").decode().strip())
    if _path_overlaps(destination, common_dir):
        raise SnapshotError("snapshot destination overlaps the active Git common directory")
    for key in ("BYSTORE_EVIDENCE_ROOT",):
        protected_value = os.environ.get(key)
        if protected_value and _path_overlaps(destination, Path(protected_value).expanduser().resolve(strict=False)):
            raise SnapshotError("snapshot destination overlaps protected evidence storage")
    configured_snapshot_root = os.environ.get("BYSTORE_RECOVERY_SNAPSHOT_ROOT")
    if configured_snapshot_root:
        snapshot_root = _absolute_without_symlink_components(Path(configured_snapshot_root), allow_missing=False)
        if destination == snapshot_root or not destination.is_relative_to(snapshot_root):
            raise SnapshotError("snapshot destination must be a new child of the configured recovery root")
    rehearsal_parent = _absolute_without_symlink_components(
        Path(rehearsal_parent or os.environ.get("BYSTORE_TASK_TMP_ROOT", tempfile.gettempdir())),
        allow_missing=False,
    )
    if not rehearsal_parent.is_dir() or any(rehearsal_parent == root or rehearsal_parent.is_relative_to(root) for root in source_roots):
        raise SnapshotError("rehearsal parent must be an existing directory outside active worktrees")
    probe_destination = rehearsal_parent / f"{destination.name}-probe-{uuid.uuid4().hex[:8]}"
    stage = parent / f".{destination.name}.incomplete-{uuid.uuid4().hex}"
    try:
        stage_identity = _create_private_empty_directory(stage, create_missing_parents=False)
    except SnapshotError:
        raise
    except OSError as error:
        raise SnapshotError(f"could not create incomplete snapshot directory ({error.errno})") from None
    marker = stage / "INCOMPLETE"
    probe_paths: list[Path] = []
    probe_identities: list[tuple[int, int]] = []
    successful = False
    try:
        _write_new(marker, b"Snapshot is not verified; do not use as a recovery baseline.\n")
        refs_before = _refs_state(repository)
        reference_records = _parse_reference_records(_reference_artifact_bytes(refs_before))
        discovered = _discover_worktrees(repository)
        if discovered != worktree_records:
            raise SnapshotError("linked worktree inventory changed before capture")
        states = [_capture_worktree(record, ordinal) for ordinal, record in enumerate(worktree_records)]
        signature_before = _signature(states, refs_before)
        _call_hook(fault_hook, "after_initial_capture", None)

        bundle_path = stage / "repository.bundle"
        bundle_heads = [record["head"] for record in worktree_records]
        _run_git(["-C", str(repository), "bundle", "create", str(bundle_path), "--all", *bundle_heads])
        os.chmod(bundle_path, 0o600)
        bundle_verification = _run_git(["bundle", "verify", str(bundle_path)], cwd=repository)
        refs_artifact = stage / "repository.refs.txt"
        _write_new(refs_artifact, refs_before)
        heads_artifact = stage / "repository.bundle-heads.txt"
        _write_new(heads_artifact, _run_git(["bundle", "list-heads", str(bundle_path)], cwd=repository))
        verify_artifact = stage / "repository.bundle-verify.txt"
        _write_new(verify_artifact, bundle_verification)

        worktrees = []
        for state in states:
            ordinal = state["ordinal"]
            prefix = f"worktrees/{ordinal:03d}"
            _write_new(stage / f"{prefix}/status.porcelain-v1.z", state["status"])
            _write_new(stage / f"{prefix}/index.entries.z", state["index_entries"])
            _write_new(stage / f"{prefix}/index.raw", state["index"])
            _write_new(stage / f"{prefix}/index.flags.z", state["index_flags"])
            _write_new(stage / f"{prefix}/staged.patch", state["staged_patch"])
            _write_new(stage / f"{prefix}/unstaged.patch", state["unstaged_patch"])
            shared_artifact = None
            if state["shared_index"]:
                shared_artifact = f"{prefix}/shared-index.raw"
                _write_new(stage / shared_artifact, state["shared_index"])
            saved_untracked = []
            for untracked_index, entry in enumerate(state["untracked"]):
                raw_path = _path_bytes(entry["path_b64"])
                artifact = f"{prefix}/untracked/{untracked_index:08d}.content"
                _call_hook(fault_hook, "before_untracked_copy", Path(os.fsdecode(os.path.join(os.fsencode(state["source_path"]), raw_path))))
                if entry["type"] == "regular":
                    _copy_regular_untracked(Path(state["source_path"]), raw_path, stage / artifact, entry)
                else:
                    target_bytes = _copy_symlink_target(Path(state["source_path"]), raw_path, entry)
                    _write_new(stage / artifact, target_bytes)
                saved_untracked.append({
                    "path_b64": entry["path_b64"], "display_path": entry["display_path"],
                    "type": entry["type"], "mode": entry["mode"], "size": entry["size"],
                    "sha256": entry["sha256"], "artifact": artifact,
                })
            saved_tracked = []
            for entry in state["tracked"]:
                saved_tracked.append({
                    "path_b64": entry["path_b64"], "type": entry["type"],
                    "mode": entry["mode"], "size": entry["size"], "sha256": entry["sha256"],
                    "artifact": None, "apply_physical_state": False,
                })
            worktrees.append({
                "ordinal": ordinal, "source_path": state["source_path"],
                "gitdir_path": state["gitdir_path"],
                "replay_config": state["replay_config"],
                "branch": state["branch"], "head": state["head"],
                "status_artifact": f"{prefix}/status.porcelain-v1.z",
                "status_sha256": _sha256(state["status"]),
                "index_entries_artifact": f"{prefix}/index.entries.z",
                "index_entries_sha256": _sha256(state["index_entries"]),
                "index_flags_artifact": f"{prefix}/index.flags.z",
                "index_flags_sha256": _sha256(state["index_flags"]),
                "index_artifact": f"{prefix}/index.raw", "index_sha256": _sha256(state["index"]),
                "index_mode": state["index_mode"],
                "shared_index_name": state["shared_index_name"],
                "shared_index_artifact": shared_artifact,
                "shared_index_sha256": _sha256(state["shared_index"]) if shared_artifact else None,
                "staged_patch_artifact": f"{prefix}/staged.patch",
                "staged_patch_sha256": _sha256(state["staged_patch"]),
                "unstaged_patch_artifact": f"{prefix}/unstaged.patch",
                "unstaged_patch_sha256": _sha256(state["unstaged_patch"]),
                "tracked": saved_tracked,
                "untracked": saved_untracked,
                "ignored_file_count_excluded": state["ignored_count"],
            })
        _call_hook(fault_hook, "after_artifacts", None)

        current_refs = _refs_state(repository)
        current_records = _discover_worktrees(repository)
        current_states = [_capture_worktree(record, ordinal) for ordinal, record in enumerate(current_records)]
        if current_records != worktree_records or _signature(current_states, current_refs) != signature_before:
            raise SnapshotError("repository or worktree state changed during snapshot creation")

        if any(state["replay_config"] != states[0]["replay_config"] for state in states[1:]):
            raise SnapshotError("linked worktrees have incompatible Git physical-state configuration")

        manifest: dict[str, Any] = {
            "format_version": FORMAT_VERSION,
            "snapshot_id": destination.name,
            "created_at_utc": datetime.now(timezone.utc).isoformat(),
            "repository_identity": {
                "worktree_root": str(repository),
                "common_git_dir": _git(repository, "rev-parse", "--path-format=absolute", "--git-common-dir").decode().strip(),
                "head": states[0]["head"], "branch": states[0]["branch"],
            },
            "recovery_scope": {
                "included": [
                    "exact Git reference names, object IDs, symbolic targets, and a verified Git bundle containing each worktree HEAD",
                    "each worktree's raw index, semantic staged index entries, and index flags",
                    "actual tracked filesystem types, bytes, modes, and symbolic-link targets",
                    "separate binary-safe HEAD-to-index and index-to-worktree patches",
                    "non-ignored untracked regular-file contents, modes, and symbolic-link targets",
                    "deleted, renamed, added, binary, empty, and mode-changed Git state represented by index and patches",
                ],
                "excluded": [
                    "ignored files (count recorded per worktree)",
                    "credential and signing-key discovery or collection",
                    "build caches and external data",
                    "unmerged index states and OS filesystem objects Git does not enumerate (for example, FIFOs)",
                    "ownership, ACLs, extended attributes, and timestamps not required to reconstruct Git state",
                ],
                "consistency": "state signatures are checked before and after capture and rehearsal; this is not an atomic filesystem snapshot",
            },
            "repository_refs_artifact": "repository.refs.txt",
            "repository_refs_sha256": _sha256(refs_before),
            "references": reference_records,
            "repository_bundle_artifact": "repository.bundle",
            "repository_bundle_sha256": _hash_file(bundle_path)[0],
            "replay_config": states[0]["replay_config"],
            "bundle_heads_artifact": "repository.bundle-heads.txt",
            "bundle_verification_artifact": "repository.bundle-verify.txt",
            "worktrees": worktrees,
            "verification": {
                "state": "captured", "rehearsal": "pending", "artifact_count": 0,
                "source_fingerprint_sha256": signature_before,
            },
        }
        manifest["artifacts"] = _artifact_records(stage)
        manifest["verification"]["artifact_count"] = len(manifest["artifacts"])
        _write_manifest(stage, manifest)
        verify_snapshot(stage, allow_incomplete=True)

        _call_hook(fault_hook, "before_rehearsal", probe_destination)
        probe_paths: list[Path] = []
        probe_report = _replay_snapshot(
            stage, manifest, probe_destination, allow_tracked_mismatches=True,
            rehearsal_paths=probe_paths, destination_identities=probe_identities,
            fault_hook=fault_hook,
        )
        for mismatch_index, mismatch in enumerate(probe_report["tracked_mismatches"]):
            ordinal = mismatch["ordinal"]
            path_b64 = mismatch["path_b64"]
            worktree = worktrees[ordinal]
            tracked = next(item for item in worktree["tracked"] if item["path_b64"] == path_b64)
            source_state = next(item for item in states[ordinal]["tracked"] if item["path_b64"] == path_b64)
            # The probe reports mismatch identities only; the source snapshot state is authoritative.
            tracked["apply_physical_state"] = True
            raw_path = _path_bytes(path_b64)
            if source_state["type"] == "regular":
                tracked["artifact"] = f"worktrees/{ordinal:03d}/tracked/{mismatch_index:08d}.content"
                _copy_regular_untracked(Path(states[ordinal]["source_path"]), raw_path, stage / tracked["artifact"], source_state)
            elif source_state["type"] == "symlink":
                tracked["artifact"] = f"worktrees/{ordinal:03d}/tracked/{mismatch_index:08d}.link"
                target_bytes = _copy_symlink_target(Path(states[ordinal]["source_path"]), raw_path, source_state)
                _write_new(stage / tracked["artifact"], target_bytes)

        manifest["artifacts"] = _artifact_records(stage)
        manifest["verification"]["artifact_count"] = len(manifest["artifacts"])
        _write_manifest(stage, manifest)
        verify_snapshot(stage, allow_incomplete=True)
        for worktree_path, worktree in zip(probe_paths, worktrees):
            for tracked in worktree["tracked"]:
                if tracked["apply_physical_state"]:
                    _apply_tracked_physical_state(stage, tracked, worktree_path)
        rehearsal_report = _verify_rehearsed_state(stage, manifest, probe_paths)
        if not preserve_rehearsal:
            for path, identity in reversed(list(zip(probe_paths, probe_identities))):
                _remove_private_recovery_root(path, rehearsal_parent, identity)
            probe_paths.clear()
            probe_identities.clear()
        report_path = stage / "recovery-rehearsal.json"
        report_data = (json.dumps(rehearsal_report, sort_keys=True, indent=2) + "\n").encode()
        _write_new(report_path, report_data)
        _call_hook(fault_hook, "after_rehearsal", None)

        final_refs = _refs_state(repository)
        final_records = _discover_worktrees(repository)
        final_states = [_capture_worktree(record, ordinal) for ordinal, record in enumerate(final_records)]
        if final_records != worktree_records or _signature(final_states, final_refs) != signature_before:
            raise SnapshotError("repository or worktree state changed during recovery rehearsal")
        manifest["rehearsal_report_artifact"] = "recovery-rehearsal.json"
        manifest["verification"] = {
            "state": "verified", "rehearsal": "passed",
            "rehearsal_report_sha256": _sha256(report_data),
            "artifact_count": 0,
            "source_fingerprint_version": SOURCE_FINGERPRINT_VERSION,
            "source_fingerprint_sha256": signature_before,
        }
        _call_hook(fault_hook, "before_publish", None)
        publish_refs = _refs_state(repository)
        publish_records = _discover_worktrees(repository)
        publish_states = [_capture_worktree(record, ordinal) for ordinal, record in enumerate(publish_records)]
        if publish_records != worktree_records or _signature(publish_states, publish_refs) != signature_before:
            raise SnapshotError("repository or worktree state changed before snapshot publication")
        manifest["artifacts"] = _artifact_records(stage)
        manifest["verification"]["artifact_count"] = len(manifest["artifacts"])
        _write_manifest(stage, manifest)
        verify_snapshot(stage, allow_incomplete=True)
        # Recheck after final manifest writes, immediately before the atomic directory rename.
        publish_refs = _refs_state(repository)
        publish_records = _discover_worktrees(repository)
        publish_states = [_capture_worktree(record, ordinal) for ordinal, record in enumerate(publish_records)]
        if publish_records != worktree_records or _signature(publish_states, publish_refs) != signature_before:
            raise SnapshotError("repository or worktree state changed at snapshot publication")
        marker.unlink()
        _rename_directory_exclusive(parent, stage.name, destination.name, stage_identity)
        verify_snapshot(destination)
        _call_hook(fault_hook, "after_publish", None)
        verify_current_state(destination, repository)
        successful = True
        return {
            "snapshot": str(destination), "manifest_sha256": _sha256(_read_artifact(destination, "manifest.json")),
            "bundle_sha256": manifest["repository_bundle_sha256"],
            "source_fingerprint_sha256": signature_before,
            "worktrees": len(worktrees), "untracked_files": sum(len(item["untracked"]) for item in worktrees),
            "artifact_count": len(manifest["artifacts"]), "rehearsal": "PASS",
            "rehearsal_path": str(probe_destination),
            "rehearsal_cleaned": not preserve_rehearsal,
        }
    except Exception as error:
        if _matches_directory_identity(stage, stage_identity):
            failed_path = stage
        elif _matches_directory_identity(destination, stage_identity):
            failed_path = destination
        else:
            failed_path = None
        try:
            if failed_path is not None and not (failed_path / "INCOMPLETE").exists():
                _write_new(failed_path / "INCOMPLETE", b"Snapshot creation or verification failed; do not use as a recovery baseline.\n")
            failure: dict[str, Any] = {"state": "incomplete", "error_type": "UnexpectedError"}
            if isinstance(error, SnapshotError):
                failure["error_type"] = "SnapshotError"
            elif isinstance(error, OSError):
                failure.update(error_type="OSError", errno=error.errno)
            if failed_path is not None and not (failed_path / "failure.json").exists():
                _write_json(failed_path / "failure.json", failure)
        except Exception:
            pass
        if isinstance(error, SnapshotError):
            raise
        if isinstance(error, OSError):
            raise SnapshotError(f"snapshot filesystem operation failed ({error.errno})") from None
        raise SnapshotError("snapshot creation failed unexpectedly") from None
    finally:
        if not (successful and preserve_rehearsal):
            for path, identity in reversed(list(zip(probe_paths, probe_identities))):
                try:
                    _remove_private_recovery_root(path, rehearsal_parent, identity)
                except Exception:
                    pass


def _copy_regular_untracked(root: Path, relative_path: bytes, destination: Path, expected: dict[str, Any]) -> None:
    parent = None
    descriptor = None
    try:
        parent, name = _open_relative_parent(root, relative_path)
        before_lstat = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if not stat.S_ISREG(before_lstat.st_mode):
            raise SnapshotError("untracked file changed type before preservation")
        descriptor = os.open(name, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0), dir_fd=parent)
        try:
            before = os.fstat(descriptor)
            if _file_identity(before) != tuple(expected["_identity"]):
                raise SnapshotError("untracked file changed before preservation")
            destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            output = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            digest = hashlib.sha256()
            size = 0
            try:
                while chunk := os.read(descriptor, 1024 * 1024):
                    digest.update(chunk)
                    size += len(chunk)
                    view = memoryview(chunk)
                    while view:
                        written = os.write(output, view)
                        if written <= 0:
                            raise SnapshotError("snapshot artifact write made no progress")
                        view = view[written:]
                os.fsync(output)
                os.fchmod(output, 0o600)
            finally:
                os.close(output)
            after = os.fstat(descriptor)
            after_lstat = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if _file_identity(before) != _file_identity(after) or _file_identity(after) != _file_identity(after_lstat):
                raise SnapshotError("untracked file changed during preservation")
            if digest.hexdigest() != expected["sha256"] or size != expected["size"]:
                raise SnapshotError("untracked file content changed during preservation")
        finally:
            os.close(descriptor)
            descriptor = None
    except FileNotFoundError:
        raise SnapshotError("untracked file disappeared before preservation") from None
    except OSError as error:
        raise SnapshotError(f"could not preserve untracked file ({error.errno})") from None
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if parent is not None:
            os.close(parent)


def _copy_symlink_target(root: Path, relative_path: bytes, expected: dict[str, Any]) -> bytes:
    parent = None
    try:
        parent, name = _open_relative_parent(root, relative_path)
        before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if not stat.S_ISLNK(before.st_mode) or _file_identity(before) != tuple(expected["_identity"]):
            raise SnapshotError("symbolic link changed before preservation")
        target = os.readlink(name, dir_fd=parent)
        data = target if isinstance(target, bytes) else os.fsencode(target)
        after = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if _file_identity(before) != _file_identity(after) or _sha256(data) != expected["sha256"] or len(data) != expected["size"]:
            raise SnapshotError("symbolic link changed during preservation")
        return data
    except FileNotFoundError:
        raise SnapshotError("symbolic link disappeared before preservation") from None
    except OSError as error:
        raise SnapshotError(f"could not preserve symbolic link ({error.errno})") from None
    finally:
        if parent is not None:
            os.close(parent)


def verify_current_state(snapshot_path: Path, repository_path: Path) -> dict[str, Any]:
    manifest = verify_snapshot(snapshot_path)
    if manifest.get("format_version") != FORMAT_VERSION:
        raise SnapshotError("historical snapshot has no current-source fingerprint")
    repository = _absolute_without_symlink_components(Path(repository_path), allow_missing=False)
    repository_info = os.lstat(repository)
    if not stat.S_ISDIR(repository_info.st_mode):
        raise SnapshotError("current repository path is not a real directory")
    repository_identity = manifest["repository_identity"]
    if str(repository) != repository_identity.get("worktree_root"):
        raise SnapshotError("snapshot no longer matches the current repository identity")
    common_dir = _git(repository, "rev-parse", "--path-format=absolute", "--git-common-dir").decode().strip()
    if common_dir != repository_identity.get("common_git_dir"):
        raise SnapshotError("snapshot no longer matches the current common Git directory")
    discovered = _discover_worktrees(repository)
    if len(discovered) != len(manifest["worktrees"]):
        raise SnapshotError("snapshot no longer matches the current linked-worktree inventory")
    states = []
    fingerprint_version = manifest["verification"].get("source_fingerprint_version", 1)
    for ordinal, (discovered_record, saved_record) in enumerate(zip(discovered, manifest["worktrees"])):
        state = _capture_worktree(discovered_record, ordinal)
        if (
            state["source_path"] != saved_record.get("source_path")
            or state["gitdir_path"] != saved_record.get("gitdir_path")
            or state["head"] != saved_record.get("head")
            or state["branch"] != saved_record.get("branch")
        ):
            raise SnapshotError("snapshot no longer matches the current worktree identity")
        if fingerprint_version == 1 and any(
            state.get(field) != saved_record.get(field)
            for field in ("replay_config", "index_mode", "shared_index_name")
        ):
            raise SnapshotError("snapshot no longer matches the current worktree state")
        states.append(state)
    current_fingerprint = _signature(states, _refs_state(repository), version=fingerprint_version)
    expected_fingerprint = manifest["verification"].get("source_fingerprint_sha256")
    if current_fingerprint != expected_fingerprint:
        raise SnapshotError("snapshot no longer matches the current repository state")
    return {
        "current": True, "snapshot": str(Path(snapshot_path).absolute()),
        "source_fingerprint_sha256": current_fingerprint, "worktrees": len(states),
    }


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    create = subparsers.add_parser("create", help="create, verify, and rehearse a snapshot")
    create.add_argument("--repository", type=Path, required=True)
    create.add_argument("--destination", type=Path, required=True)
    create.add_argument("--rehearsal-parent", type=Path)
    verify = subparsers.add_parser("verify", help="verify snapshot contents and manifest")
    verify.add_argument("--snapshot", type=Path, required=True)
    rehearse = subparsers.add_parser("rehearse", help="reconstruct the snapshot in a new isolated location")
    rehearse.add_argument("--snapshot", type=Path, required=True)
    rehearse.add_argument("--destination", type=Path, required=True)
    current = subparsers.add_parser("verify-current", help="verify that a snapshot still matches the current repository")
    current.add_argument("--snapshot", type=Path, required=True)
    current.add_argument("--repository", type=Path, required=True)
    return parser


def main(argv: list[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        if arguments.command == "create":
            result = create_snapshot(arguments.repository, arguments.destination, rehearsal_parent=arguments.rehearsal_parent)
        elif arguments.command == "verify":
            manifest = verify_snapshot(arguments.snapshot)
            snapshot = _absolute_without_symlink_components(arguments.snapshot, allow_missing=False)
            manifest_bytes = _read_artifact(snapshot, "manifest.json")
            result = {
                "verified": True, "snapshot": str(snapshot),
                "worktrees": len(manifest["worktrees"]), "artifact_count": len(manifest["artifacts"]),
                "manifest_sha256": _sha256(manifest_bytes),
            }
        elif arguments.command == "verify-current":
            result = verify_current_state(arguments.snapshot, arguments.repository)
        else:
            manifest = verify_snapshot(arguments.snapshot)
            destination = _absolute_without_symlink_components(arguments.destination, allow_missing=True)
            snapshot = _absolute_without_symlink_components(arguments.snapshot, allow_missing=False)
            result = _replay_snapshot(snapshot, manifest, destination)
            result["destination"] = str(destination)
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    except SnapshotError as error:
        print(f"recovery snapshot error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"recovery snapshot filesystem error ({error.errno})", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
