#!/usr/bin/env python3
"""Create, inspect, and safely retire explicit byStore task temp workspaces."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import inspect
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import uuid
from pathlib import Path
from typing import Any


MANIFEST_NAME = ".bystore-task-workspace.json"
SCHEMA_VERSION = 3
TASK_ID = re.compile(r"BST-[A-Z0-9]{2,5}-[0-9]{4}\Z")
WORKSPACE_NAME = re.compile(r"[a-z0-9][a-z0-9._-]{0,180}\Z")
CLEANUP_JOURNAL = re.compile(r"\.bystore-task-cleanup-[0-9a-f-]{36}\.json\Z")
ROOT_ENV = "BYSTORE_TASK_TMP_ROOT"
PROTECTED_ENV = (
    "BYSTORE_EVIDENCE_ROOT",
    "BYSTORE_RECOVERY_SNAPSHOT_ROOT",
)
REQUIRED_CLOSURE = (
    "validation_complete",
    "logs_collected",
    "evidence_published",
    "evidence_verified",
    "roadmap_regenerated",
    "receipts_current",
    "required_artifacts_preserved",
    "reference_audit_complete",
    "no_active_processes",
)
MAX_METADATA_BYTES = 256 * 1024
MAX_PRUNE_OPERATIONS = 512
MINIMUM_AVAILABLE_BYTES = 30_000_000_000
PRUNE_CACHE_DIR_NAMES = frozenset(
    {
        "modulecache.noindex",
        "index.noindex",
        "sdkexplicitprecompiledmodules",
        "swiftexplicitprecompiledmodules",
        "sdkstatcaches.noindex",
        "compilationcache.noindex",
    }
)
PRUNE_SWIFTPM_OUTPUT_CHILDREN = frozenset(
    {
        "products",
        "intermediates.noindex",
        "pch",
        "v5",
        "modulecache.noindex",
        "index.noindex",
        "sdkexplicitprecompiledmodules",
        "swiftexplicitprecompiledmodules",
        "sdkstatcaches.noindex",
        "compilationcache.noindex",
    }
)
PRUNE_PROTECTED_COMPONENTS = frozenset(
    {
        ".git",
        "dependencies",
        "sourcepackages",
        "checkouts",
        "repositories",
        "artifacts",
        "logs",
        "results",
        "evidence-root",
        "issue-shelves",
        "recovery-snapshots",
        "ref",
    }
)


class WorkspaceError(Exception):
    """A task workspace failed a fail-closed safety check."""


def _utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def _absolute_path(raw: str | os.PathLike[str], *, label: str) -> Path:
    value = os.fspath(raw)
    candidate = Path(value)
    if not candidate.is_absolute() or ".." in candidate.parts:
        raise WorkspaceError(f"{label} must be an absolute path without parent traversal")
    return Path(os.path.abspath(value))


def _has_symlink_component(path: Path) -> bool:
    current = Path(path.anchor)
    for part in path.parts[1:]:
        current = current / part
        try:
            mode = os.lstat(current).st_mode
        except FileNotFoundError:
            return False
        if stat.S_ISLNK(mode):
            return True
    return False


def _is_within(path: Path, parent: Path) -> bool:
    try:
        path.relative_to(parent)
        return True
    except ValueError:
        return False


def _overlaps(left: Path, right: Path) -> bool:
    return _is_within(left, right) or _is_within(right, left)


def _protected_paths() -> list[Path]:
    paths = [Path(__file__).resolve().parent.parent]
    configured: dict[str, Path] = {}
    for name in PROTECTED_ENV:
        value = os.environ.get(name)
        if not value:
            raise WorkspaceError(f"Set {name} so cleanup can protect canonical storage")
        protected = _absolute_path(value, label=name)
        try:
            info = os.lstat(protected)
        except OSError as error:
            raise WorkspaceError(f"{name} must resolve to an existing protected directory") from error
        if not stat.S_ISDIR(info.st_mode) or _has_symlink_component(protected):
            raise WorkspaceError(f"{name} must be a real directory without symlink components")
        configured[name] = protected
        paths.append(protected)
    canonical_roots = {
        configured["BYSTORE_EVIDENCE_ROOT"].parents[1],
        configured["BYSTORE_RECOVERY_SNAPSHOT_ROOT"].parent,
    }
    if len(canonical_roots) != 1:
        raise WorkspaceError("evidence and recovery roots do not share one canonical support root")
    support_root = canonical_roots.pop()
    try:
        support_info = os.lstat(support_root)
    except OSError as error:
        raise WorkspaceError("canonical support root is unavailable") from error
    if not stat.S_ISDIR(support_info.st_mode) or _has_symlink_component(support_root):
        raise WorkspaceError("canonical support root must be a real directory")
    paths.append(support_root)
    return paths


def _configured_root() -> Path:
    raw = os.environ.get(ROOT_ENV)
    if not raw:
        raise WorkspaceError(f"Set {ROOT_ENV} to the approved task temporary root")
    root = _absolute_path(raw, label=ROOT_ENV)
    try:
        info = os.lstat(root)
    except OSError as error:
        raise WorkspaceError(f"{ROOT_ENV} must already exist and be accessible") from error
    if not stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode):
        raise WorkspaceError(f"{ROOT_ENV} must be a real directory, not a symlink")
    if _has_symlink_component(root):
        raise WorkspaceError(f"{ROOT_ENV} contains a symlink path component")
    if info.st_uid != os.geteuid():
        raise WorkspaceError(f"{ROOT_ENV} is not owned by the current user")
    for protected in _protected_paths():
        if _overlaps(root, protected):
            raise WorkspaceError(f"{ROOT_ENV} overlaps protected storage")
    if not os.access(root, os.W_OK | os.X_OK):
        raise WorkspaceError(f"{ROOT_ENV} is not writable by the current user")
    return root


def _workspace_path(raw: str | os.PathLike[str], root: Path, *, must_exist: bool) -> Path:
    path = _absolute_path(raw, label="workspace")
    if path.parent != root or path == root:
        raise WorkspaceError("workspace must be one direct child of the configured task root")
    if path.name.startswith(".bystore-task-cleanup-") or not WORKSPACE_NAME.fullmatch(path.name):
        raise WorkspaceError("workspace name is not an allowed task-owned name")
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        if must_exist:
            raise WorkspaceError("workspace does not exist")
        info = None
    if info is not None and (stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode)):
        raise WorkspaceError("workspace must be a real directory, not a symbolic link")
    if info is not None and _has_symlink_component(path):
        raise WorkspaceError("workspace path traverses a symbolic link")
    for protected in _protected_paths():
        if _overlaps(path, protected):
            raise WorkspaceError("workspace overlaps protected storage")
    if info is not None:
        if info.st_uid != os.geteuid():
            raise WorkspaceError("workspace must be a current-user-owned real directory")
    return path


def _atomic_json(path: Path, payload: dict[str, Any]) -> None:
    temp = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    data = (json.dumps(payload, sort_keys=True, indent=2) + "\n").encode("utf-8")
    fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(fd, "wb", closefd=True) as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
        dir_fd = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except BaseException:
        try:
            temp.unlink()
        except FileNotFoundError:
            pass
        raise


def _unique_json_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise WorkspaceError("ownership metadata contains duplicate fields")
        result[key] = value
    return result


def _read_bounded_json(path: Path) -> tuple[dict[str, Any], os.stat_result, str]:
    try:
        info = os.lstat(path)
        if not stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
            raise WorkspaceError("ownership metadata is not a regular file")
        if info.st_uid != os.geteuid() or info.st_nlink != 1:
            raise WorkspaceError("ownership metadata has unexpected ownership or links")
        if info.st_size > MAX_METADATA_BYTES:
            raise WorkspaceError("ownership metadata exceeds its size limit")
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(path, flags)
        try:
            opened_info = os.fstat(fd)
            if (opened_info.st_dev, opened_info.st_ino) != (info.st_dev, info.st_ino):
                raise WorkspaceError("ownership metadata changed during inspection")
            with os.fdopen(fd, "rb", closefd=False) as stream:
                data = stream.read(MAX_METADATA_BYTES + 1)
        finally:
            os.close(fd)
        if len(data) > MAX_METADATA_BYTES:
            raise WorkspaceError("ownership metadata exceeds its size limit")
        value = json.loads(data, object_pairs_hook=_unique_json_object)
    except WorkspaceError:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError, TypeError) as error:
        raise WorkspaceError("ownership metadata is missing or malformed") from error
    if not isinstance(value, dict):
        raise WorkspaceError("ownership metadata is malformed")
    return value, info, hashlib.sha256(data).hexdigest()


def _volume_id(root: Path) -> str | None:
    """Capture a stable macOS volume identifier when the OS can attest it."""
    if sys.platform != "darwin":
        return None
    mount = root
    while not mount.is_mount():
        mount = mount.parent
    try:
        info = plistlib.loads(subprocess.check_output(
            ["/usr/sbin/diskutil", "info", "-plist", str(mount)], stderr=subprocess.PIPE, timeout=10
        ))
        if info.get("MountPoint") == str(mount) and mount.stat().st_dev == root.stat().st_dev:
            return str(uuid.UUID(info["VolumeUUID"]))
    except (OSError, KeyError, ValueError, TypeError, plistlib.InvalidFileException, subprocess.SubprocessError):
        pass
    return None


def _read_manifest(workspace: Path, root: Path) -> dict[str, Any]:
    value, _, _ = _read_bounded_json(workspace / MANIFEST_NAME)
    return _validate_manifest(value, workspace, root)


def _validate_manifest(value: dict[str, Any], workspace: Path, root: Path) -> dict[str, Any]:
    task_id = value.get("task_id")
    try:
        workspace_id = str(uuid.UUID(str(value.get("workspace_id"))))
    except (ValueError, AttributeError) as error:
        raise WorkspaceError("workspace identity metadata is malformed") from error
    workspace_info = os.lstat(workspace)
    root_info = os.lstat(root)
    if (
        value.get("schema_version") != SCHEMA_VERSION
        or not isinstance(task_id, str)
        or not TASK_ID.fullmatch(task_id)
        or value.get("workspace_name") != workspace.name
        or value.get("root") != str(root)
        or value.get("root_device") != root_info.st_dev
        or value.get("root_inode") != root_info.st_ino
        or value.get("owner_uid") != os.geteuid()
        or value.get("owner_gid") != os.getegid()
        or value.get("workspace_id") != workspace_id
        or workspace.name != f"{task_id.lower()}-{workspace_id}"
        or value.get("workspace_device") != workspace_info.st_dev
        or value.get("workspace_inode") != workspace_info.st_ino
        or value.get("state") not in {"active", "sealed"}
        or not isinstance(value.get("retained_paths"), list)
    ):
        raise WorkspaceError("workspace ownership metadata does not match the current workspace")
    if value.get("volume_uuid") is not None and (
        value["volume_uuid"] != _volume_id(root)
        or value.get("root_birth") != getattr(root_info, "st_birthtime", None)
        or value.get("workspace_birth") != getattr(workspace_info, "st_birthtime", None)
    ):
        raise WorkspaceError("workspace volume or creation identity changed")
    if value["state"] == "sealed":
        _validate_closure(value.get("closure_checks"))
    retained_paths = value["retained_paths"]
    if not all(isinstance(item, str) for item in retained_paths):
        raise WorkspaceError("workspace retained-artifact metadata is malformed")
    if retained_paths != sorted(set(retained_paths)):
        raise WorkspaceError("workspace retained-artifact metadata is not canonical")
    for retained in retained_paths:
        relative = Path(retained) if isinstance(retained, str) else Path(".")
        if (
            not isinstance(retained, str)
            or relative.is_absolute()
            or not relative.parts
            or ".." in relative.parts
            or relative.as_posix() != retained
        ):
            raise WorkspaceError("workspace retained-artifact metadata is malformed")
    _validate_prune_operations(value.get("prune_operations", []))
    retention_release = value.get("retention_release")
    if retention_release is not None:
        released_paths = retention_release.get("paths") if isinstance(retention_release, dict) else None
        if (
            not isinstance(retention_release, dict)
            or value.get("state") != "sealed"
            or retained_paths
            or not isinstance(released_paths, list)
            or not released_paths
            or not all(isinstance(item, str) for item in released_paths)
            or released_paths != sorted(set(released_paths))
            or any(
                Path(item).is_absolute()
                or not Path(item).parts
                or ".." in Path(item).parts
                or Path(item).as_posix() != item
                for item in released_paths
            )
            or not isinstance(retention_release.get("released_at"), str)
            or not retention_release.get("released_at")
        ):
            raise WorkspaceError("retained-artifact release metadata is malformed")
        _validate_closure(retention_release.get("closure_checks"))
    return value


def _validate_prune_operations(operations: Any) -> None:
    if not isinstance(operations, list) or len(operations) > MAX_PRUNE_OPERATIONS:
        raise WorkspaceError("workspace prune-operation metadata is malformed")
    seen: set[str] = set()
    allowed_fields = {
        "operation_id",
        "path",
        "target_device",
        "target_inode",
        "estimated_allocated_bytes",
        "status",
        "started_at",
        "completed_at",
        "observed_volume_free_delta_bytes",
        "reconciled_after_interruption",
    }
    for operation in operations:
        if not isinstance(operation, dict) or set(operation) - allowed_fields:
            raise WorkspaceError("workspace prune-operation metadata is malformed")
        try:
            operation_id = str(uuid.UUID(str(operation.get("operation_id"))))
        except (ValueError, AttributeError) as error:
            raise WorkspaceError("workspace prune-operation identity is malformed") from error
        raw_path = operation.get("path")
        relative = Path(raw_path) if isinstance(raw_path, str) else Path()
        if (
            operation_id != operation.get("operation_id")
            or operation_id in seen
            or not isinstance(raw_path, str)
            or relative.is_absolute()
            or not relative.parts
            or ".." in relative.parts
            or relative.as_posix() != raw_path
            or type(operation.get("target_device")) is not int
            or type(operation.get("target_inode")) is not int
            or type(operation.get("estimated_allocated_bytes")) is not int
            or operation["estimated_allocated_bytes"] < 0
            or operation.get("status") not in {"pending", "removed", "reconciled_absent"}
            or not isinstance(operation.get("started_at"), str)
            or not operation["started_at"]
            or (
                "completed_at" in operation
                and (not isinstance(operation["completed_at"], str) or not operation["completed_at"])
            )
            or (
                "observed_volume_free_delta_bytes" in operation
                and type(operation["observed_volume_free_delta_bytes"]) is not int
            )
            or (
                "reconciled_after_interruption" in operation
                and operation["reconciled_after_interruption"] is not True
            )
        ):
            raise WorkspaceError("workspace prune-operation metadata is malformed")
        seen.add(operation_id)


def _relative_workspace_path(raw: str) -> Path:
    relative = Path(raw)
    if relative.is_absolute() or ".." in relative.parts or not relative.parts or relative.as_posix() != raw:
        raise WorkspaceError("prune target must be a canonical workspace-relative path")
    return relative


def _is_generated_output_target(relative: Path) -> bool:
    parts = relative.parts
    folded = tuple(part.casefold() for part in parts)
    if any(part in PRUNE_PROTECTED_COMPONENTS or part.endswith((".xcresult", ".xcarchive")) for part in folded):
        return False
    name = folded[-1]
    if name in PRUNE_CACHE_DIR_NAMES or name.endswith("-clang-cache"):
        return True

    # Older Xcode runs chose custom DerivedData names. Only the exact
    # compiler/index leaves are eligible beneath an arbitrary build parent.
    if folded[-2:] in {("build", "intermediates.noindex"), ("out", "intermediates.noindex"), ("out", "v5")}:
        return True
    # Xcode permits any -derivedDataPath. Our build matrix isolates the SDKs.
    if len(folded) >= 3 and folded[-3] == "build" and folded[-2] in {"iphoneos", "iphonesimulator"}:
        return name in {"build", "index.noindex"}
    # Only intermediate caches qualify for partial cleanup. Retain linked native
    # artifacts, source checkouts and package outputs until full task closure.
    if len(folded) >= 3 and folded[-3] == "target" and folded[-2] in {"debug", "release"}:
        return name == "incremental"
    if len(folded) >= 4 and folded[-4] == "target" and re.fullmatch(r"[a-z0-9_]+-apple-[a-z0-9-]+", folded[-3]):
        return folded[-2:] in {("debug", "incremental"), ("release", "incremental")}
    if len(folded) >= 2 and folded[-2] in {"swiftpm", ".build", "build"}:
        if name == "modulecache":
            return True
    if len(folded) >= 3 and folded[-3] in {"swiftpm", "build"} and name in {"debug", "release"}:
        return re.fullmatch(r"[a-z0-9_]+-apple-[a-z0-9.-]+", folded[-2]) is not None

    derived_index = next((index for index, part in enumerate(folded) if part in {"deriveddata", "runtimederiveddata", "devicederiveddata"}), None)
    if derived_index is not None:
        tail = folded[derived_index + 1 :]
        if tail and tail[-1] == "build":
            return True
        if len(tail) >= 2 and tail[-2] == "build" and tail[-1] in {"products", "intermediates.noindex"}:
            return True
        if (
            len(tail) >= 4
            and (
                (tail[-4] == "build" and tail[-3] == "products")
                or (tail[-3] == "build" and tail[-2] == "products")
            )
            and name.endswith((".app", ".appex", ".xctest"))
        ):
            return True

    build_index = next((index for index, part in enumerate(folded) if part == ".build"), None)
    if build_index is not None:
        tail = folded[build_index + 1 :]
        if len(tail) == 1 and tail[0] in {"debug", "release"}:
            return True
        if len(tail) == 2 and tail[0] == "out" and tail[1] in PRUNE_SWIFTPM_OUTPUT_CHILDREN:
            return True
        if (
            len(tail) == 2
            and re.fullmatch(r"[a-z0-9_.-]+-apple-[a-z0-9_.-]+", tail[0])
            and tail[1] in {"debug", "release"}
        ):
            return True
    return False


def _validate_prune_target(workspace: Path, payload: dict[str, Any], raw_path: str) -> tuple[Path, Path, os.stat_result, int, int, int]:
    relative = _relative_workspace_path(raw_path)
    if not _is_generated_output_target(relative):
        raise WorkspaceError("prune target is not a recognized generated build or cache directory")
    for retained in payload["retained_paths"]:
        if _overlaps(relative, Path(retained)):
            raise WorkspaceError("prune target overlaps an explicitly retained artifact")
    target = workspace / relative
    if _has_symlink_component(target):
        raise WorkspaceError("prune target traverses a symbolic link")
    try:
        info = os.lstat(target)
    except OSError as error:
        raise WorkspaceError("prune target is missing or unavailable") from error
    workspace_info = os.lstat(workspace)
    if (
        not stat.S_ISDIR(info.st_mode)
        or stat.S_ISLNK(info.st_mode)
        or info.st_uid != os.geteuid()
        or info.st_dev != workspace_info.st_dev
    ):
        raise WorkspaceError("prune target must be a current-user-owned directory on the workspace volume")
    for current, directories, files in os.walk(target, followlinks=False, onerror=_scan_error):
        if any(name.casefold() in PRUNE_PROTECTED_COMPONENTS for name in directories + files):
            raise WorkspaceError("prune target contains a protected subtree")
        bundles = [name for name in directories + files if name.casefold().endswith((".xcresult", ".xcarchive"))]
        if bundles:
            raise WorkspaceError("prune target contains a result/archive bundle; choose a narrower generated-output path")
    allocated_bytes, symlinks, hardlinks = _allocated_tree(target)
    return target, relative, info, allocated_bytes, symlinks, hardlinks


def _validate_closure(checks: Any) -> None:
    if not isinstance(checks, dict) or set(checks) != set(REQUIRED_CLOSURE):
        raise WorkspaceError("post-task closure metadata is malformed")
    incomplete = [key for key in REQUIRED_CLOSURE if checks.get(key) is not True]
    if incomplete:
        raise WorkspaceError("post-task closure checks are incomplete: " + ", ".join(incomplete))


def _check_no_open_files(workspace: Path) -> None:
    executable = shutil.which("lsof") or ("/usr/sbin/lsof" if Path("/usr/sbin/lsof").exists() else None)
    if executable is None:
        raise WorkspaceError("cannot verify active workspace use because lsof is unavailable")
    try:
        result = subprocess.run(
            [executable, "-nP", "+D", str(workspace)],
            capture_output=True,
            text=True,
            timeout=45,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise WorkspaceError("cannot verify active workspace use") from error
    # A queued compiler can reference a path before it holds an open descriptor.
    try:
        processes = subprocess.check_output(
            ["/bin/ps", "-axww", "-o", "pid=,command="], timeout=10, stderr=subprocess.PIPE
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise WorkspaceError("cannot establish workspace process ownership") from error
    if not processes.strip():
        raise WorkspaceError("cannot establish workspace process ownership")
    for line in processes.splitlines():
        if not line.strip():
            continue
        pid, *command = line.split(None, 1)
        if command and pid != str(os.getpid()).encode() and os.fsencode(workspace) in command[0]:
            raise WorkspaceError("workspace is referenced by an active process")
    rows = [line for line in result.stdout.splitlines() if line and not line.startswith("COMMAND")]
    if rows:
        raise WorkspaceError("workspace has open files and may still be active")
    if result.returncode not in (0, 1) or result.stderr.strip():
        raise WorkspaceError("lsof could not establish that the workspace is inactive")


def _allocated_tree(path: Path) -> tuple[int, int, int]:
    root_info = os.lstat(path)
    device = root_info.st_dev
    total = 0
    symlinks = 0
    files: dict[tuple[int, int], tuple[os.stat_result, int]] = {}
    stack = [path]
    while stack:
        current = stack.pop()
        try:
            current_info = os.lstat(current)
            entries = list(os.scandir(current)) if stat.S_ISDIR(current_info.st_mode) else []
        except OSError as error:
            raise WorkspaceError("workspace tree could not be inspected safely") from error
        info = os.lstat(current)
        if info.st_dev != device or info.st_uid != os.geteuid():
            raise WorkspaceError("workspace contains a mount or foreign-owned item")
        if not stat.S_ISDIR(info.st_mode):
            if not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
                raise WorkspaceError("workspace contains an unsupported file type")
            if stat.S_ISLNK(info.st_mode):
                symlinks += 1
                total += getattr(info, "st_blocks", 0) * 512
            else:
                identity = (info.st_dev, info.st_ino)
                previous = files.get(identity)
                files[identity] = (info, 1 if previous is None else previous[1] + 1)
            continue
        total += getattr(info, "st_blocks", 0) * 512
        for entry in entries:
            if entry.name == ".git":
                raise WorkspaceError("workspace contains a Git repository or linked worktree")
            try:
                entry_info = entry.stat(follow_symlinks=False)
            except OSError as error:
                raise WorkspaceError("workspace changed during safe inspection") from error
            if stat.S_ISLNK(entry_info.st_mode):
                if entry_info.st_dev != device or entry_info.st_uid != os.geteuid():
                    raise WorkspaceError("workspace contains an unsafe symbolic link")
                symlinks += 1
                total += getattr(entry_info, "st_blocks", 0) * 512
            elif stat.S_ISDIR(entry_info.st_mode):
                if entry_info.st_dev != device or entry_info.st_uid != os.geteuid():
                    raise WorkspaceError("workspace contains a mount or foreign-owned directory")
                stack.append(Path(entry.path))
            elif stat.S_ISREG(entry_info.st_mode):
                if entry_info.st_dev != device or entry_info.st_uid != os.geteuid():
                    raise WorkspaceError("workspace contains a foreign-owned file")
                identity = (entry_info.st_dev, entry_info.st_ino)
                previous = files.get(identity)
                if previous is None:
                    files[identity] = (entry_info, 1)
                else:
                    previous_info, count = previous
                    if (previous_info.st_size, previous_info.st_blocks, previous_info.st_nlink) != (
                        entry_info.st_size,
                        entry_info.st_blocks,
                        entry_info.st_nlink,
                    ):
                        raise WorkspaceError("workspace changed during safe inspection")
                    files[identity] = (previous_info, count + 1)
            else:
                raise WorkspaceError("workspace contains an unsupported file type")
    for info, in_workspace_count in files.values():
        if info.st_nlink != in_workspace_count:
            raise WorkspaceError("workspace contains a hard-linked file with an external path")
        total += getattr(info, "st_blocks", 0) * 512
    final_root = os.lstat(path)
    if (final_root.st_dev, final_root.st_ino) != (root_info.st_dev, root_info.st_ino):
        raise WorkspaceError("workspace changed during safe inspection")
    hard_link_groups = sum(1 for _, count in files.values() if count > 1)
    return total, symlinks, hard_link_groups


def _available_bytes(path: Path) -> int:
    values = os.statvfs(path)
    return values.f_bavail * values.f_frsize


def capacity(path: Path, projected_peak_bytes: int = 0) -> dict[str, Any]:
    if type(projected_peak_bytes) is not int or projected_peak_bytes < 0:
        raise WorkspaceError("projected peak allocation must be a nonnegative byte count")
    stats = os.statvfs(path)
    if stats.f_blocks <= 0 or stats.f_frsize <= 0 or not 0 <= stats.f_bavail <= stats.f_blocks:
        raise WorkspaceError("storage capacity is unavailable")
    available = stats.f_bavail * stats.f_frsize
    projected = available - projected_peak_bytes
    return {
        "capacity_bytes": stats.f_blocks * stats.f_frsize,
        "available_bytes": available,
        "minimum_available_bytes": MINIMUM_AVAILABLE_BYTES,
        "projected_peak_bytes": projected_peak_bytes,
        "projected_available_bytes": projected,
        "low_space": projected < MINIMUM_AVAILABLE_BYTES,
    }


def volume_preflight(allocations: list[tuple[Path, int]]) -> list[dict[str, Any]]:
    volumes: dict[int, list[tuple[Path, int]]] = {}
    for path, peak in allocations:
        if type(peak) is not int or peak < 0:
            raise WorkspaceError("projected peak allocation must be a nonnegative byte count")
        volumes.setdefault(path.stat().st_dev, []).append((path, peak))
    return [
        {"paths": [str(path) for path, _ in paths], **capacity(paths[0][0], sum(peak for _, peak in paths))}
        for paths in volumes.values()
    ]


def require_capacity(path: Path, projected_peak_bytes: int = 0) -> int:
    report = capacity(path, projected_peak_bytes)
    if report["low_space"]:
        raise WorkspaceError(
            f"{path} has {report['available_bytes']} available bytes with {projected_peak_bytes} projected peak bytes; "
            f"at least {MINIMUM_AVAILABLE_BYTES} bytes must remain available"
        )
    return report["available_bytes"]


def _byte_count(raw: str) -> int:
    if not raw.isascii() or not raw.isdecimal():
        raise WorkspaceError("projected peak allocation must be a nonnegative byte count")
    return int(raw)


def _scan_error(error: OSError) -> None:
    raise WorkspaceError("incomplete workspace inventory") from error


def inventory(raw_workspace: str | None = None, *, projected_peak_bytes: int = 0) -> dict[str, Any]:
    """Read-only discovery. Matches are review candidates, never removal authority."""
    root = _configured_root()
    result = {"root": str(root), **capacity(root, projected_peak_bytes)}
    if raw_workspace is None:
        with os.scandir(root) as entries:
            result["marked_workspaces"] = sorted(
                e.name for e in entries if e.is_dir(follow_symlinks=False)
                and WORKSPACE_NAME.fullmatch(e.name) and os.path.lexists(Path(e.path) / MANIFEST_NAME)
            )
        return result
    workspace = _workspace_path(raw_workspace, root, must_exist=True)
    payload = _read_manifest(workspace, root)
    candidates, retained = [], [Path(item) for item in payload["retained_paths"]]
    allocated, _, _ = _allocated_tree(workspace)
    for current, children, _ in os.walk(workspace, onerror=_scan_error, followlinks=False):
        for name in children[:]:
            path = Path(current) / name
            relative = path.relative_to(workspace)
            if (path.is_symlink() or name.casefold() in PRUNE_PROTECTED_COMPONENTS
                    or name.casefold().endswith((".xcresult", ".xcarchive"))
                    or any(_is_within(relative, item) for item in retained)):
                children.remove(name)
            elif _is_generated_output_target(relative) and not any(_overlaps(relative, item) for item in retained):
                candidates.append(relative.as_posix())
                children.remove(name)
    return {**result, "workspace": str(workspace), "state": payload["state"],
            "allocated_bytes": allocated, "retained_paths": payload["retained_paths"],
            "generated_candidates": sorted(candidates)}


def _pending_prune(payload: dict[str, Any]) -> bool:
    return any(item["status"] == "pending" for item in payload.get("prune_operations", []))


def _marker_digest(workspace: Path) -> str:
    return _read_bounded_json(workspace / MANIFEST_NAME)[2]


def rebind_workspace(raw: str, expected_digest: str, *, apply: bool = False) -> dict[str, Any]:
    """Explicit, receipt-bound device-number transition. Never change recovery evidence."""
    root = _configured_root()
    workspace = _workspace_path(raw, root, must_exist=True)
    value, _, digest = _read_bounded_json(workspace / MANIFEST_NAME)
    previous = value.get("root_device")
    current = root.stat().st_dev
    if (type(previous) is not int or previous == current or previous != value.get("workspace_device")
            or not value.get("volume_uuid") or digest != expected_digest):
        raise WorkspaceError("remount requires the exact prior receipt and a known volume identity")
    candidate = _validate_manifest(dict(value, root_device=current, workspace_device=current), workspace, root)
    if _pending_prune(candidate) or _journal_for_name(root, workspace.name):
        raise WorkspaceError("an interrupted workspace operation cannot be rebound")
    _check_no_open_files(workspace)
    _allocated_tree(workspace)
    if apply:
        if _marker_digest(workspace) != expected_digest:
            raise WorkspaceError("workspace receipt changed during remount review")
        _atomic_json(workspace / MANIFEST_NAME, _validate_manifest(candidate, workspace, root))
        _read_manifest(workspace, root)
    return {"workspace": str(workspace), "dry_run": not apply, "previous_device": previous,
            "current_device": current, "previous_sha256": expected_digest, "manifest_sha256": _marker_digest(workspace)}


def _remove_workspace_at_root(workspace_name: str, root_fd: int) -> None:
    if not getattr(shutil.rmtree, "avoids_symlink_attacks", False):
        raise WorkspaceError("this Python runtime lacks symlink-safe recursive removal")
    if "dir_fd" not in inspect.signature(shutil.rmtree).parameters:
        raise WorkspaceError("this Python runtime lacks descriptor-relative recursive removal")
    try:
        shutil.rmtree(workspace_name, dir_fd=root_fd)
    except TypeError as error:
        raise WorkspaceError("this Python runtime lacks descriptor-relative recursive removal") from error


def _remove_workspace_artifact(
    workspace: Path,
    relative: Path,
    *,
    expected_device: int,
    expected_inode: int,
) -> None:
    if not getattr(shutil.rmtree, "avoids_symlink_attacks", False):
        raise WorkspaceError("this Python runtime lacks symlink-safe recursive removal")
    if "dir_fd" not in inspect.signature(shutil.rmtree).parameters or not hasattr(os, "O_NOFOLLOW"):
        raise WorkspaceError("this Python runtime lacks descriptor-relative safe removal")
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_NOFOLLOW
    workspace_info = os.lstat(workspace)
    if not stat.S_ISDIR(workspace_info.st_mode) or stat.S_ISLNK(workspace_info.st_mode):
        raise WorkspaceError("task workspace changed during targeted pruning")
    descriptor = os.open(workspace, flags)
    try:
        opened_workspace = os.fstat(descriptor)
        if (opened_workspace.st_dev, opened_workspace.st_ino) != (workspace_info.st_dev, workspace_info.st_ino):
            raise WorkspaceError("task workspace changed during targeted pruning")
        if opened_workspace.st_uid != os.geteuid():
            raise WorkspaceError("task workspace is no longer owned by the current user")
        for component in relative.parts[:-1]:
            child = os.open(component, flags, dir_fd=descriptor)
            child_info = os.fstat(child)
            if child_info.st_dev != opened_workspace.st_dev or child_info.st_uid != os.geteuid():
                os.close(child)
                raise WorkspaceError("prune target traverses a mount or foreign-owned directory")
            os.close(descriptor)
            descriptor = child
        target_info = os.stat(relative.name, dir_fd=descriptor, follow_symlinks=False)
        if (
            not stat.S_ISDIR(target_info.st_mode)
            or stat.S_ISLNK(target_info.st_mode)
            or (target_info.st_dev, target_info.st_ino) != (expected_device, expected_inode)
        ):
            raise WorkspaceError("prune target changed during targeted removal")
        shutil.rmtree(relative.name, dir_fd=descriptor)
    except TypeError as error:
        raise WorkspaceError("this Python runtime lacks descriptor-relative safe removal") from error
    finally:
        os.close(descriptor)


def _prune_operation(payload: dict[str, Any], operation_id: str) -> dict[str, Any] | None:
    operations = payload.get("prune_operations", [])
    return next((item for item in operations if item.get("operation_id") == operation_id), None)


def prune_workspace_artifact(
    raw_workspace: str,
    raw_path: str,
    *,
    apply: bool = False,
    retained_paths: list[str] | None = None,
) -> dict[str, Any]:
    """Prune one recognized build/cache directory without closing its task workspace."""
    root = _configured_root()
    workspace = _workspace_path(raw_workspace, root, must_exist=True)
    payload = _read_manifest(workspace, root)
    operations = payload.get("prune_operations", [])
    if any(item.get("status") == "pending" for item in operations):
        raise WorkspaceError("workspace has an interrupted prune; resume it before starting another")
    if len(operations) >= MAX_PRUNE_OPERATIONS:
        raise WorkspaceError("workspace prune history reached its safety limit")
    _check_no_open_files(workspace)
    proposed_retained = set(payload["retained_paths"])
    for raw_retained in retained_paths or []:
        retained = _relative_workspace_path(raw_retained)
        retained_path = workspace / retained
        if not retained_path.exists() or _has_symlink_component(retained_path):
            raise WorkspaceError("retained artifact does not exist inside the workspace")
        proposed_retained.add(retained.as_posix())
    payload["retained_paths"] = sorted(proposed_retained)
    target, relative, info, allocated_bytes, symlinks, hardlinks = _validate_prune_target(
        workspace, payload, raw_path
    )
    report: dict[str, Any] = {
        "workspace": str(workspace),
        "path": relative.as_posix(),
        "task_id": payload["task_id"],
        "dry_run": not apply,
        "estimated_allocated_bytes": allocated_bytes,
        "symlinks_unfollowed": symlinks,
        "internal_hard_link_groups": hardlinks,
        "removed": False,
        "retained_paths": payload["retained_paths"],
    }
    if not apply:
        return report

    operation_id = str(uuid.uuid4())
    operation = {
        "operation_id": operation_id,
        "path": relative.as_posix(),
        "target_device": info.st_dev,
        "target_inode": info.st_ino,
        "estimated_allocated_bytes": allocated_bytes,
        "status": "pending",
        "started_at": _utc_now(),
    }
    operations.append(operation)
    payload["prune_operations"] = operations
    _atomic_json(workspace / MANIFEST_NAME, payload)
    before_free = _available_bytes(root)
    try:
        _remove_workspace_artifact(
            workspace,
            relative,
            expected_device=info.st_dev,
            expected_inode=info.st_ino,
        )
    except (OSError, WorkspaceError) as error:
        raise WorkspaceError(f"prune interrupted; resume operation {operation_id}") from error
    after_free = _available_bytes(root)
    operation.update(
        {
            "status": "removed",
            "completed_at": _utc_now(),
            "observed_volume_free_delta_bytes": max(0, after_free - before_free),
        }
    )
    _atomic_json(workspace / MANIFEST_NAME, payload)
    report.update(
        {
            "operation_id": operation_id,
            "removed": True,
            "observed_volume_free_delta_bytes": operation["observed_volume_free_delta_bytes"],
        }
    )
    return report


def resume_prune_artifact(raw_workspace: str, operation_id: str, *, apply: bool = False) -> dict[str, Any]:
    """Audit or finish a targeted prune recorded in the workspace manifest."""
    root = _configured_root()
    workspace = _workspace_path(raw_workspace, root, must_exist=True)
    payload = _read_manifest(workspace, root)
    try:
        normalized_id = str(uuid.UUID(operation_id))
    except (ValueError, AttributeError) as error:
        raise WorkspaceError("prune operation identity is malformed") from error
    operation = _prune_operation(payload, normalized_id)
    if operation is None:
        raise WorkspaceError("prune operation is not recorded for this workspace")
    if operation["status"] != "pending":
        return {"workspace": str(workspace), "operation_id": normalized_id, "already_complete": True}

    _check_no_open_files(workspace)
    relative = _relative_workspace_path(operation["path"])
    if not _is_generated_output_target(relative):
        raise WorkspaceError("recorded prune target is no longer an allowed generated output")
    for retained in payload["retained_paths"]:
        if _overlaps(relative, Path(retained)):
            raise WorkspaceError("prune target overlaps an explicitly retained artifact")
    target = workspace / relative
    if not os.path.lexists(target):
        report: dict[str, Any] = {
            "workspace": str(workspace),
            "operation_id": normalized_id,
            "path": relative.as_posix(),
            "dry_run": not apply,
            "target_missing": True,
            "removed": False,
        }
        if apply:
            operation.update(
                {
                    "status": "reconciled_absent",
                    "completed_at": _utc_now(),
                    "reconciled_after_interruption": True,
                }
            )
            _atomic_json(workspace / MANIFEST_NAME, payload)
            report.update({"already_absent": True, "removed": True})
        return report

    _, checked_relative, info, allocated_bytes, symlinks, hardlinks = _validate_prune_target(
        workspace, payload, operation["path"]
    )
    if (info.st_dev, info.st_ino) != (operation["target_device"], operation["target_inode"]):
        raise WorkspaceError("recorded prune target identity changed")
    report = {
        "workspace": str(workspace),
        "operation_id": normalized_id,
        "path": checked_relative.as_posix(),
        "dry_run": not apply,
        "estimated_remaining_allocated_bytes": allocated_bytes,
        "symlinks_unfollowed": symlinks,
        "internal_hard_link_groups": hardlinks,
        "removed": False,
    }
    if not apply:
        return report
    before_free = _available_bytes(root)
    try:
        _remove_workspace_artifact(
            workspace,
            checked_relative,
            expected_device=info.st_dev,
            expected_inode=info.st_ino,
        )
    except (OSError, WorkspaceError) as error:
        raise WorkspaceError(f"prune remains interrupted; resume operation {normalized_id}") from error
    after_free = _available_bytes(root)
    operation.update(
        {
            "status": "removed",
            "completed_at": _utc_now(),
            "observed_volume_free_delta_bytes": max(0, after_free - before_free),
        }
    )
    _atomic_json(workspace / MANIFEST_NAME, payload)
    report.update(
        {
            "removed": True,
            "observed_volume_free_delta_bytes": operation["observed_volume_free_delta_bytes"],
        }
    )
    return report


def create_workspace(task_id: str) -> dict[str, Any]:
    root = _configured_root()
    if not TASK_ID.fullmatch(task_id):
        raise WorkspaceError("task id must use the canonical BST-XXX-0000 form")
    workspace_id = str(uuid.uuid4())
    name = f"{task_id.lower()}-{workspace_id}"
    workspace = root / name
    try:
        os.mkdir(workspace, 0o700)
    except FileExistsError as error:
        raise WorkspaceError("generated workspace identifier already exists") from error
    workspace_info = os.lstat(workspace)
    root_info = os.lstat(root)
    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "workspace_id": workspace_id,
        "workspace_name": name,
        "task_id": task_id,
        "root": str(root),
        "root_device": root_info.st_dev,
        "root_inode": root_info.st_ino,
        "owner_uid": os.geteuid(),
        "owner_gid": os.getegid(),
        "workspace_device": workspace_info.st_dev,
        "workspace_inode": workspace_info.st_ino,
        "created_at": _utc_now(),
        "state": "active",
        "retained_paths": [],
    }
    if volume := _volume_id(root):
        payload.update(volume_uuid=volume, root_birth=root_info.st_birthtime,
                       workspace_birth=workspace_info.st_birthtime)
    try:
        _atomic_json(workspace / MANIFEST_NAME, payload)
    except BaseException:
        current = os.lstat(workspace)
        if (current.st_dev, current.st_ino) == (workspace_info.st_dev, workspace_info.st_ino):
            try:
                os.rmdir(workspace)
            except OSError:
                pass
        raise
    return {"workspace": str(workspace), "task_id": task_id, "workspace_id": workspace_id,
            "manifest_sha256": _marker_digest(workspace), "storage": capacity(root)}


def seal_workspace(
    raw_workspace: str,
    *,
    outcome: str,
    checks: dict[str, bool],
    retained_paths: list[str],
) -> dict[str, Any]:
    root = _configured_root()
    workspace = _workspace_path(raw_workspace, root, must_exist=True)
    payload = _read_manifest(workspace, root)
    if payload["state"] != "active":
        raise WorkspaceError("workspace has already been sealed")
    if _pending_prune(payload):
        raise WorkspaceError("resume the interrupted prune before sealing")
    if outcome not in {"completed", "failed", "cancelled"}:
        raise WorkspaceError("outcome must be completed, failed, or cancelled")
    if not isinstance(checks, dict) or set(checks) != set(REQUIRED_CLOSURE) or any(
        checks.get(key) is not True for key in REQUIRED_CLOSURE
    ):
        missing = [key for key in REQUIRED_CLOSURE if checks.get(key) is not True]
        raise WorkspaceError("post-task closure checks are incomplete: " + ", ".join(missing))
    if not isinstance(retained_paths, list):
        raise WorkspaceError("retained artifacts must be provided as a list")
    normalized_retained: list[str] = []
    for raw in retained_paths:
        relative = Path(raw)
        if relative.is_absolute() or ".." in relative.parts or not relative.parts or relative.as_posix() != raw:
            raise WorkspaceError("retained artifact must be a workspace-relative path")
        retained = workspace / relative
        if not retained.exists() or _has_symlink_component(retained):
            raise WorkspaceError("retained artifact does not exist inside the workspace")
        normalized_retained.append(relative.as_posix())
    _check_no_open_files(workspace)
    payload.update(
        {
            "state": "sealed",
            "outcome": outcome,
            "closed_at": _utc_now(),
            "closure_checks": {key: checks[key] for key in REQUIRED_CLOSURE},
            "retained_paths": sorted(set(payload["retained_paths"] + normalized_retained)),
        }
    )
    _atomic_json(workspace / MANIFEST_NAME, payload)
    return {"workspace": str(workspace), "state": "sealed", "outcome": outcome,
            "retained_paths": payload["retained_paths"], "manifest_sha256": _marker_digest(workspace)}


def release_retained_artifacts(raw_workspace: str, *, checks: dict[str, bool]) -> dict[str, Any]:
    """Record that retained artifacts were preserved and verified outside the workspace."""
    root = _configured_root()
    workspace = _workspace_path(raw_workspace, root, must_exist=True)
    payload = _read_manifest(workspace, root)
    if payload["state"] != "sealed":
        raise WorkspaceError("retained artifacts can be released only from a sealed workspace")
    _validate_closure(checks)
    _check_no_open_files(workspace)

    retained = payload["retained_paths"]
    release_record = payload.get("retention_release")
    if not retained:
        if isinstance(release_record, dict):
            return {
                "workspace": str(workspace),
                "already_released": True,
                "released_paths": release_record["paths"],
            }
        raise WorkspaceError("workspace has no retained artifacts to release")
    if release_record is not None:
        raise WorkspaceError("retention release metadata conflicts with pending retained artifacts")

    for raw in retained:
        relative = Path(raw) if isinstance(raw, str) else Path()
        if (
            not isinstance(raw, str)
            or relative.is_absolute()
            or ".." in relative.parts
            or not relative.parts
            or relative.as_posix() != raw
        ):
            raise WorkspaceError("retained artifact metadata is malformed")

    released_at = _utc_now()
    released_paths = sorted(set(retained))
    payload["retained_paths"] = []
    payload["retention_release"] = {
        "paths": released_paths,
        "released_at": released_at,
        "closure_checks": {key: checks[key] for key in REQUIRED_CLOSURE},
    }
    _atomic_json(workspace / MANIFEST_NAME, payload)
    return {
        "workspace": str(workspace),
        "released_paths": released_paths,
        "released_at": released_at,
    }


def _journal_for_name(root: Path, workspace_name: str, *, status: str | None = None) -> Path | None:
    matches: list[Path] = []
    for item in root.iterdir():
        if not CLEANUP_JOURNAL.fullmatch(item.name):
            continue
        try:
            item_info = os.lstat(item)
        except OSError as error:
            raise WorkspaceError("cleanup journal changed during inspection") from error
        if not stat.S_ISREG(item_info.st_mode) or item_info.st_uid != os.geteuid() or item_info.st_nlink != 1:
            raise WorkspaceError("cleanup journal ownership or file type is invalid")
        record, _, _ = _read_bounded_json(item)
        if record.get("workspace_name") == workspace_name and (status is None or record.get("status") == status):
            matches.append(item)
    if len(matches) > 1:
        raise WorkspaceError("multiple cleanup journals match this workspace")
    return matches[0] if matches else None


def _read_journal(path: Path, root: Path) -> dict[str, Any]:
    if path.parent != root or _has_symlink_component(path) or not CLEANUP_JOURNAL.fullmatch(path.name):
        raise WorkspaceError("cleanup journal must be a direct child of the task root")
    try:
        record, info, _ = _read_bounded_json(path)
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise WorkspaceError("cleanup journal is missing or malformed") from error
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
        raise WorkspaceError("cleanup journal ownership or file type is invalid")
    task_id = record.get("task_id")
    workspace_name = record.get("workspace_name")
    if not isinstance(task_id, str) or not TASK_ID.fullmatch(task_id) or not isinstance(workspace_name, str):
        raise WorkspaceError("cleanup journal identity is malformed")
    prefix = f"{task_id.lower()}-"
    try:
        workspace_id = str(uuid.UUID(workspace_name[len(prefix) :])) if workspace_name.startswith(prefix) else ""
    except ValueError as error:
        raise WorkspaceError("cleanup journal workspace identity is malformed") from error
    root_info = os.lstat(root)
    if (
        record.get("schema_version") != SCHEMA_VERSION
        or record.get("root") != str(root)
        or record.get("root_device") != root_info.st_dev
        or record.get("root_inode") != root_info.st_ino
        or record.get("status") not in {"deleting", "removed"}
        or not WORKSPACE_NAME.fullmatch(workspace_name)
        or workspace_name != f"{task_id.lower()}-{workspace_id}"
        or not isinstance(record.get("manifest_sha256"), str)
        or not re.fullmatch(r"[0-9a-f]{64}", record["manifest_sha256"])
        or type(record.get("workspace_device")) is not int
        or type(record.get("workspace_inode")) is not int
        or type(record.get("estimated_allocated_bytes")) is not int
        or record["estimated_allocated_bytes"] < 0
    ):
        raise WorkspaceError("cleanup journal does not match the configured task root")
    return record


def cleanup_workspace(raw_workspace: str, *, apply: bool = False) -> dict[str, Any]:
    root = _configured_root()
    workspace = _workspace_path(raw_workspace, root, must_exist=False)
    if not workspace.exists():
        journal = _journal_for_name(root, workspace.name, status="removed")
        if journal:
            return {"workspace": str(workspace), "already_removed": True, "journal": journal.name}
        raise WorkspaceError("workspace is missing and has no verified removal journal")
    payload = _read_manifest(workspace, root)
    if payload["state"] != "sealed":
        raise WorkspaceError("only sealed task-owned workspaces may be cleaned")
    _validate_closure(payload.get("closure_checks"))
    if _pending_prune(payload):
        raise WorkspaceError("resume the interrupted prune before cleanup")
    if payload.get("retained_paths"):
        raise WorkspaceError("workspace contains explicitly retained artifacts")
    prior_journal = _journal_for_name(root, workspace.name)
    if prior_journal:
        prior = _read_journal(prior_journal, root)
        if prior.get("status") == "deleting":
            raise WorkspaceError(f"cleanup was interrupted; resume using {prior_journal}")
        raise WorkspaceError("workspace name already has a completed cleanup receipt")
    _check_no_open_files(workspace)
    allocated_bytes, symlink_count, hardlink_groups = _allocated_tree(workspace)
    report: dict[str, Any] = {
        "workspace": str(workspace),
        "task_id": payload["task_id"],
        "dry_run": not apply,
        "estimated_allocated_bytes": allocated_bytes,
        "symlinks_unfollowed": symlink_count,
        "internal_hard_link_groups": hardlink_groups,
        "removed": False,
    }
    if not apply:
        return report
    before_free = _available_bytes(root)
    root_fd = os.open(root, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0))
    try:
        root_fd_info = os.fstat(root_fd)
        current_root_info = os.lstat(root)
        if (root_fd_info.st_dev, root_fd_info.st_ino) != (current_root_info.st_dev, current_root_info.st_ino):
            raise WorkspaceError("task root changed during cleanup")
        current_workspace_info = os.stat(workspace.name, dir_fd=root_fd, follow_symlinks=False)
        if (current_workspace_info.st_dev, current_workspace_info.st_ino) != (
            payload["workspace_device"], payload["workspace_inode"]
        ):
            raise WorkspaceError("workspace identity changed during cleanup")
        journal_path = root / f".bystore-task-cleanup-{uuid.uuid4()}.json"
        journal = {
            "schema_version": SCHEMA_VERSION,
            "root": str(root),
            "root_device": root_fd_info.st_dev,
            "root_inode": root_fd_info.st_ino,
            "workspace_name": workspace.name,
            "task_id": payload["task_id"],
            "manifest_sha256": _marker_digest(workspace),
            "workspace_device": current_workspace_info.st_dev,
            "workspace_inode": current_workspace_info.st_ino,
            "estimated_allocated_bytes": allocated_bytes,
            "status": "deleting",
            "started_at": _utc_now(),
        }
        _atomic_json(journal_path, journal)
        try:
            _remove_workspace_at_root(workspace.name, root_fd)
        except OSError as error:
            raise WorkspaceError(f"cleanup interrupted; resume using {journal_path}") from error
    finally:
        os.close(root_fd)
    after_free = _available_bytes(root)
    journal.update(
        {
            "status": "removed",
            "completed_at": _utc_now(),
            "observed_volume_free_delta_bytes": max(0, after_free - before_free),
        }
    )
    _atomic_json(journal_path, journal)
    report.update(
        {
            "removed": True,
            "journal": str(journal_path),
            "observed_volume_free_delta_bytes": journal["observed_volume_free_delta_bytes"],
        }
    )
    return report


def resume_cleanup(raw_journal: str, *, apply: bool = False) -> dict[str, Any]:
    root = _configured_root()
    journal_path = _absolute_path(raw_journal, label="journal")
    record = _read_journal(journal_path, root)
    if record["status"] == "removed":
        return {"journal": str(journal_path), "already_removed": True}
    workspace = root / record["workspace_name"]
    workspace = _workspace_path(str(workspace), root, must_exist=False)
    for protected in _protected_paths():
        if _overlaps(workspace, protected):
            raise WorkspaceError("interrupted workspace overlaps protected storage")
    if not workspace.exists():
        record.update({"status": "removed", "completed_at": _utc_now(), "observed_volume_free_delta_bytes": None,
                       "reconciled_after_interruption": True})
        _atomic_json(journal_path, record)
        return {"journal": str(journal_path), "already_removed": True, "free_delta_unknown": True}
    workspace_info = os.lstat(workspace)
    if (workspace_info.st_dev, workspace_info.st_ino) != (record["workspace_device"], record["workspace_inode"]):
        raise WorkspaceError("interrupted workspace identity no longer matches its cleanup journal")
    manifest_path = workspace / MANIFEST_NAME
    try:
        os.lstat(manifest_path)
    except FileNotFoundError:
        manifest_exists = False
    else:
        manifest_exists = True
    if manifest_exists:
        manifest = _read_manifest(workspace, root)
        digest = _marker_digest(workspace)
        if digest != record["manifest_sha256"]:
            raise WorkspaceError("workspace ownership metadata changed after cleanup was journaled")
        if manifest["task_id"] != record["task_id"] or manifest["state"] != "sealed":
            raise WorkspaceError("interrupted workspace no longer matches its sealed task record")
    _check_no_open_files(workspace)
    allocated_bytes, symlink_count, hardlink_groups = _allocated_tree(workspace)
    report: dict[str, Any] = {
        "workspace": str(workspace),
        "journal": str(journal_path),
        "dry_run": not apply,
        "remaining_allocated_bytes": allocated_bytes,
        "symlinks_unfollowed": symlink_count,
        "internal_hard_link_groups": hardlink_groups,
        "removed": False,
    }
    if not apply:
        return report
    before_free = _available_bytes(root)
    root_fd = os.open(root, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0))
    try:
        root_fd_info = os.fstat(root_fd)
        if (root_fd_info.st_dev, root_fd_info.st_ino) != (record["root_device"], record["root_inode"]):
            raise WorkspaceError("task root identity no longer matches the cleanup journal")
        current_workspace_info = os.stat(workspace.name, dir_fd=root_fd, follow_symlinks=False)
        if (current_workspace_info.st_dev, current_workspace_info.st_ino) != (
            record["workspace_device"], record["workspace_inode"]
        ):
            raise WorkspaceError("interrupted workspace identity changed")
        try:
            _remove_workspace_at_root(workspace.name, root_fd)
        except OSError as error:
            raise WorkspaceError(f"cleanup remains interrupted; resume using {journal_path}") from error
    finally:
        os.close(root_fd)
    after_free = _available_bytes(root)
    delta = max(0, after_free - before_free)
    record.update({"status": "removed", "completed_at": _utc_now(), "observed_volume_free_delta_bytes": delta})
    _atomic_json(journal_path, record)
    report.update({"removed": True, "observed_volume_free_delta_bytes": delta})
    return report


def _closure_checks(args: argparse.Namespace) -> dict[str, bool]:
    return {
        "validation_complete": args.validation_complete,
        "logs_collected": args.logs_collected,
        "evidence_published": args.evidence_published,
        "evidence_verified": args.evidence_verified,
        "roadmap_regenerated": args.roadmap_regenerated,
        "receipts_current": args.receipts_current,
        "required_artifacts_preserved": args.required_artifacts_preserved,
        "reference_audit_complete": args.reference_audit_complete,
        "no_active_processes": args.no_active_processes,
    }


def _add_closure_args(parser: argparse.ArgumentParser) -> None:
    for name in REQUIRED_CLOSURE:
        parser.add_argument(f"--{name.replace('_', '-')}", action="store_true", dest=name)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    audit = commands.add_parser("inventory", help="read-only capacity and task build inventory")
    audit.add_argument("--workspace", help="inspect all build variants in this exact owned workspace")
    audit.add_argument("--preflight", action="store_true", help="exit 3 if projected available capacity is below 30 GB")
    audit.add_argument("--projected-peak-bytes", default="0", help="planned additional bytes on the task volume")
    storage = commands.add_parser("preflight", help="check the 30 GB reserve across development and output volumes")
    storage.add_argument("--volume", nargs=2, action="append", required=True, metavar=("PATH", "PEAK_BYTES"),
                         help="existing path and its additional peak allocation; volumes may be repeated")
    rebind = commands.add_parser("rebind", help="review a verified workspace after a volume remount")
    rebind.add_argument("--workspace", required=True)
    rebind.add_argument("--manifest-sha256", required=True, help="digest from the independent prior receipt")
    rebind.add_argument("--apply", action="store_true")
    create = commands.add_parser("create", help="create a unique task-owned workspace")
    create.add_argument("--task-id", required=True)

    seal = commands.add_parser("seal", help="record post-task cleanup checks")
    seal.add_argument("--workspace", required=True)
    seal.add_argument("--outcome", required=True, choices=("completed", "failed", "cancelled"))
    _add_closure_args(seal)
    seal.add_argument("--retain", action="append", default=[], help="keep this workspace-relative artifact")

    release = commands.add_parser(
        "release-retained",
        help="record that retained artifacts were preserved and verified outside the workspace",
    )
    release.add_argument("--workspace", required=True)
    _add_closure_args(release)

    prune = commands.add_parser(
        "prune",
        help="audit or remove one recognized generated build/cache directory while retaining its workspace",
    )
    prune.add_argument("--workspace", required=True)
    prune.add_argument("--path", required=True, help="generated build/cache path relative to the workspace")
    prune.add_argument(
        "--retain",
        action="append",
        default=[],
        help="preserve this workspace-relative artifact in the task manifest (repeatable)",
    )
    prune.add_argument("--apply", action="store_true", help="remove after every safety check passes")

    resume_prune = commands.add_parser(
        "resume-prune",
        help="audit or resume a targeted prune recorded in the workspace manifest",
    )
    resume_prune.add_argument("--workspace", required=True)
    resume_prune.add_argument("--operation-id", required=True)
    resume_prune.add_argument("--apply", action="store_true", help="resume the previously authorized prune")

    cleanup = commands.add_parser("cleanup", help="audit a sealed workspace; removal requires --apply")
    cleanup.add_argument("--workspace", required=True)
    cleanup.add_argument("--apply", action="store_true", help="remove after every safety check passes")

    resume = commands.add_parser("resume", help="audit or resume an interrupted cleanup journal")
    resume.add_argument("--journal", required=True)
    resume.add_argument("--apply", action="store_true", help="resume the previously authorized cleanup")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.command == "inventory":
            result = inventory(args.workspace, projected_peak_bytes=_byte_count(args.projected_peak_bytes))
            if args.preflight and result["low_space"]:
                print(json.dumps(result, sort_keys=True))
                return 3
        elif args.command == "preflight":
            reports = volume_preflight([(_absolute_path(path, label="volume path"), _byte_count(peak))
                                        for path, peak in args.volume])
            result = {"volumes": reports}
            if any(report["low_space"] for report in reports):
                print(json.dumps(result, sort_keys=True))
                return 3
        elif args.command == "rebind":
            result = rebind_workspace(args.workspace, args.manifest_sha256, apply=args.apply)
        elif args.command == "create":
            result = create_workspace(args.task_id)
        elif args.command == "seal":
            result = seal_workspace(
                args.workspace,
                outcome=args.outcome,
                checks=_closure_checks(args),
                retained_paths=args.retain,
            )
        elif args.command == "release-retained":
            result = release_retained_artifacts(
                args.workspace,
                checks=_closure_checks(args),
            )
        elif args.command == "prune":
            result = prune_workspace_artifact(
                args.workspace,
                args.path,
                apply=args.apply,
                retained_paths=args.retain,
            )
        elif args.command == "resume-prune":
            result = resume_prune_artifact(args.workspace, args.operation_id, apply=args.apply)
        elif args.command == "cleanup":
            result = cleanup_workspace(args.workspace, apply=args.apply)
        elif args.command == "resume":
            result = resume_cleanup(args.journal, apply=args.apply)
        else:
            raise WorkspaceError("unknown command")
        if args.command in {"prune", "resume-prune", "release-retained"}:
            result["manifest_sha256"] = _marker_digest(Path(result["workspace"]))
        print(json.dumps(result, sort_keys=True))
        return 0
    except (WorkspaceError, OSError) as error:
        print(json.dumps({"error": str(error)}, sort_keys=True), file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
