#!/usr/bin/env python3
"""Publish completed evidence artifacts without replacing an existing path."""

import argparse
import ctypes
from dataclasses import asdict, dataclass
import errno
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import sys
import uuid


class EvidencePublicationError(Exception):
    """An evidence candidate could not be safely published."""


class UnsafeEvidencePath(EvidencePublicationError):
    """A destination or candidate is not a confined regular file path."""


class EvidenceDestinationConflict(EvidencePublicationError):
    """A published identity already exists with different bytes."""


@dataclass(frozen=True)
class Publication:
    path: str
    sha256: str
    size: int
    status: str
    validation_exit_code: int
    validation_result: str


def _directory_flags():
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    directory = getattr(os, "O_DIRECTORY", 0)
    if not nofollow or not directory or not hasattr(os, "supports_dir_fd"):
        raise EvidencePublicationError("descriptor-relative no-follow directory access is unavailable")
    return os.O_RDONLY | nofollow | directory


def _open_absolute_directory(path):
    directory = Path(path)
    if not directory.is_absolute():
        raise UnsafeEvidencePath("evidence root must be an absolute directory")
    flags = _directory_flags()
    try:
        descriptor = os.open(directory.anchor, flags)
    except OSError as error:
        raise UnsafeEvidencePath("evidence root cannot be opened safely") from error
    try:
        for component in directory.parts[1:]:
            child = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        if not stat.S_ISDIR(os.fstat(descriptor).st_mode):
            raise UnsafeEvidencePath("evidence root is not a directory")
        return descriptor
    except OSError as error:
        os.close(descriptor)
        raise UnsafeEvidencePath("evidence root contains a missing or symlinked component") from error
    except BaseException:
        os.close(descriptor)
        raise


def _relative_components(relative_path):
    if (not isinstance(relative_path, str) or not relative_path or "\\" in relative_path
            or "\x00" in relative_path):
        raise UnsafeEvidencePath("artifact destination must be a portable relative path")
    parsed = PurePosixPath(relative_path)
    if (parsed.is_absolute() or str(parsed) != relative_path
            or any(component in {"", ".", ".."} for component in parsed.parts)):
        raise UnsafeEvidencePath("artifact destination must be a normalized relative path")
    return parsed.parts


def _open_parent(root_fd, components):
    flags = _directory_flags()
    parent = os.dup(root_fd)
    try:
        for component in components[:-1]:
            try:
                child = os.open(component, flags, dir_fd=parent)
            except FileNotFoundError:
                try:
                    os.mkdir(component, 0o700, dir_fd=parent)
                except FileExistsError:
                    pass
                child = os.open(component, flags, dir_fd=parent)
            os.close(parent)
            parent = child
        if not stat.S_ISDIR(os.fstat(parent).st_mode):
            raise UnsafeEvidencePath("artifact parent is not a directory")
        return parent
    except OSError as error:
        os.close(parent)
        raise UnsafeEvidencePath("artifact parent is missing or contains a symlink") from error
    except BaseException:
        os.close(parent)
        raise


def _stat_signature(metadata):
    return (metadata.st_dev, metadata.st_ino, metadata.st_mode, metadata.st_size,
            getattr(metadata, "st_mtime_ns", metadata.st_mtime))


def _hash_descriptor(descriptor):
    digest = hashlib.sha256()
    os.lseek(descriptor, 0, os.SEEK_SET)
    size = 0
    while True:
        block = os.read(descriptor, 1024 * 1024)
        if not block:
            break
        digest.update(block)
        size += len(block)
    return digest.hexdigest(), size


def _stable_descriptor_hash(descriptor, label):
    before = os.fstat(descriptor)
    if not stat.S_ISREG(before.st_mode):
        raise UnsafeEvidencePath(f"{label} must be a regular file")
    result = _hash_descriptor(descriptor)
    after = os.fstat(descriptor)
    if _stat_signature(before) != _stat_signature(after) or result[1] != after.st_size:
        raise EvidencePublicationError(f"{label} changed while being read")
    return result


