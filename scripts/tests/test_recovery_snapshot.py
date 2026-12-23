"""Recovery snapshots must preserve and rehearse the actual Git working state."""

from __future__ import annotations

import base64
import errno
import hashlib
import json
import os
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import tempfile
import unittest
import uuid
import shutil
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_snapshot


def git(root: Path, *arguments: str, input_bytes: bytes | None = None) -> bytes:
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", LC_ALL="C")
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"):
        env.pop(key, None)
    result = subprocess.run(
        ["git", *arguments], cwd=root, env=env, input=input_bytes,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if result.returncode:
        raise AssertionError(f"Git {arguments[0]} failed ({result.returncode})")
    return result.stdout


class RecoverySnapshotTests(unittest.TestCase):
    def setUp(self):
        configured_tmp = os.environ.get("BYSTORE_TASK_TMP_ROOT")
        if configured_tmp and Path(configured_tmp).is_dir():
            self.temp = tempfile.TemporaryDirectory(prefix="cfg0021-recovery-test-", dir=configured_tmp)
        else:
            self.temp = tempfile.TemporaryDirectory(prefix="cfg0021-recovery-test-")
        self.root = Path(self.temp.name)
        self.repo = self.root / "repository"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "dev")
        git(self.repo, "config", "user.name", "Recovery Fixture")
        git(self.repo, "config", "user.email", "recovery-fixture@example.invalid")
        self._seed()
        self.snapshots = self.root / "snapshots"
        self.snapshots.mkdir()
        self.rehearsals = self.root / "rehearsals"
        self.rehearsals.mkdir()

    def tearDown(self):
        self.temp.cleanup()

    def _seed(self):
        files = {
            "tracked.txt": b"base\n",
            "staged-delete.txt": b"delete in index\n",
            "unstaged-delete.txt": b"delete in worktree\n",
            "rename-source.txt": b"rename me\n",
            "both.txt": b"base both\n",
            "mode.sh": b"#!/bin/sh\nexit 0\n",
            "binary.dat": b"\x00\x01\x02base\xff",
        }
        for name, content in files.items():
            path = self.repo / name
            path.write_bytes(content)
            path.chmod(0o644)
        git(self.repo, "add", "--all")
        git(self.repo, "commit", "-qm", "fixture baseline")

    def _destination(self, label="snapshot"):
        destination = self.snapshots / f"{label}-{uuid.uuid4().hex}"
        return destination

    def _create(self, destination=None, fault_hook=None):
        return recovery_snapshot.create_snapshot(
            self.repo, destination or self._destination(),
            rehearsal_parent=self.rehearsals, fault_hook=fault_hook, preserve_rehearsal=True,
        )

    def _set_manifest(self, snapshot: Path, mutate):
        path = snapshot / "manifest.json"
        manifest = json.loads(path.read_text())
        mutate(manifest)
        raw = (json.dumps(manifest, ensure_ascii=True, sort_keys=True, indent=2) + "\n").encode()
        path.write_bytes(raw)
        (snapshot / "manifest.sha256").write_text(hashlib.sha256(raw).hexdigest() + "  manifest.json\n")

    def _references(self, repository=None):
        output = git(
            repository or self.repo, "for-each-ref",
            "--format=%(refname)%00%(objectname)%00%(symref)",
        )
        return [tuple(line.split(b"\0")) for line in output.splitlines()]

    def test_clean_repository_is_verified_and_replayed_without_source_changes(self):
        before_status = git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        index = self.repo / ".git" / "index"
        before_index = hashlib.sha256(index.read_bytes()).hexdigest()
        destination = self._destination("clean")
        result = self._create(destination)
        manifest = recovery_snapshot.verify_snapshot(destination)
        self.assertEqual(result["rehearsal"], "PASS")
        self.assertEqual(manifest["verification"]["rehearsal"], "passed")
        self.assertEqual(manifest["repository_identity"]["branch"], "dev")
        self.assertEqual(manifest["repository_identity"]["head"], git(self.repo, "rev-parse", "HEAD").decode().strip())
        self.assertEqual(git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all"), before_status)
        self.assertEqual(hashlib.sha256(index.read_bytes()).hexdigest(), before_index)
        self.assertTrue(Path(result["rehearsal_path"]).is_dir())
        self.assertFalse(result["rehearsal_cleaned"])

    def test_successful_create_cleans_temporary_rehearsal(self):
        destination = self._destination("cleanup-rehearsal")
        result = recovery_snapshot.create_snapshot(
            self.repo, destination, rehearsal_parent=self.rehearsals,
        )
        self.assertTrue(result["rehearsal_cleaned"])
        self.assertFalse(Path(result["rehearsal_path"]).exists())
        self.assertEqual(recovery_snapshot.verify_snapshot(destination)["verification"]["rehearsal"], "passed")

    def test_failed_rehearsal_removes_private_partial_destination(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        destination = self.rehearsals / "partial-recovery"
        observed = []

        def fail_after_private_creation(point, path):
            if point == "after_private_destination_creation":
                observed.append(path)
                raise recovery_snapshot.SnapshotError("injected interrupted recovery")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "injected interrupted"):
            recovery_snapshot._replay_snapshot(
                snapshot, manifest, destination, fault_hook=fail_after_private_creation,
            )
        self.assertEqual(observed, [destination])
        self.assertFalse(destination.exists())

    def test_staged_unstaged_deleted_renamed_binary_and_mode_states_round_trip(self):
        (self.repo / "tracked.txt").write_bytes(b"staged version\n")
        (self.repo / "both.txt").write_bytes(b"staged both\n")
        git(self.repo, "add", "tracked.txt", "both.txt")
        (self.repo / "both.txt").write_bytes(b"working-tree version\n")
        git(self.repo, "rm", "-q", "staged-delete.txt")
        (self.repo / "unstaged-delete.txt").unlink()
        git(self.repo, "mv", "rename-source.txt", "renamed.txt")
        (self.repo / "binary.dat").write_bytes(b"\x00\xff\x00new binary\x80")
        (self.repo / "mode.sh").chmod(0o755)
        (self.repo / "staged-new.txt").write_bytes(b"staged add\n")
        git(self.repo, "add", "staged-new.txt")
        original_status = git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        result = self._create()
        restored = Path(result["rehearsal_path"])
        self.assertEqual(git(restored, "status", "--porcelain=v1", "-z", "--untracked-files=all"), original_status)
        self.assertEqual((restored / "both.txt").read_bytes(), b"working-tree version\n")
        self.assertFalse((restored / "staged-delete.txt").exists())
        self.assertFalse((restored / "unstaged-delete.txt").exists())
        self.assertTrue((restored / "renamed.txt").exists())
        self.assertEqual((restored / "binary.dat").read_bytes(), b"\x00\xff\x00new binary\x80")
        self.assertEqual(stat.S_IMODE((restored / "mode.sh").stat().st_mode), 0o755)
        self.assertEqual((restored / "staged-new.txt").read_bytes(), b"staged add\n")
        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        self.assertTrue(manifest["worktrees"][0]["staged_patch_sha256"])
        self.assertTrue(manifest["worktrees"][0]["unstaged_patch_sha256"])

    def test_untracked_unicode_binary_empty_tabs_newlines_leading_hyphen_and_symlink_round_trip(self):
        paths = [
            "folder with spaces/üñicode.txt",
            "folder with spaces/name\twith-tab.txt",
            "name\nwith-newline.txt",
            "-leading-hyphen.txt",
            "empty.bin",
            "executable.sh",
            "target.txt",
            "link-to-target",
        ]
        contents = {
            paths[0]: "café π\n".encode(),
            paths[1]: b"tabbed",
            paths[2]: b"newline path",
            paths[3]: b"leading dash",
            paths[4]: b"",
            paths[5]: b"#!/bin/sh\nexit 0\n",
            paths[6]: b"target contents",
        }
        for name, data in contents.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (self.repo / paths[5]).chmod(0o755)
        os.symlink("target.txt", self.repo / paths[7])
        original_status = git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        result = self._create()
        restored = Path(result["rehearsal_path"])
        self.assertEqual(git(restored, "status", "--porcelain=v1", "-z", "--untracked-files=all"), original_status)
        for name, expected in contents.items():
            self.assertEqual((restored / name).read_bytes(), expected)
        self.assertEqual(stat.S_IMODE((restored / paths[5]).stat().st_mode), 0o755)
        self.assertTrue((restored / paths[7]).is_symlink())
        self.assertEqual(os.readlink(restored / paths[7]), "target.txt")

    def test_untracked_symbolic_link_is_copied_without_following_external_target(self):
        secret = self.root / "outside-sensitive-fixture"
        secret.write_bytes(b"outside target bytes")
        os.symlink(str(secret), self.repo / "outside-link")
        result = self._create()
        restored = Path(result["rehearsal_path"]) / "outside-link"
        self.assertTrue(restored.is_symlink())
        self.assertEqual(os.readlink(restored), str(secret))
        self.assertFalse((Path(result["rehearsal_path"]) / "outside-sensitive-fixture").exists())

    def test_ignored_files_are_counted_but_not_collected(self):
        (self.repo / ".gitignore").write_text("*.private-cache\n")
        git(self.repo, "add", ".gitignore")
        git(self.repo, "commit", "-qm", "ignore local cache")
        ignored = self.repo / "local.private-cache"
        ignored.write_bytes(b"excluded fixture")
        result = self._create()
        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        self.assertEqual(manifest["worktrees"][0]["ignored_file_count_excluded"], 1)
        restored = Path(result["rehearsal_path"])
        self.assertFalse((restored / ignored.name).exists())

    def test_all_linked_worktree_states_are_preserved(self):
        linked = self.root / "linked worktree ü"
        git(self.repo, "worktree", "add", "--detach", str(linked), "HEAD")
        (linked / "tracked.txt").write_bytes(b"linked change\n")
        (linked / "linked-test.swift").write_text("untracked linked state\n")
        (self.repo / "main-test.swift").write_text("untracked main state\n")
        result = self._create()
        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        self.assertEqual(len(manifest["worktrees"]), 2)
        self.assertEqual(manifest["worktrees"][0]["branch"], "dev")
        self.assertIsNone(manifest["worktrees"][1]["branch"])
        restored_main = Path(result["rehearsal_path"])
        restored_linked = Path(result["rehearsal_path"] + "-worktree-001")
        self.assertEqual((restored_main / "main-test.swift").read_text(), "untracked main state\n")
        self.assertEqual((restored_linked / "tracked.txt").read_bytes(), b"linked change\n")
        self.assertEqual((restored_linked / "linked-test.swift").read_text(), "untracked linked state\n")

    def test_attached_linked_worktree_branch_and_head_are_preserved(self):
        git(self.repo, "branch", "feature/recovery-fixture")
        linked = self.root / "attached linked worktree"
        git(self.repo, "worktree", "add", str(linked), "feature/recovery-fixture")
        (linked / "tracked.txt").write_bytes(b"attached branch edit\n")
        result = self._create()
        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        self.assertEqual(manifest["worktrees"][1]["branch"], "feature/recovery-fixture")
        restored = Path(result["rehearsal_path"] + "-worktree-001")
        self.assertEqual(git(restored, "symbolic-ref", "--short", "HEAD").decode().strip(), "feature/recovery-fixture")
        self.assertEqual(git(restored, "rev-parse", "HEAD").decode().strip(), manifest["worktrees"][1]["head"])
        self.assertEqual((restored / "tracked.txt").read_bytes(), b"attached branch edit\n")

    def test_all_reference_names_objects_and_symbolic_targets_round_trip(self):
        git(self.repo, "branch", "unchecked-out")
        git(self.repo, "tag", "lightweight")
        git(self.repo, "tag", "--annotate", "annotated", "--message", "fixture tag")
        head = git(self.repo, "rev-parse", "HEAD").decode().strip()
        for ref in (
            "refs/remotes/origin/dev", "refs/notes/recovery-fixture",
            "refs/custom/recovery-fixture", "refs/stash",
        ):
            git(self.repo, "update-ref", ref, head)
        git(self.repo, "symbolic-ref", "refs/custom/alias", "refs/heads/dev")
        git(self.repo, "branch", "linked-branch")
        git(self.repo, "worktree", "add", str(self.root / "attached"), "linked-branch")
        git(self.repo, "worktree", "add", "--detach", str(self.root / "detached"), "HEAD")
        expected = self._references()

        result = self._create()
        recovered = Path(result["rehearsal_path"])
        self.assertEqual(self._references(recovered), expected)
        self.assertEqual(git(recovered, "rev-parse", "refs/heads/unchecked-out").decode().strip(), head)
        self.assertEqual(
            git(recovered, "symbolic-ref", "refs/custom/alias").decode().strip(),
            "refs/heads/dev",
        )
        self.assertEqual(
            git(recovered, "rev-parse", "--git-path", "refs/stash").decode().strip(),
            git(self.repo, "rev-parse", "--git-path", "refs/stash").decode().strip(),
        )

    def test_changed_reference_manifest_is_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda manifest: manifest["references"][0].update(object_id="0" * 40))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "conflicts"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_reference_to_missing_git_object_prevents_recovery(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        refs_artifact = snapshot / manifest["repository_refs_artifact"]
        raw_state = refs_artifact.read_bytes()
        ref_size = int.from_bytes(raw_state[:8], "big")
        worktree_state = raw_state[8 + ref_size:]
        missing = {"name": "refs/custom/missing-object", "object_id": "f" * 40, "symbolic_target": None}
        references = sorted(manifest["references"] + [missing], key=lambda item: item["name"])
        ref_data = b"".join(
            item["name"].encode() + b"\0" + item["object_id"].encode() + b"\0"
            + (item["symbolic_target"] or "").encode() + b"\n"
            for item in references
        )
        refs_bytes = len(ref_data).to_bytes(8, "big") + ref_data + worktree_state
        refs_artifact.write_bytes(refs_bytes)
        refs_artifact.chmod(0o600)

        def update_manifest(value):
            value["references"] = references
            value["repository_refs_sha256"] = hashlib.sha256(refs_bytes).hexdigest()
            record = next(item for item in value["artifacts"] if item["path"] == "repository.refs.txt")
            record.update(size=len(refs_bytes), sha256=hashlib.sha256(refs_bytes).hexdigest())

        self._set_manifest(snapshot, update_manifest)
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        destination = self.rehearsals / "missing-reference-object"
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "cat-file"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, destination)
        self.assertFalse(destination.exists())

    def test_prepublication_source_change_is_rejected(self):
        destination = self._destination("prepublication-change")

        def mutate(point, _path):
            if point == "before_publish":
                (self.repo / "tracked.txt").write_bytes(b"changed at publication boundary\n")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "changed"):
            self._create(destination, mutate)
        self.assertFalse(destination.exists())

    def test_destination_created_before_publication_is_never_replaced(self):
        destination = self._destination("publication-collision")
        original_identity = None

        def create_empty_destination(point, _path):
            nonlocal original_identity
            if point == "before_publish":
                destination.mkdir(mode=0o700)
                info = destination.stat()
                original_identity = (info.st_dev, info.st_ino)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "already exists|appeared"):
            self._create(destination, create_empty_destination)

        self.assertTrue(destination.is_dir())
        current = destination.stat()
        self.assertEqual((current.st_dev, current.st_ino), original_identity)
        self.assertEqual(list(destination.iterdir()), [])

    def test_prepublication_mutation_matrix_fails_closed(self):
        def run_case(name, setup, mutate):
            setup()
            destination = self._destination(name)

            def hook(point, _path):
                if point == "before_publish":
                    mutate()

            with self.subTest(change=name):
                with self.assertRaises(recovery_snapshot.SnapshotError):
                    self._create(destination, hook)
                self.assertFalse(destination.exists())

        run_case("tracked", lambda: None, lambda: (self.repo / "tracked.txt").write_bytes(b"late tracked\n"))

        def make_untracked():
            (self.repo / "late-edit.txt").write_bytes(b"before")

        run_case("untracked", make_untracked, lambda: (self.repo / "late-edit.txt").write_bytes(b"after"))

        run_case("late-add", lambda: None, lambda: (self.repo / "late-added.txt").write_bytes(b"added"))

        def make_deleted():
            (self.repo / "late-delete.txt").write_bytes(b"delete")

        run_case("late-delete", make_deleted, lambda: (self.repo / "late-delete.txt").unlink())

        run_case("mode", lambda: None, lambda: (self.repo / "mode.sh").chmod(0o755))

        def make_link():
            (self.repo / "changing-link").symlink_to("binary.dat")

        def retarget_link():
            (self.repo / "changing-link").unlink()
            (self.repo / "changing-link").symlink_to("tracked.txt")

        run_case("symlink", make_link, retarget_link)

        def stage_change():
            (self.repo / "tracked.txt").write_bytes(b"staged after capture\n")
            git(self.repo, "add", "tracked.txt")

        run_case("index", lambda: None, stage_change)

        run_case(
            "reference", lambda: None,
            lambda: git(self.repo, "update-ref", "refs/custom/late", git(self.repo, "rev-parse", "HEAD").decode().strip()),
        )

        run_case("head", lambda: None, lambda: git(self.repo, "commit", "--allow-empty", "-qm", "late commit"))

        def add_linked_worktree():
            git(self.repo, "worktree", "add", "--detach", str(self.root / "late-linked-worktree"), "HEAD")

        run_case("linked-worktree", lambda: None, add_linked_worktree)

    def test_postpublication_mutation_leaves_snapshot_incomplete(self):
        destination = self._destination("after-publication")

        def mutate_after_publication(point, _path):
            if point == "after_publish":
                (self.repo / "tracked.txt").write_bytes(b"changed after publish\n")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "no longer matches"):
            self._create(destination, mutate_after_publication)
        self.assertTrue(destination.is_dir())
        self.assertTrue((destination / "INCOMPLETE").is_file())
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "incomplete"):
            recovery_snapshot.verify_snapshot(destination)

    def test_current_state_verification_distinguishes_fresh_and_historical_snapshots(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        self.assertTrue(recovery_snapshot.verify_current_state(snapshot, self.repo)["current"])

        (self.repo / "tracked.txt").write_bytes(b"changed after publication\n")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "no longer matches"):
            recovery_snapshot.verify_current_state(snapshot, self.repo)
        self.assertEqual(recovery_snapshot.verify_snapshot(snapshot)["verification"]["state"], "verified")

    def test_verify_current_cli_rejects_stale_snapshot_without_invalidating_artifact(self):
        snapshot = Path(self._create()["snapshot"])
        script = Path(recovery_snapshot.__file__).resolve()

        def run_cli():
            return subprocess.run(
                [sys.executable, str(script), "verify-current", "--snapshot", str(snapshot),
                 "--repository", str(self.repo)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
                env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"),
            )

        fresh = run_cli()
        self.assertEqual(fresh.returncode, 0, fresh.stderr.decode(errors="replace"))
        self.assertIn(b'"current": true', fresh.stdout)

        (self.repo / "tracked.txt").write_bytes(b"later working state\n")
        stale = run_cli()
        self.assertEqual(stale.returncode, 2)
        self.assertIn(b"no longer matches", stale.stderr)
        self.assertEqual(recovery_snapshot.verify_snapshot(snapshot)["verification"]["state"], "verified")

    def test_manifest_and_checksum_symlinks_are_rejected(self):
        for target_name in ("manifest.json", "manifest.sha256"):
            with self.subTest(target=target_name):
                result = self._create()
                snapshot = Path(result["snapshot"])
                external = self.root / f"external-{target_name}"
                shutil.copyfile(snapshot / target_name, external)
                os.chmod(external, 0o600)
                (snapshot / target_name).unlink()
                (snapshot / target_name).symlink_to(external)
                with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link"):
                    recovery_snapshot.verify_snapshot(snapshot)

    def test_dangling_and_internal_manifest_links_are_rejected(self):
        for target_name in ("manifest.json", "manifest.sha256"):
            with self.subTest(target=target_name):
                result = self._create()
                snapshot = Path(result["snapshot"])
                path = snapshot / target_name
                path.unlink()
                path.symlink_to(snapshot / "missing-target")
                with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link"):
                    recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        original = snapshot / "manifest.json"
        internal = snapshot / "repository.refs.txt"
        original.unlink()
        original.symlink_to(internal)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_nonregular_hardlinked_and_insecure_manifest_files_are_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        external = self.root / "manifest-hardlink"
        os.link(snapshot / "manifest.json", external)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "hard-linked"):
            recovery_snapshot.verify_snapshot(snapshot)
        external.unlink()

        for target in ("manifest.json", "manifest.sha256"):
            result = self._create()
            snapshot = Path(result["snapshot"])
            path = snapshot / target
            os.chmod(path, 0o644)
            with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "permissions"):
                recovery_snapshot.verify_snapshot(snapshot)

        if hasattr(os, "mkfifo"):
            result = self._create()
            snapshot = Path(result["snapshot"])
            manifest = snapshot / "manifest.json"
            manifest.unlink()
            os.mkfifo(manifest, 0o600)
            with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "regular file"):
                recovery_snapshot.verify_snapshot(snapshot)

    def test_nested_artifact_symlink_parent_is_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        directory = snapshot / "worktrees/000"
        moved = self.root / "moved-worktree-artifacts"
        directory.rename(moved)
        directory.symlink_to(moved, target_is_directory=True)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link or non-directory"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_snapshot_path_with_symbolic_link_parent_is_rejected(self):
        result = self._create()
        alias = self.root / "snapshot-parent-alias"
        alias.symlink_to(self.snapshots, target_is_directory=True)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link"):
            recovery_snapshot.verify_snapshot(alias / Path(result["snapshot"]).name)

    def test_recovery_is_private_under_permissive_umask_and_public_parent(self):
        public_parent = self.root / "public-recovery-parent"
        public_parent.mkdir(mode=0o777)
        os.chmod(public_parent, 0o777)
        destination = public_parent / "private-recovery"
        before = os.umask(0)
        try:
            result = self._create()
            manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
            recovery_snapshot._replay_snapshot(
                Path(result["snapshot"]), manifest, destination,
            )
        finally:
            os.umask(before)
        self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((destination / "tracked.txt").stat().st_mode), 0o644)

    def test_destination_alias_common_directory_and_linked_collision_reject_before_writes(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        active_alias = self.root / "active-repository-alias"
        active_alias.symlink_to(self.repo, target_is_directory=True)
        aliased_destination = active_alias / "recovered"
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "active|symbolic"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, aliased_destination)
        self.assertFalse((self.repo / "recovered").exists())

        common = Path(git(self.repo, "rev-parse", "--path-format=absolute", "--git-common-dir").decode().strip())
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "Git|active|overlap"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, common / "recovered")
        self.assertFalse((common / "recovered").exists())

    def test_linked_destination_collision_is_preflighted_before_primary_creation(self):
        git(self.repo, "worktree", "add", "--detach", str(self.root / "linked-collision-fixture"), "HEAD")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        destination = self.root / "restore-with-collision"
        collision = destination.parent / f"{destination.name}-worktree-001"
        collision.mkdir()

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "destination|collision|exist"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, destination)
        self.assertFalse(destination.exists())
        self.assertTrue(collision.is_dir())

    def test_destination_revalidated_after_preflight_before_any_write(self):
        git(self.repo, "worktree", "add", "--detach", str(self.root / "preflight-linked"), "HEAD")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        destination = self.rehearsals / "race-preflight"
        collision = destination.parent / f"{destination.name}-worktree-001"

        def add_linked_collision(point, _path):
            if point == "after_destination_preflight":
                collision.mkdir(mode=0o700)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "already exists"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, destination, fault_hook=add_linked_collision)
        self.assertFalse(destination.exists())
        self.assertTrue(collision.is_dir())

    def test_active_linked_and_protected_roots_are_isolated_but_similar_prefix_is_allowed(self):
        linked = self.root / "active-linked"
        git(self.repo, "worktree", "add", "--detach", str(linked), "HEAD")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)

        inside_linked = linked / "nested-recovery"
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "overlaps an active worktree"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, inside_linked)
        self.assertFalse(inside_linked.exists())

        evidence = self.root / "protected-evidence"
        evidence.mkdir()
        with patch.dict(os.environ, {"BYSTORE_EVIDENCE_ROOT": str(evidence)}):
            evidence_destination = evidence / "recovery"
            with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "protected evidence root"):
                recovery_snapshot._replay_snapshot(snapshot, manifest, evidence_destination)
            self.assertFalse(evidence_destination.exists())

        snapshot_destination = snapshot / "nested-recovery"
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "snapshot or protected evidence root"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, snapshot_destination)
        self.assertFalse(snapshot_destination.exists())

        similar_prefix = self.repo.parent / f"{self.repo.name}-recovered"
        recovered = recovery_snapshot._replay_snapshot(snapshot, manifest, similar_prefix)
        self.assertEqual(recovered["status"], "passed")
        self.assertTrue(similar_prefix.is_dir())

    def test_parent_components_and_existing_evidence_are_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "parent-directory component"):
            recovery_snapshot._replay_snapshot(snapshot, manifest, self.rehearsals / "../unsafe")
        self.assertFalse((self.rehearsals.parent / "unsafe").exists())

    def test_hidden_assume_unchanged_tracked_bytes_are_preserved(self):
        git(self.repo, "update-index", "--assume-unchanged", "tracked.txt")
        original = b"hidden physical bytes\r\n"
        (self.repo / "tracked.txt").write_bytes(original)
        result = self._create()
        restored = Path(result["rehearsal_path"])
        self.assertEqual((restored / "tracked.txt").read_bytes(), original)

    def test_hidden_skip_worktree_tracked_bytes_are_preserved(self):
        git(self.repo, "update-index", "--skip-worktree", "tracked.txt")
        original = b"skip-worktree physical bytes\r\n"
        (self.repo / "tracked.txt").write_bytes(original)
        result = self._create()
        restored = Path(result["rehearsal_path"])
        self.assertEqual((restored / "tracked.txt").read_bytes(), original)

    def test_tracked_physical_payload_is_required_and_corruption_is_rejected(self):
        git(self.repo, "update-index", "--assume-unchanged", "tracked.txt")
        (self.repo / "tracked.txt").write_bytes(b"physical bytes absent from Git diff\n")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        tracked = next(
            item for item in manifest["worktrees"][0]["tracked"]
            if base64.b64decode(item["path_b64"]) == b"tracked.txt"
        )
        self.assertTrue(tracked["apply_physical_state"])
        artifact = snapshot / tracked["artifact"]
        self.assertEqual(artifact.read_bytes(), b"physical bytes absent from Git diff\n")

        artifact.unlink()
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "required snapshot artifact is missing"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        tracked = next(
            item for item in manifest["worktrees"][0]["tracked"]
            if base64.b64decode(item["path_b64"]) == b"tracked.txt"
        )
        artifact = snapshot / tracked["artifact"]
        artifact.write_bytes(b"corrupt payload of same length")
        artifact.chmod(0o600)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "digest or size mismatch"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_crlf_physical_content_and_tracked_symlink_replacement_round_trip(self):
        git(self.repo, "config", "core.autocrlf", "true")
        crlf = b"base\r\n"
        (self.repo / "tracked.txt").write_bytes(crlf)
        result = self._create()
        restored = Path(result["rehearsal_path"])
        self.assertEqual((restored / "tracked.txt").read_bytes(), crlf)
        self.assertEqual(
            git(restored, "status", "--porcelain=v1", "-z", "--untracked-files=all"),
            git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all"),
        )

        tracked_path = self.repo / "tracked.txt"
        tracked_path.unlink()
        tracked_path.symlink_to("binary.dat")
        result = self._create()
        restored_path = Path(result["rehearsal_path"]) / "tracked.txt"
        self.assertTrue(restored_path.is_symlink())
        self.assertEqual(os.readlink(restored_path), "binary.dat")

    @unittest.skipUnless(hasattr(os, "lchmod"), "Host cannot restore symbolic-link permissions")
    def test_symlink_modes_survive_strict_umask_without_touching_target(self):
        target = self.repo / "tracked.txt"
        mode = stat.S_IMODE(target.stat().st_mode)
        for name in ("committed-link", "untracked-link"):
            link = self.repo / name
            link.symlink_to(target.name)
            os.lchmod(link, 0o755)
        git(self.repo, "add", "committed-link")
        git(self.repo, "commit", "-qm", "record symbolic link")

        original = os.umask(0o077)
        try:
            result = self._create()
        finally:
            os.umask(original)
        restored = Path(result["rehearsal_path"])
        for name in ("committed-link", "untracked-link"):
            self.assertEqual(os.readlink(restored / name), target.name)
            self.assertEqual(stat.S_IMODE((restored / name).lstat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE((restored / target.name).stat().st_mode), mode)
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), mode)

    def test_external_filter_attribute_fails_closed_without_executing_filter(self):
        marker = self.root / "filter-was-executed"
        (self.repo / ".gitattributes").write_text("tracked.txt filter=sentinel\n")
        git(self.repo, "add", ".gitattributes")
        git(self.repo, "config", "filter.sentinel.clean", f"touch {marker}")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "external clean or smudge filter"):
            self._create()
        self.assertFalse(marker.exists())

    def test_intent_to_add_is_explicitly_unsupported(self):
        (self.repo / "intent.txt").write_text("intent only")
        git(self.repo, "add", "--intent-to-add", "intent.txt")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "intent-to-add"):
            self._create()

    def test_empty_staged_file_is_not_confused_with_intent_to_add(self):
        (self.repo / "empty-staged.txt").write_bytes(b"")
        git(self.repo, "add", "empty-staged.txt")
        result = self._create()
        restored = Path(result["rehearsal_path"]) / "empty-staged.txt"
        self.assertTrue(restored.is_file())
        self.assertEqual(restored.read_bytes(), b"")

    def test_sparse_checkout_and_unmerged_index_are_explicitly_unsupported(self):
        git(self.repo, "config", "core.sparseCheckout", "true")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "sparse-checkout"):
            self._create()
        git(self.repo, "config", "--unset", "core.sparseCheckout")

        oid = git(self.repo, "rev-parse", "HEAD:tracked.txt").decode().strip()
        alternate = git(self.repo, "hash-object", "-w", "--stdin", input_bytes=b"alternate conflict\n").decode().strip()
        git(self.repo, "update-index", "--force-remove", "tracked.txt")
        records = (
            f"100644 {oid} 1\ttracked.txt\n"
            f"100644 {oid} 2\ttracked.txt\n"
            f"100644 {alternate} 3\ttracked.txt\n"
        ).encode()
        git(self.repo, "update-index", "--index-info", input_bytes=records)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "unmerged index"):
            self._create()

    def test_actual_tracked_inventory_rejects_missing_or_corrupt_payload(self):
        result = self._create()
        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        tracked = manifest["worktrees"][0]["tracked"]
        self.assertTrue(tracked)
        self.assertTrue(all(entry.get("sha256") for entry in tracked if entry["type"] == "regular"))

    def test_missing_untracked_content_is_rejected(self):
        (self.repo / "untracked.swift").write_text("actual source")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        artifact = snapshot / manifest["worktrees"][0]["untracked"][0]["artifact"]
        artifact.unlink()
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "artifact"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_hash_only_untracked_manifest_pattern_is_rejected_even_with_unreferenced_payload(self):
        (self.repo / "M16Settings.swift").write_text("untracked source")
        result = self._create()
        snapshot = Path(result["snapshot"])

        def remove_artifact_reference(manifest):
            manifest["worktrees"][0]["untracked"][0].pop("artifact")

        self._set_manifest(snapshot, remove_artifact_reference)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "recoverable content artifact"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_unreferenced_payload_is_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        orphan = snapshot / "worktrees/000/untracked/orphan.content"
        for directory in (snapshot / "worktrees", snapshot / "worktrees/000", orphan.parent):
            directory.mkdir(mode=0o700, exist_ok=True)
            os.chmod(directory, 0o700)
        orphan.write_bytes(b"unreferenced")
        orphan.chmod(0o600)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "missing or unreferenced"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_corrupted_preserved_content_is_rejected(self):
        (self.repo / "untracked.swift").write_text("source")
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        artifact = snapshot / manifest["worktrees"][0]["untracked"][0]["artifact"]
        artifact.write_bytes(b"corrupted")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "digest or size mismatch"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_manifest_checksum_invalid_json_and_unsupported_version_are_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        (snapshot / "manifest.sha256").write_text("0" * 64 + "  manifest.json\n")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "checksum mismatch"):
            recovery_snapshot.verify_snapshot(snapshot)
        (snapshot / "manifest.json").write_text("{")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "invalid JSON"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda manifest: manifest.update(format_version=99))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "unsupported"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_missing_manifest_and_incomplete_marker_are_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        (snapshot / "manifest.json").unlink()
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "manifest or checksum is missing"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        (snapshot / "INCOMPLETE").write_text("interrupted")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "incomplete"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_invalid_paths_duplicate_entries_and_extra_artifacts_are_rejected(self):
        (self.repo / "untracked.swift").write_text("source")
        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda manifest: manifest["worktrees"][0]["untracked"][0].update(
            path_b64=base64.b64encode(b"../escape").decode("ascii")
        ))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "unsafe relative path"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda manifest: manifest["worktrees"][0]["untracked"].append(
            dict(manifest["worktrees"][0]["untracked"][0])
        ))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "duplicate untracked paths"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda manifest: manifest["artifacts"][0].update(path="../escape"))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "unsafe artifact path"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_missing_tracked_patch_and_missing_manifest_metadata_are_rejected(self):
        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        staged_patch = snapshot / manifest["worktrees"][0]["staged_patch_artifact"]
        staged_patch.unlink()
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "required snapshot artifact is missing"):
            recovery_snapshot.verify_snapshot(snapshot)

        result = self._create()
        snapshot = Path(result["snapshot"])
        self._set_manifest(snapshot, lambda value: value.pop("repository_identity"))
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "repository identity metadata is missing"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_snapshot_directory_and_artifact_permissions_are_owner_only(self):
        (self.repo / "untracked.swift").write_text("source")
        result = self._create()
        snapshot = Path(result["snapshot"])
        self.assertEqual(stat.S_IMODE(snapshot.stat().st_mode), 0o700)
        for item in snapshot.rglob("*"):
            if item.is_file():
                self.assertEqual(stat.S_IMODE(item.stat().st_mode) & 0o077, 0)

    def test_destination_inside_repository_or_existing_destination_is_rejected(self):
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "outside every active worktree"):
            self._create(self.repo / "snapshot")
        destination = self._destination("collision")
        result = self._create(destination)
        before = (destination / "manifest.json").read_bytes()
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "already exists"):
            self._create(destination)
        self.assertEqual((destination / "manifest.json").read_bytes(), before)
        self.assertEqual(recovery_snapshot.verify_snapshot(Path(result["snapshot"]))["verification"]["state"], "verified")

    def test_tracked_file_change_during_snapshot_fails_closed(self):
        destination = self._destination("changing-source")

        def change_after_capture(point, _path):
            if point == "after_artifacts":
                (self.repo / "tracked.txt").write_bytes(b"concurrent change\n")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "state changed during snapshot"):
            self._create(destination, change_after_capture)
        self.assertFalse(destination.exists())
        incomplete = list(self.snapshots.glob(".changing-source-*.incomplete-*"))
        self.assertEqual(len(incomplete), 1)
        self.assertTrue((incomplete[0] / "INCOMPLETE").is_file())
        with self.assertRaises(recovery_snapshot.SnapshotError):
            recovery_snapshot.verify_snapshot(incomplete[0])

    def test_index_change_during_snapshot_fails_closed(self):
        destination = self._destination("changing-index")

        def change_index(point, _path):
            if point == "after_artifacts":
                (self.repo / "tracked.txt").write_bytes(b"new staged bytes\n")
                git(self.repo, "add", "tracked.txt")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "state changed during snapshot"):
            self._create(destination, change_index)
        self.assertFalse(destination.exists())
        self.assertEqual(len(list(self.snapshots.glob(".changing-index-*.incomplete-*"))), 1)

    def test_disappearing_untracked_file_fails_closed(self):
        path = self.repo / "disappears.swift"
        path.write_text("source")
        destination = self._destination("disappearing")

        def disappear(point, _path):
            if point == "after_initial_capture":
                path.unlink()

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "disappeared"):
            self._create(destination, disappear)
        self.assertFalse(destination.exists())
        self.assertEqual(len(list(self.snapshots.glob(".disappearing-*.incomplete-*"))), 1)

    def test_untracked_file_type_substitution_during_capture_fails_closed(self):
        path = self.repo / "changes-type.swift"
        path.write_text("regular fixture")
        destination = self._destination("type-substitution")

        def substitute(point, _path):
            if point == "after_initial_capture":
                path.unlink()
                os.symlink("tracked.txt", path)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "changed type"):
            self._create(destination, substitute)
        self.assertFalse(destination.exists())

    def test_new_untracked_file_during_capture_fails_closed(self):
        destination = self._destination("new-untracked")

        def add_file(point, _path):
            if point == "after_artifacts":
                (self.repo / "arrived-late.swift").write_text("late source")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "state changed during snapshot"):
            self._create(destination, add_file)
        self.assertFalse(destination.exists())

    def test_injected_copy_and_storage_failures_leave_incomplete_snapshots(self):
        (self.repo / "untracked.swift").write_text("source")
        destination = self._destination("copy-failure")

        def fail_copy(point, _path):
            if point == "before_untracked_copy":
                raise recovery_snapshot.SnapshotError("injected copy failure")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "injected copy failure"):
            self._create(destination, fail_copy)
        self.assertFalse(destination.exists())
        incomplete = list(self.snapshots.glob(".copy-failure-*.incomplete-*"))[0]
        self.assertTrue((incomplete / "failure.json").is_file())
        self.assertIn("not verified", (incomplete / "INCOMPLETE").read_text())

        destination = self._destination("storage-failure")

        def fail_storage(point, _path):
            if point == "before_untracked_copy":
                raise OSError(errno.ENOSPC, "simulated storage exhaustion")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "filesystem operation failed"):
            self._create(destination, fail_storage)
        self.assertFalse(destination.exists())
        self.assertEqual(len(list(self.snapshots.glob(".storage-failure-*.incomplete-*"))), 1)

        destination = self._destination("permission-failure")

        def fail_permission(point, _path):
            if point == "before_untracked_copy":
                raise OSError(errno.EACCES, "simulated permission denial")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "filesystem operation failed"):
            self._create(destination, fail_permission)
        self.assertFalse(destination.exists())
        self.assertEqual(len(list(self.snapshots.glob(".permission-failure-*.incomplete-*"))), 1)

    def test_interrupted_rehearsal_remains_marked_incomplete(self):
        destination = self._destination("interrupted")

        def interrupt(point, _path):
            if point == "before_rehearsal":
                raise KeyboardInterrupt()

        with self.assertRaises(KeyboardInterrupt):
            self._create(destination, interrupt)
        self.assertFalse(destination.exists())
        incomplete = list(self.snapshots.glob(".interrupted-*.incomplete-*"))[0]
        self.assertTrue((incomplete / "INCOMPLETE").is_file())

    def test_special_untracked_entries_fail_closed_and_snapshot_symlink_artifacts_are_rejected(self):
        fifo = self.repo / "untracked-pipe"
        os.mkfifo(fifo)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "special untracked"):
            recovery_snapshot._capture_untracked(self.repo, b"untracked-pipe\0")
        fifo.unlink()

        result = self._create()
        snapshot = Path(result["snapshot"])
        artifact = snapshot / "unexpected-link"
        os.symlink(str(self.root), artifact)
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "symbolic link"):
            recovery_snapshot.verify_snapshot(snapshot)

    def test_credential_like_untracked_path_fails_closed_without_reading_contents(self):
        (self.repo / ".env").write_text("private fixture value")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "outside the recovery scope"):
            self._create()
        self.assertEqual((self.repo / ".env").read_text(), "private fixture value")

    def test_scope_uses_null_delimited_paths_and_preserves_empty_files(self):
        file_path = self.repo / "path\twith\nseparators.txt"
        file_path.write_bytes(b"")
        result = self._create()
        restored = Path(result["rehearsal_path"]) / file_path.name
        self.assertTrue(restored.is_file())
        self.assertEqual(restored.read_bytes(), b"")

    def test_replay_configuration_is_fresh_at_each_snapshot_consistency_boundary(self):
        points = (
            "after_initial_capture",
            "after_artifacts",
            "after_rehearsal",
            "before_publish",
        )
        for point in points:
            with self.subTest(point=point):
                current = recovery_snapshot._replay_config(self.repo)["core.autocrlf"]
                changed = "false" if current == "true" else "true"
                destination = self._destination(f"replay-config-{point}")

                def change_configuration(observed, _path):
                    if observed == point:
                        git(self.repo, "config", "--local", "core.autocrlf", changed)

                with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "state changed"):
                    self._create(destination, change_configuration)
                self.assertFalse(destination.exists())
                git(self.repo, "config", "--local", "--unset-all", "core.autocrlf")

    def test_index_mode_is_fresh_at_each_snapshot_consistency_boundary(self):
        index = self.repo / ".git" / "index"
        initial_mode = stat.S_IMODE(index.stat().st_mode)
        changed_mode = 0o600 if initial_mode != 0o600 else 0o644
        points = (
            "after_initial_capture",
            "after_artifacts",
            "after_rehearsal",
            "before_publish",
        )
        for point in points:
            with self.subTest(point=point):
                destination = self._destination(f"index-mode-{point}")

                def change_mode(observed, _path):
                    if observed == point:
                        os.chmod(index, changed_mode)

                with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "state changed"):
                    self._create(destination, change_mode)
                self.assertFalse(destination.exists())
                os.chmod(index, initial_mode)

    def test_replay_configuration_change_after_publication_invalidates_snapshot(self):
        destination = self._destination("replay-config-after-publication")
        current = recovery_snapshot._replay_config(self.repo)["core.autocrlf"]
        changed = "false" if current == "true" else "true"

        def change_after_publish(point, _path):
            if point == "after_publish":
                git(self.repo, "config", "--local", "core.autocrlf", changed)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "no longer matches"):
            self._create(destination, change_after_publish)
        self.assertTrue(destination.is_dir())
        self.assertTrue((destination / "INCOMPLETE").is_file())
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "incomplete"):
            recovery_snapshot.verify_snapshot(destination)

    def test_index_mode_change_after_publication_invalidates_snapshot(self):
        destination = self._destination("index-mode-after-publication")
        index = self.repo / ".git" / "index"
        initial_mode = stat.S_IMODE(index.stat().st_mode)
        changed_mode = 0o600 if initial_mode != 0o600 else 0o644

        def change_after_publish(point, _path):
            if point == "after_publish":
                os.chmod(index, changed_mode)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "no longer matches"):
            self._create(destination, change_after_publish)
        self.assertTrue(destination.is_dir())
        self.assertTrue((destination / "INCOMPLETE").is_file())
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "incomplete"):
            recovery_snapshot.verify_snapshot(destination)

    def test_shared_index_capture_and_replay_bind_the_original_identity(self):
        git(self.repo, "update-index", "--split-index")
        state = recovery_snapshot._capture_worktree({"path": str(self.repo)}, 0)
        self.assertTrue(state["shared_index"])
        self.assertIsNotNone(state["shared_index_name"])

        result = self._create()
        snapshot = Path(result["snapshot"])
        manifest = recovery_snapshot.verify_snapshot(snapshot)
        saved = manifest["worktrees"][0]
        self.assertEqual(saved["shared_index_name"], state["shared_index_name"])
        restored = Path(result["rehearsal_path"])
        restored_shared = restored / ".git" / saved["shared_index_name"]
        self.assertEqual(restored_shared.read_bytes(), state["shared_index"])
        self.assertTrue(recovery_snapshot.verify_current_state(snapshot, self.repo)["current"])

        source_shared = self.repo / ".git" / state["shared_index_name"]
        source_shared.rename(self.root / "renamed-shared-index")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "shared index|Git rev-parse failed"):
            recovery_snapshot.verify_current_state(snapshot, self.repo)

    def test_gitdir_identity_is_independently_checked_for_current_state(self):
        snapshot = Path(self._create()["snapshot"])
        self._set_manifest(
            snapshot,
            lambda manifest: manifest["worktrees"][0].__setitem__(
                "gitdir_path", str(self.root / "different-gitdir")
            ),
        )
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "worktree identity"):
            recovery_snapshot.verify_current_state(snapshot, self.repo)

    def test_gitdir_change_at_publication_boundary_is_rejected_before_publish(self):
        destination = self._destination("gitdir-change-before-publication")
        linked = self.root / "linked-worktree"
        git(self.repo, "worktree", "add", "--quiet", "--detach", str(linked), "HEAD")
        original_gitdir = Path(
            git(linked, "rev-parse", "--path-format=absolute", "--git-dir").decode().strip()
        )
        renamed_gitdir = original_gitdir.with_name(original_gitdir.name + "-renamed")

        def change_gitdir(point, _path):
            if point == "before_publish":
                original_gitdir.rename(renamed_gitdir)
                (linked / ".git").write_text(f"gitdir: {renamed_gitdir}\n")
                (renamed_gitdir / "gitdir").write_text(f"{linked / '.git'}\n")

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "changed|no longer matches"):
            self._create(destination, change_gitdir)
        self.assertFalse(destination.exists())

    def test_external_template_hook_cannot_execute_during_recovery(self):
        template = self.root / "external-template"
        hooks = template / "hooks"
        hooks.mkdir(parents=True)
        marker = self.root / "template-hook-marker"
        hook = hooks / "post-checkout"
        hook.write_text("#!/bin/sh\n/usr/bin/touch " + shlex.quote(str(marker)) + "\n")
        hook.chmod(0o755)

        with patch.dict(os.environ, {"GIT_TEMPLATE_DIR": str(template)}):
            result = self._create()

        self.assertEqual(result["rehearsal"], "PASS")
        self.assertFalse(marker.exists())

    def test_environment_injected_configuration_cannot_select_recovery_hooks(self):
        cases = ("GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT")
        for mechanism in cases:
            with self.subTest(mechanism=mechanism):
                hooks = self.root / f"hooks-{mechanism.lower()}"
                hooks.mkdir()
                marker = self.root / f"hook-marker-{mechanism.lower()}"
                hook = hooks / "post-checkout"
                hook.write_text("#!/bin/sh\n/usr/bin/touch " + shlex.quote(str(marker)) + "\n")
                hook.chmod(0o755)

                if mechanism == "GIT_CONFIG":
                    injected = self.root / "injected-git-config"
                    injected.write_text(f"[core]\n\thooksPath = {hooks}\n")
                    additions = {mechanism: str(injected)}
                elif mechanism == "GIT_CONFIG_PARAMETERS":
                    additions = {mechanism: f"'core.hooksPath={hooks}'"}
                else:
                    additions = {
                        "GIT_CONFIG_COUNT": "1",
                        "GIT_CONFIG_KEY_0": "core.hooksPath",
                        "GIT_CONFIG_VALUE_0": str(hooks),
                    }

                with patch.dict(os.environ, {}, clear=False):
                    for key in list(os.environ):
                        if key == "GIT_CONFIG" or key == "GIT_CONFIG_PARAMETERS" or key == "GIT_CONFIG_COUNT" or key.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_")):
                            os.environ.pop(key, None)
                    os.environ.update(additions)
                    result = self._create()

                self.assertEqual(result["rehearsal"], "PASS")
                self.assertFalse(marker.exists())

    def test_external_diff_environment_does_not_execute_during_capture(self):
        marker = self.root / "external-diff-marker"
        script = self.root / "external-diff"
        script.write_text("#!/bin/sh\n/usr/bin/touch " + shlex.quote(str(marker)) + "\nexit 0\n")
        script.chmod(0o755)
        (self.repo / "tracked.txt").write_text("changed fixture\n")

        with patch.dict(os.environ, {"GIT_EXTERNAL_DIFF": str(script)}):
            result = self._create()

        self.assertEqual(result["rehearsal"], "PASS")
        self.assertFalse(marker.exists())

    def test_git_diff_options_environment_does_not_change_captured_patch(self):
        tracked = self.repo / "tracked.txt"
        tracked.write_text("".join(f"line {number}\n" for number in range(40)))
        tracked.write_text("".join("changed\n" if number == 20 else f"line {number}\n" for number in range(40)))
        original_status = git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        original_index = (self.repo / ".git" / "index").read_bytes()

        with patch.dict(os.environ, {"GIT_DIFF_OPTS": ""}):
            baseline = recovery_snapshot._capture_worktree({"path": str(self.repo)}, 0)
            with patch.dict(os.environ, {"GIT_DIFF_OPTS": "-u0"}):
                self.assertNotIn("GIT_DIFF_OPTS", recovery_snapshot._environment())
                injected = recovery_snapshot._capture_worktree({"path": str(self.repo)}, 0)

        self.assertEqual(injected["unstaged_patch"], baseline["unstaged_patch"])
        self.assertEqual(injected["staged_patch"], baseline["staged_patch"])
        self.assertEqual(git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all"), original_status)
        self.assertEqual((self.repo / ".git" / "index").read_bytes(), original_index)

    def test_git_exec_path_wrapper_is_not_invoked_by_supported_recovery_commands(self):
        real_exec = Path(subprocess.check_output(["git", "--exec-path"]).decode().strip())
        real_index_pack = real_exec / "git-index-pack"
        self.assertTrue(real_index_pack.is_file())
        wrapper_dir = self.root / "git-exec-path"
        wrapper_dir.mkdir()
        marker = self.root / "git-index-pack-marker"
        wrapper = wrapper_dir / "git-index-pack"
        wrapper.write_text(
            "#!/bin/sh\n/usr/bin/touch " + shlex.quote(str(marker))
            + "\nexec " + shlex.quote(str(real_index_pack)) + " \"$@\"\n"
        )
        wrapper.chmod(0o755)

        with patch.dict(os.environ, {"GIT_EXEC_PATH": str(wrapper_dir)}):
            result = self._create()

        self.assertEqual(result["rehearsal"], "PASS")
        self.assertFalse(marker.exists())

    def test_git_config_environment_file_does_not_supply_replay_configuration(self):
        current = recovery_snapshot._replay_config(self.repo)["core.autocrlf"]
        injected = "false" if current == "true" else "true"
        config_file = self.root / "external-git-config"
        config_file.write_text(f"[core]\n\tautocrlf = {injected}\n")

        with patch.dict(os.environ, {"GIT_CONFIG": str(config_file)}):
            result = recovery_snapshot._replay_config(self.repo)["core.autocrlf"]

        self.assertEqual(result, current)

    def test_legacy_format_two_fingerprint_remains_verifiable_with_explicit_field_checks(self):
        snapshot = Path(self._create()["snapshot"])
        state = recovery_snapshot._capture_worktree({"path": str(self.repo)}, 0)
        refs = recovery_snapshot._refs_state(self.repo)
        legacy_fingerprint = recovery_snapshot._signature([state], refs, version=1)

        def make_legacy_fingerprint(manifest):
            verification = manifest["verification"]
            verification.pop("source_fingerprint_version", None)
            verification["source_fingerprint_sha256"] = legacy_fingerprint

        self._set_manifest(snapshot, make_legacy_fingerprint)
        self.assertTrue(recovery_snapshot.verify_current_state(snapshot, self.repo)["current"])

        git(self.repo, "config", "--local", "core.autocrlf", "true")
        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "worktree state"):
            recovery_snapshot.verify_current_state(snapshot, self.repo)

    def test_recovery_failure_record_redacts_exception_payload(self):
        private_value = "synthetic-private-diagnostic-from-a-filesystem-failure"
        destination = self._destination("private-failure")

        def inject(point, _path):
            if point == "after_artifacts":
                raise OSError(errno.ENOSPC, private_value, private_value)

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, str(errno.ENOSPC)) as error:
            self._create(destination, inject)
        self.assertNotIn(private_value, str(error.exception))
        incomplete = list(self.snapshots.glob(".private-failure-*.incomplete-*"))
        self.assertEqual(len(incomplete), 1)
        receipt = (incomplete[0] / "failure.json").read_text()
        self.assertNotIn(private_value, receipt)
        self.assertEqual(json.loads(receipt), {
            "state": "incomplete", "error_type": "OSError", "errno": errno.ENOSPC,
        })

    def test_git_recovery_child_does_not_inherit_credentials(self):
        with patch.dict(os.environ, {"BYSTORE_TEST_CREDENTIAL": "synthetic-inherited-credential",
                                     "GIT_TRACE": "1", "DEVELOPER_DIR": "/synthetic/Xcode"}, clear=True):
            live = recovery_snapshot._environment()
            isolated = recovery_snapshot._environment(isolate_config=True)
        for environment in (live, isolated):
            self.assertNotIn("BYSTORE_TEST_CREDENTIAL", environment)
            self.assertNotIn("GIT_TRACE", environment)
            self.assertEqual(environment["GIT_OPTIONAL_LOCKS"], "0")

    def test_isolated_git_environment_removes_external_configuration_selectors(self):
        injected = {
            "GIT_CONFIG": str(self.root / "injected-config"),
            "GIT_CONFIG_SYSTEM": str(self.root / "injected-system-config"),
            "GIT_CONFIG_GLOBAL": str(self.root / "injected-global-config"),
            "GIT_CONFIG_NOSYSTEM": "0",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "core.hooksPath",
            "GIT_CONFIG_VALUE_0": str(self.root / "hooks"),
            "GIT_CONFIG_PARAMETERS": "'core.hooksPath=" + str(self.root / "untrusted-hooks") + "'",
            "GIT_TEMPLATE_DIR": str(self.root / "template"),
            "GIT_ATTR_SOURCE": "HEAD",
            "GIT_ATTR_NOSYSTEM": "0",
        }
        with patch.dict(os.environ, injected):
            isolated = recovery_snapshot._environment(isolate_config=True)

        for key in (
            "GIT_CONFIG", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
            "GIT_CONFIG_VALUE_0", "GIT_CONFIG_PARAMETERS", "GIT_TEMPLATE_DIR", "GIT_ATTR_SOURCE",
        ):
            self.assertNotIn(key, isolated)
        self.assertEqual(isolated["GIT_CONFIG_NOSYSTEM"], "1")
        self.assertEqual(isolated["GIT_CONFIG_GLOBAL"], os.devnull)
        self.assertEqual(isolated["GIT_ATTR_NOSYSTEM"], "1")

    def test_git_repository_index_and_object_redirectors_are_ignored_during_recovery(self):
        original_status = git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        index = self.repo / ".git" / "index"
        original_index = index.read_bytes()
        original_head = git(self.repo, "rev-parse", "HEAD").decode().strip()
        redirects = self.root / "redirect-targets"
        redirects.mkdir()
        injected = {
            "GIT_DIR": str(redirects / "gitdir"),
            "GIT_WORK_TREE": str(redirects / "worktree"),
            "GIT_INDEX_FILE": str(redirects / "index"),
            "GIT_COMMON_DIR": str(redirects / "common-dir"),
            "GIT_OBJECT_DIRECTORY": str(redirects / "objects"),
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": str(redirects / "alternate-objects"),
            "GIT_CEILING_DIRECTORIES": str(redirects),
            "GIT_PREFIX": "injected-prefix/",
        }

        with patch.dict(os.environ, injected):
            result = self._create()

        manifest = recovery_snapshot.verify_snapshot(Path(result["snapshot"]))
        self.assertEqual(manifest["repository_identity"]["head"], original_head)
        self.assertEqual(git(self.repo, "status", "--porcelain=v1", "-z", "--untracked-files=all"), original_status)
        self.assertEqual(index.read_bytes(), original_index)
        self.assertFalse(any((redirects / name).exists() for name in ("index", "objects", "alternate-objects")))

    def test_environment_selected_attribute_source_cannot_hide_active_filter(self):
        (self.repo / ".gitattributes").write_text("tracked.txt filter=sentinel\n")
        git(self.repo, "add", ".gitattributes")
        marker = self.root / "filter-marker"
        git(self.repo, "config", "--local", "filter.sentinel.clean", "touch " + shlex.quote(str(marker)))

        with patch.dict(os.environ, {"GIT_ATTR_SOURCE": "HEAD"}):
            with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "external clean or smudge filter"):
                self._create()
        self.assertFalse(marker.exists())

    def test_external_attributes_file_filter_is_rejected_before_recovery(self):
        attributes = self.root / "external-attributes"
        attributes.write_text("tracked.txt filter=external\n")
        git(self.repo, "config", "--local", "core.attributesFile", str(attributes))

        with self.assertRaisesRegex(recovery_snapshot.SnapshotError, "external clean or smudge filter"):
            self._create()

    def test_global_and_system_hooks_configuration_is_isolated_during_recovery(self):
        global_config = self.root / "external-global-config"
        system_config = self.root / "external-system-config"
        global_hooks = self.root / "global-hooks"
        system_hooks = self.root / "system-hooks"
        global_hooks.mkdir()
        system_hooks.mkdir()
        global_marker = self.root / "global-hook-marker"
        system_marker = self.root / "system-hook-marker"
        for hooks, marker in ((global_hooks, global_marker), (system_hooks, system_marker)):
            hook = hooks / "post-checkout"
            hook.write_text("#!/bin/sh\n/usr/bin/touch " + shlex.quote(str(marker)) + "\n")
            hook.chmod(0o755)
        global_config.write_text(f"[core]\n\thooksPath = {global_hooks}\n")
        system_config.write_text(f"[core]\n\thooksPath = {system_hooks}\n")

        with patch.dict(os.environ, {
            "GIT_CONFIG_GLOBAL": str(global_config),
            "GIT_CONFIG_SYSTEM": str(system_config),
            "GIT_CONFIG_NOSYSTEM": "0",
        }):
            result = self._create()

        self.assertEqual(result["rehearsal"], "PASS")
        self.assertFalse(global_marker.exists())
        self.assertFalse(system_marker.exists())

    def test_new_fingerprint_binds_all_recovery_relevant_captured_fields(self):
        state = recovery_snapshot._capture_worktree({"path": str(self.repo)}, 0)
        refs = recovery_snapshot._refs_state(self.repo)
        original = recovery_snapshot._signature([state], refs)
        mutations = {
            "replay_config": {
                **state["replay_config"],
                "core.autocrlf": "false" if state["replay_config"]["core.autocrlf"] != "false" else "true",
            },
            "index_mode": 0o600 if state["index_mode"] != 0o600 else 0o644,
            "shared_index_name": "sharedindex." + "0" * 40,
            "gitdir_path": state["gitdir_path"] + ".changed",
        }
        for field, value in mutations.items():
            with self.subTest(field=field):
                changed = dict(state)
                changed[field] = value
                self.assertNotEqual(recovery_snapshot._signature([changed], refs), original)


if __name__ == "__main__":
    unittest.main()
