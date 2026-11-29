"""Exercise immutable, path-confined external evidence publication."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import publish_evidence as publisher


class EvidencePublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(lambda: __import__("shutil").rmtree(self.temp))
        self.root = self.temp / "evidence"
        self.root.mkdir()
        self.source_dir = self.temp / "working"
        self.source_dir.mkdir()

    def source(self, name, data):
        path = self.source_dir / name
        path.write_bytes(data)
        return path

    def publish(self, source, destination, exit_code=0):
        return publisher.publish_artifact(source, self.root, destination,
                                         validation_exit_code=exit_code,
                                         validation_completed=True)

    def test_first_publish_and_identical_reuse_preserve_exact_bytes(self):
        source = self.source("run.log", b"complete validation output\n")
        before = source.read_bytes()

        first = self.publish(source, "BST-CFG-TEST/run-1/domain.log")
        second = self.publish(source, "BST-CFG-TEST/run-1/domain.log")

        destination = self.root / "BST-CFG-TEST/run-1/domain.log"
        self.assertEqual(first.status, "published")
        self.assertEqual(second.status, "reused-identical")
        self.assertEqual(first.sha256, hashlib.sha256(before).hexdigest())
        self.assertEqual(second.sha256, first.sha256)
        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(source.read_bytes(), before)

    def test_different_bytes_cannot_replace_receipt_referenced_artifact(self):
        original = self.source("first.log", b"original receipt bytes")
        replacement = self.source("second.log", b"new run bytes")
        published = self.publish(original, "run/artifact.log")
        destination = self.root / "run/artifact.log"
        before = destination.read_bytes()

        with self.assertRaises(publisher.EvidenceDestinationConflict):
            self.publish(replacement, "run/artifact.log")

        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(hashlib.sha256(destination.read_bytes()).hexdigest(), published.sha256)
        self.assertEqual(replacement.read_bytes(), b"new run bytes")

    def test_rejects_traversal_absolute_and_noncanonical_paths(self):
        source = self.source("run.log", b"candidate")
        for path in ("../escape.log", "/absolute.log", "run//double.log", "run/./dot.log", "run\\escape.log", ""):
            with self.subTest(path=path), self.assertRaises(publisher.UnsafeEvidencePath):
                self.publish(source, path)
        self.assertFalse((self.temp / "escape.log").exists())

    def test_rejects_symlink_destination_and_symlink_parent(self):
        source = self.source("run.log", b"candidate")
        target = self.root / "outside.log"
        target.write_bytes(b"untouched")
        (self.root / "link.log").symlink_to(target)
        with self.assertRaises(publisher.UnsafeEvidencePath):
            self.publish(source, "link.log")
        (self.root / "linked-parent").symlink_to(self.source_dir, target_is_directory=True)
        with self.assertRaises(publisher.UnsafeEvidencePath):
            self.publish(source, "linked-parent/published.log")
        self.assertEqual(target.read_bytes(), b"untouched")
        self.assertFalse((self.source_dir / "published.log").exists())

    def test_rejects_existing_multiply_linked_destination(self):
        source = self.source("run.log", b"candidate")
        destination = self.root / "existing.log"
        destination.write_bytes(b"protected bytes")
        alias = self.root / "alias.log"
        os.link(destination, alias)
        before = destination.read_bytes()

        with self.assertRaises(publisher.UnsafeEvidencePath):
            self.publish(source, "existing.log")

        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(alias.read_bytes(), before)

    def assert_hardlink_alias_rejected(self, aliases):
        source = self.source("candidate.log", b"same immutable bytes")
        destination = self.root / "existing.log"
        destination.write_bytes(b"same immutable bytes")
        before = destination.read_bytes()
        before_digest = hashlib.sha256(before).hexdigest()
        alias_paths = []
        for index, (parent, name) in enumerate(aliases):
            directory = self.root / parent
            directory.mkdir(parents=True, exist_ok=True)
            alias = directory / name
            os.link(destination, alias)
            alias_paths.append(alias)

        self.assertGreater(os.stat(destination).st_nlink, 1)
        with self.assertRaisesRegex(publisher.UnsafeEvidencePath, "unaccounted hard-link alias"):
            self.publish(source, "existing.log")

        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(hashlib.sha256(destination.read_bytes()).hexdigest(), before_digest)
        self.assertEqual(os.stat(destination).st_nlink, len(alias_paths) + 1)
        for alias in alias_paths:
            self.assertEqual(alias.read_bytes(), before)

    def test_existing_regular_destination_with_one_link_is_reused(self):
        source = self.source("run.log", b"same immutable bytes")
        destination = self.root / "existing.log"
        destination.write_bytes(source.read_bytes())
        self.assertEqual(os.stat(destination).st_nlink, 1)

        result = self.publish(source, "existing.log")

        self.assertEqual(result.status, "reused-identical")
        self.assertEqual(destination.read_bytes(), source.read_bytes())
        self.assertEqual(os.stat(destination).st_nlink, 1)

    def test_ordinary_external_hard_link_is_rejected(self):
        self.assert_hardlink_alias_rejected([("external", "alias.log")])

    def test_fabricated_staging_looking_alias_is_rejected(self):
        self.assert_hardlink_alias_rejected([(".", ".bystore-evidence-fabricated.tmp")])

    def test_fabricated_staging_alias_plus_external_hard_link_is_rejected(self):
        self.assert_hardlink_alias_rejected([
            (".", ".bystore-evidence-fabricated.tmp"), ("external", "alias.log"),
        ])

    def test_multiple_fabricated_staging_aliases_are_rejected(self):
        self.assert_hardlink_alias_rejected([
            (".", ".bystore-evidence-first.tmp"), (".", ".bystore-evidence-second.tmp"),
        ])

    def test_failed_staging_leaves_no_destination_or_temporary_file(self):
        source = self.source("run.log", b"candidate")
        with patch.object(publisher, "_write_all", side_effect=OSError("injected write failure")):
            with self.assertRaises(publisher.EvidencePublicationError):
                self.publish(source, "run/artifact.log")
        self.assertFalse((self.root / "run/artifact.log").exists())
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])
        self.assertEqual(source.read_bytes(), b"candidate")

    def test_directory_sync_failure_after_promotion_preserves_bytes_for_exact_retry(self):
        source = self.source("run.log", b"candidate")
        real_sync = publisher._sync_directory
        calls = 0

        def fail_after_promotion(descriptor):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise OSError("injected directory sync failure")
            return real_sync(descriptor)

        with patch.object(publisher, "_sync_directory", side_effect=fail_after_promotion):
            with self.assertRaisesRegex(publisher.EvidencePublicationError, "retry reconciliation"):
                self.publish(source, "run/artifact.log")

        destination = self.root / "run/artifact.log"
        self.assertEqual(destination.read_bytes(), b"candidate")
        self.assertEqual(os.stat(destination).st_nlink, 1)
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])
        retry = self.publish(source, "run/artifact.log")
        self.assertEqual(retry.status, "reused-identical")

    def test_file_sync_failure_never_publishes_and_cleans_owned_stage(self):
        source = self.source("run.log", b"candidate")
        with patch.object(publisher, "_sync_file", side_effect=OSError("injected file sync failure")):
            with self.assertRaises(publisher.EvidencePublicationError):
                self.publish(source, "run/artifact.log")
        self.assertFalse((self.root / "run/artifact.log").exists())
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])

    def test_initial_directory_sync_failure_cleans_owned_stage(self):
        source = self.source("run.log", b"candidate")
        real_sync = publisher._sync_directory
        calls = 0

        def fail_initial(descriptor):
            nonlocal calls
            calls += 1
            if calls == 1:
                raise OSError("injected initial directory sync failure")
            return real_sync(descriptor)

        with patch.object(publisher, "_sync_directory", side_effect=fail_initial):
            with self.assertRaises(publisher.EvidencePublicationError):
                self.publish(source, "run/artifact.log")
        self.assertFalse((self.root / "run/artifact.log").exists())
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])

    def test_promotion_failure_preserves_existing_destination_bytes(self):
        source = self.source("run.log", b"candidate")
        destination = self.root / "run/artifact.log"
        destination.parent.mkdir()
        destination.write_bytes(b"existing different bytes")
        before = destination.read_bytes()
        before_digest = hashlib.sha256(before).hexdigest()
        with patch.object(publisher, "_rename_exclusive", side_effect=OSError("injected promotion failure")):
            with self.assertRaises(publisher.EvidencePublicationError):
                self.publish(source, "run/artifact.log")
        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(hashlib.sha256(destination.read_bytes()).hexdigest(), before_digest)
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])

    def test_staging_cleanup_failure_is_reported_and_residual_is_not_auto_deleted(self):
        source = self.source("run.log", b"candidate")
        with patch.object(publisher, "_rename_exclusive", side_effect=InterruptedError("injected interruption")), \
             patch.object(publisher, "_remove_owned_staging", side_effect=OSError("injected cleanup failure")):
            with self.assertRaisesRegex(publisher.EvidencePublicationError, "cleanup"):
                self.publish(source, "run/artifact.log")
        destination = self.root / "run/artifact.log"
        self.assertFalse(destination.exists())
        residuals = list(self.root.rglob(".bystore-evidence-*.tmp"))
        self.assertEqual(len(residuals), 1)
        residual = residuals[0]
        residual_bytes = residual.read_bytes()
        self.assertEqual(residual_bytes, b"candidate")

        retry = self.publish(source, "run/artifact.log")
        self.assertEqual(retry.status, "published")
        self.assertEqual(destination.read_bytes(), b"candidate")
        self.assertEqual(residual.read_bytes(), residual_bytes)
        self.assertEqual(os.stat(destination).st_nlink, 1)

    def test_interruption_before_promotion_cleans_stage_and_retry_succeeds(self):
        source = self.source("run.log", b"candidate")
        with patch.object(publisher, "_rename_exclusive", side_effect=InterruptedError("injected interruption")):
            with self.assertRaises(publisher.EvidencePublicationError):
                self.publish(source, "run/artifact.log")
        self.assertFalse((self.root / "run/artifact.log").exists())
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])
        self.assertEqual(self.publish(source, "run/artifact.log").status, "published")

    def test_receipt_write_failure_does_not_remove_published_artifact(self):
        source = self.source("run.log", b"verified artifact awaiting receipt")
        publication = self.publish(source, "run/artifact.log")
        destination = self.root / publication.path
        before = destination.read_bytes()
        before_digest = hashlib.sha256(before).hexdigest()

        def fail_receipt_write(_publication):
            raise OSError("injected canonical receipt write failure")

        with self.assertRaisesRegex(OSError, "receipt write failure"):
            fail_receipt_write(publication)

        self.assertEqual(destination.read_bytes(), before)
        self.assertEqual(hashlib.sha256(destination.read_bytes()).hexdigest(), before_digest)

    def test_existing_nonregular_destination_is_rejected_without_mutation(self):
        source = self.source("run.log", b"candidate")
        directory = self.root / "entry"
        directory.mkdir()
        with self.assertRaises(publisher.UnsafeEvidencePath):
            self.publish(source, "entry")
        self.assertTrue(directory.is_dir())

    def test_concurrent_different_publications_have_one_winner_and_no_overwrite(self):
        sources = [self.source("a.log", b"publisher A"), self.source("b.log", b"publisher B")]
        destination = self.root / "concurrent/artifact.log"
        barrier = threading.Barrier(2)
        link = publisher._rename_exclusive

        def synchronized_link(*args):
            barrier.wait(timeout=5)
            return link(*args)

        def publish(source):
            try:
                return self.publish(source, "concurrent/artifact.log").status
            except publisher.EvidenceDestinationConflict:
                return "conflict"

        with patch.object(publisher, "_rename_exclusive", side_effect=synchronized_link):
            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(publish, sources))

        self.assertEqual(sorted(results), ["conflict", "published"])
        self.assertIn(destination.read_bytes(), {b"publisher A", b"publisher B"})
        self.assertEqual(os.stat(destination).st_nlink, 1)
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])

    def test_concurrent_identical_publications_reconcile_to_one_immutable_file(self):
        sources = [self.source("a.log", b"same bytes"), self.source("b.log", b"same bytes")]
        destination = self.root / "concurrent-identical/artifact.log"
        barrier = threading.Barrier(2)
        link = publisher._rename_exclusive

        def synchronized_link(*args):
            barrier.wait(timeout=5)
            return link(*args)

        def publish(source):
            return self.publish(source, "concurrent-identical/artifact.log").status

        with patch.object(publisher, "_rename_exclusive", side_effect=synchronized_link):
            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(publish, sources))

        self.assertEqual(sorted(results), ["published", "reused-identical"])
        self.assertEqual(destination.read_bytes(), b"same bytes")
        self.assertEqual(os.stat(destination).st_nlink, 1)
        self.assertEqual(list(self.root.rglob(".bystore-evidence-*.tmp")), [])

    def test_rejects_symlink_candidate(self):
        original = self.source("original.log", b"candidate")
        linked = self.source_dir / "linked.log"
        linked.symlink_to(original)
        with self.assertRaises(publisher.EvidencePublicationError):
            self.publish(linked, "run/linked.log")
        self.assertFalse((self.root / "run/linked.log").exists())

    def test_rejects_nonregular_candidate_without_blocking(self):
        fifo = self.source_dir / "output.fifo"
        os.mkfifo(fifo)
        with self.assertRaisesRegex(publisher.UnsafeEvidencePath, "regular file"):
            self.publish(fifo, "run/fifo.log")
        self.assertFalse((self.root / "run/fifo.log").exists())

    def test_published_tree_cannot_be_used_as_the_working_candidate(self):
        existing = self.root / "already-published.log"
        existing.write_bytes(b"published bytes")
        before = existing.read_bytes()
        with self.assertRaisesRegex(publisher.UnsafeEvidencePath, "outside the published"):
            self.publish(existing, "run/copied.log")
        self.assertEqual(existing.read_bytes(), before)
        self.assertFalse((self.root / "run/copied.log").exists())

    def test_failed_validation_output_can_be_preserved_as_completed_failure_evidence(self):
        source = self.source("failed.log", b"failed validation output")
        result = self.publish(source, "run/failed.log", exit_code=1)
        self.assertEqual(result.validation_exit_code, 1)
        self.assertEqual(result.validation_result, "failed")
        self.assertEqual((self.root / "run/failed.log").read_bytes(), b"failed validation output")

    def test_incomplete_validation_cannot_publish(self):
        source = self.source("partial.log", b"partial validation output")
        with self.assertRaisesRegex(publisher.EvidencePublicationError, "marked complete"):
            publisher.publish_artifact(source, self.root, "run/partial.log",
                                       validation_exit_code=0, validation_completed=False)
        self.assertFalse((self.root / "run/partial.log").exists())

    def test_new_validation_runs_use_distinct_immutable_paths(self):
        first = self.source("first.log", b"identical completed output")
        second = self.source("second.log", b"identical completed output")
        a = self.publish(first, "BST-CFG-TEST/run-a/focused.log")
        b = self.publish(second, "BST-CFG-TEST/run-b/focused.log")
        self.assertEqual(a.status, "published")
        self.assertEqual(b.status, "published")
        self.assertEqual(a.sha256, b.sha256)
        self.assertEqual((self.root / a.path).read_bytes(), (self.root / b.path).read_bytes())

    def test_command_line_emits_verified_digest_for_passing_run(self):
        source = self.source("run.log", b"completed\n")
        out = __import__("io").StringIO()
        with patch("sys.stdout", out):
            status = publisher.main([
                "--candidate", str(source), "--evidence-root", str(self.root),
                "--path", "run/cli.log", "--validation-exit-code", "0", "--validation-complete",
            ])
        self.assertEqual(status, 0)
        result = __import__("json").loads(out.getvalue())
        self.assertEqual(result["sha256"], hashlib.sha256(b"completed\n").hexdigest())
        self.assertEqual(result["status"], "published")
        self.assertEqual(result["validation_result"], "passed")

    def test_command_line_preserves_nonzero_validation_as_failed_evidence(self):
        source = self.source("failed.log", b"completed failure output\n")
        result = __import__("subprocess").run(
            [
                sys.executable,
                str(Path(publisher.__file__).resolve()),
                "--candidate", str(source),
                "--evidence-root", str(self.root),
                "--path", "run/failed.log",
                "--validation-exit-code", "1",
                "--validation-complete",
            ],
            check=False,
            capture_output=True,
            text=True,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        report = __import__("json").loads(result.stdout)
        self.assertEqual(report["validation_exit_code"], 1)
        self.assertEqual(report["validation_result"], "failed")
        self.assertEqual(report["status"], "published")
        self.assertEqual((self.root / "run/failed.log").read_bytes(), source.read_bytes())


if __name__ == "__main__":
    unittest.main()