def _sync_file(descriptor):
    os.fsync(descriptor)


def _sync_directory(descriptor):
    os.fsync(descriptor)


def _rename_exclusive(parent_fd, source, destination):
    """Atomically promote a same-directory file without a hard-link alias."""
    if sys.platform != "darwin":
        raise EvidencePublicationError("atomic descriptor-relative no-replace rename is unavailable")
    try:
        renameatx_np = getattr(ctypes.CDLL(None, use_errno=True), "renameatx_np")
    except (AttributeError, OSError) as error:
        raise EvidencePublicationError("atomic descriptor-relative no-replace rename is unavailable") from error
    renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p,
                             ctypes.c_uint]
    renameatx_np.restype = ctypes.c_int
    # RENAME_EXCL is the Darwin no-replace operation. The temporary inode is
    # renamed into place rather than linked, so it never authorizes a second
    # directory entry for the published destination.
    result = renameatx_np(parent_fd, os.fsencode(source), parent_fd, os.fsencode(destination), 0x00000004)
    if result == 0:
        return
    error_number = ctypes.get_errno()
    if error_number == errno.EEXIST:
        raise FileExistsError(error_number, os.strerror(error_number), destination)
    raise OSError(error_number, os.strerror(error_number), destination)


def _open_existing(parent_fd, leaf):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(leaf, flags, dir_fd=parent_fd)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise UnsafeEvidencePath("existing destination is not a safely readable regular file") from error
    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode):
            raise UnsafeEvidencePath("existing destination is not a regular file")
        if metadata.st_nlink != 1:
            raise UnsafeEvidencePath("existing destination has an unaccounted hard-link alias")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def _write_all(descriptor, data):
    view = memoryview(data)
    while view:
        written = os.write(descriptor, view)
        if written <= 0:
            raise OSError("short write while staging evidence")
        view = view[written:]


def _link_staged_file(parent_fd, temporary, destination):
    _rename_exclusive(parent_fd, temporary, destination)


def _verify_destination_matches_descriptor(parent_fd, leaf, descriptor, digest, size):
    staged = os.fstat(descriptor)
    try:
        destination = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
    except OSError as error:
        raise UnsafeEvidencePath("published destination could not be verified") from error
    if (not stat.S_ISREG(destination.st_mode)
            or (destination.st_dev, destination.st_ino) != (staged.st_dev, staged.st_ino)
            or destination.st_nlink != 1 or staged.st_nlink != 1):
        raise UnsafeEvidencePath("published destination identity or link state changed")
    actual_digest, actual_size = _stable_descriptor_hash(descriptor, "published artifact")
    if actual_digest != digest or actual_size != size:
        raise EvidencePublicationError("published destination digest verification failed")
    after = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
    if ((after.st_dev, after.st_ino) != (staged.st_dev, staged.st_ino)
            or after.st_nlink != 1):
        raise UnsafeEvidencePath("published destination changed during verification")


def _remove_owned_staging(parent_fd, temporary, descriptor):
    """Remove only this call's still-identical, single-link staging file."""
    try:
        named = os.stat(temporary, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return False
    opened = os.fstat(descriptor)
    if (not stat.S_ISREG(named.st_mode) or named.st_nlink != 1
            or (named.st_dev, named.st_ino) != (opened.st_dev, opened.st_ino)):
        raise UnsafeEvidencePath("staging name no longer identifies this publisher's file")
    os.unlink(temporary, dir_fd=parent_fd)
    _sync_directory(parent_fd)
    return True


def _compare_existing(parent_fd, leaf, candidate_digest, candidate_size, relative_path,
                      validation_exit_code):
    descriptor = _open_existing(parent_fd, leaf)
    if descriptor is None:
        return None
    try:
        existing_digest, existing_size = _stable_descriptor_hash(descriptor, "published artifact")
        _verify_destination_matches_descriptor(parent_fd, leaf, descriptor, existing_digest, existing_size)
        _sync_file(descriptor)
        _sync_directory(parent_fd)
        _verify_destination_matches_descriptor(parent_fd, leaf, descriptor, existing_digest, existing_size)
        if existing_digest == candidate_digest and existing_size == candidate_size:
            return Publication(relative_path, existing_digest, existing_size, "reused-identical",
                               validation_exit_code,
                               "passed" if validation_exit_code == 0 else "failed")
        raise EvidenceDestinationConflict(
            f"published evidence path already contains different bytes: {relative_path}")
    finally:
        os.close(descriptor)


def publish_artifact(candidate_path, evidence_root, relative_path, *, validation_exit_code,
                     validation_completed):
    """Publish or verify exact bytes, never replacing an existing destination.

    The caller must invoke this only after its validation command has exited and
    closed its output. A nonzero exit is retained as failed evidence. Temporary
    and destination operations are descriptor-relative; Darwin's exclusive
    same-directory rename supplies atomic create-if-absent semantics without a
    retained staging hard-link alias.
    """
    if not isinstance(validation_completed, bool) or not validation_completed:
        raise EvidencePublicationError("validation command must be explicitly marked complete")
    if not isinstance(validation_exit_code, int) or isinstance(validation_exit_code, bool):
        raise EvidencePublicationError("validation command exit code is required")
    components = _relative_components(relative_path)
    try:
        evidence_boundary = Path(evidence_root).resolve(strict=True)
        candidate_boundary = Path(candidate_path).resolve(strict=True)
    except OSError as error:
        raise EvidencePublicationError("candidate or evidence root is unavailable") from error
    if candidate_boundary.is_relative_to(evidence_boundary):
        raise UnsafeEvidencePath("working candidate must be outside the published evidence root")
    candidate_flags = (os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
                       | getattr(os, "O_NONBLOCK", 0))
    try:
        candidate_fd = os.open(os.fspath(candidate_path), candidate_flags)
    except OSError as error:
        raise EvidencePublicationError("candidate cannot be opened as a no-follow file") from error
    root_fd = None
    parent_fd = None
    try:
        candidate_digest, candidate_size = _stable_descriptor_hash(candidate_fd, "candidate")
        root_fd = _open_absolute_directory(evidence_root)
        parent_fd = _open_parent(root_fd, components)
        leaf = components[-1]
        existing = _compare_existing(parent_fd, leaf, candidate_digest, candidate_size, relative_path,
                                     validation_exit_code)
        if existing is not None:
            return existing

        temporary = f".bystore-evidence-{uuid.uuid4().hex}.tmp"
        flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        try:
            temporary_fd = os.open(temporary, flags, 0o600, dir_fd=parent_fd)
        except OSError as error:
            raise EvidencePublicationError("could not create an exclusive staging artifact") from error
        published = False
        result = None
        operation_error = None
        try:
            # Persist the temporary directory entry, then its contents, before
            # exclusive rename. The post-rename directory sync persists both
            # destination publication and removal of the temporary name.
            _sync_directory(parent_fd)
            os.lseek(candidate_fd, 0, os.SEEK_SET)
            candidate_before = os.fstat(candidate_fd)
            copy_digest = hashlib.sha256()
            copy_size = 0
            while True:
                block = os.read(candidate_fd, 1024 * 1024)
                if not block:
                    break
                _write_all(temporary_fd, block)
                copy_digest.update(block)
                copy_size += len(block)
            if copy_digest.hexdigest() != candidate_digest or copy_size != candidate_size:
                raise EvidencePublicationError("candidate changed while it was staged")
            after_copy = os.fstat(candidate_fd)
            if (_stat_signature(candidate_before) != _stat_signature(after_copy)
                    or after_copy.st_size != candidate_size):
                raise EvidencePublicationError("candidate changed while it was staged")
            _sync_file(temporary_fd)
            staged_digest, staged_size = _stable_descriptor_hash(temporary_fd, "staged artifact")
            if staged_digest != candidate_digest or staged_size != candidate_size:
                raise EvidencePublicationError("staged artifact verification failed")
            if os.fstat(temporary_fd).st_nlink != 1:
                raise UnsafeEvidencePath("staged artifact acquired an unaccounted hard-link alias")
            try:
                _link_staged_file(parent_fd, temporary, leaf)
                published = True
            except FileExistsError:
                existing = _compare_existing(parent_fd, leaf, candidate_digest, candidate_size, relative_path,
                                             validation_exit_code)
                if existing is not None:
                    result = existing
                else:
                    raise EvidenceDestinationConflict(
                        f"another publisher reserved the evidence path: {relative_path}")
            if published:
                try:
                    _sync_directory(parent_fd)
                    _verify_destination_matches_descriptor(parent_fd, leaf, temporary_fd,
                                                            staged_digest, staged_size)
                except OSError as error:
                    raise EvidencePublicationError(
                        "publication completed but directory durability or final identity is uncertain; "
                        "destination may require exact retry reconciliation") from error
                result = Publication(relative_path, staged_digest, staged_size, "published", validation_exit_code,
                                     "passed" if validation_exit_code == 0 else "failed")
        except BaseException as error:
            operation_error = error
        finally:
            cleanup_error = None
            if not published:
                try:
                    _remove_owned_staging(parent_fd, temporary, temporary_fd)
                except FileNotFoundError:
                    pass
                except BaseException as error:
                    cleanup_error = cleanup_error or error
            try:
                os.close(temporary_fd)
            except OSError as error:
                cleanup_error = cleanup_error or error
            if cleanup_error is not None:
                if published:
                    raise EvidencePublicationError(
                        "publication completed but descriptor close failed; destination may require exact retry "
                        "reconciliation") from cleanup_error
                raise EvidencePublicationError(
                    "staging cleanup or its directory synchronization failed; publication was not confirmed") from cleanup_error
        if operation_error is not None:
            if isinstance(operation_error, EvidencePublicationError):
                raise operation_error
            if isinstance(operation_error, OSError):
                outcome = "; destination may require exact retry reconciliation" if published else ""
                raise EvidencePublicationError(f"evidence publication failed{outcome}") from operation_error
            raise operation_error
        if result is None:
            raise EvidencePublicationError("evidence publication ended without a verified result")
        return result
    except EvidencePublicationError:
        raise
    except OSError as error:
        raise EvidencePublicationError("evidence publication could not complete safely") from error
    finally:
        if parent_fd is not None:
            os.close(parent_fd)
        if root_fd is not None:
            os.close(root_fd)
        os.close(candidate_fd)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", required=True, type=Path, help="finalized validation output file")
    parser.add_argument("--path", required=True, help="portable path relative to BYSTORE_EVIDENCE_ROOT")
    parser.add_argument("--evidence-root", type=Path,
                        default=os.environ.get("BYSTORE_EVIDENCE_ROOT"),
                        help="override the configured external evidence root")
    parser.add_argument("--validation-exit-code", required=True, type=int,
                        help="exit code of the completed validation command")
    parser.add_argument("--validation-complete", required=True, action="store_true",
                        help="assert that the validation process exited and closed its output")
    args = parser.parse_args(argv)
    if args.evidence_root is None:
        parser.error("set BYSTORE_EVIDENCE_ROOT or pass --evidence-root")
    try:
        published = publish_artifact(args.candidate, args.evidence_root, args.path,
                                     validation_exit_code=args.validation_exit_code,
                                     validation_completed=args.validation_complete)
    except EvidencePublicationError as error:
        print(f"evidence publication rejected: {error}", file=sys.stderr)
        return 1
    print(json.dumps(asdict(published), sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
