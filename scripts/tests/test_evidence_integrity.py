"""Regression coverage for the narrowly authorized historical evidence disposition."""

from copy import deepcopy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_task_index as roadmap
import evidence_integrity as integrity
import roadmap_lifecycle as lifecycle


REPO = Path(__file__).resolve().parents[2]
EVIDENCE_ROOT = Path("/Volumes/BuWork/codex/byStore/licensing-history/evidence-root")


class HistoricalEvidenceIntegrityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cards = roadmap.read_cards({
            str(path.relative_to(REPO)): path.read_text()
            for path in (REPO / "docs/roadmap").glob("tasks-*.md")
        })
        cls.policy = json.loads((REPO / "docs/roadmap/plan-governance.json").read_text())

    def registry_result(self, policy=None):
        return integrity.validate_registry(self.cards, policy or deepcopy(self.policy))

    def audit_real_root(self, *, policy=None):
        return integrity.audit_external_evidence(
            self.cards,
            policy or deepcopy(self.policy),
            environ={"BYSTORE_EVIDENCE_ROOT": str(EVIDENCE_ROOT)},
        )

    def test_exact_authorization_and_two_dispositions_bind_original_records(self):
        registry = self.registry_result()
        self.assertEqual(registry.errors, [])
        self.assertEqual(registry.disposition_errors, {})
        self.assertEqual(registry.approvals_errors, [])
        self.assertEqual(set(registry.by_id), {
            integrity.AUTHORIZED_ARTIFACTS["focused-domain"]["disposition_id"],
            integrity.AUTHORIZED_ARTIFACTS["domain-suite"]["disposition_id"],
        })
        self.assertEqual(len(registry.by_artifact), 2)
        self.assertEqual(
            self.cards["BST-CFG-0023"].row["implementation_and_validation_evidence"],
            json.loads((REPO / "docs/roadmap/tasks-039-079.md").read_text().split(
                "#### BST-CFG-0023 —", 1)[1].split("```yaml", 1)[1].split("```", 1)[0].strip())[
                    "implementation_and_validation_evidence"],
        )

    def test_external_audit_keeps_integrity_separate_from_current_qualification(self):
        report = self.audit_real_root()
        old_receipt = "BST-CFG-0023-20261129-CORRECTIVE-T01-T15"
        # This audits the live repository registry; exact totals change as valid task
        # evidence is added. Preserve complete accounting and the approved dispositions.
        self.assertGreater(report.artifact_references, 0)
        self.assertGreater(report.unique_artifact_paths, 0)
        self.assertLessEqual(report.unique_artifact_paths, report.artifact_references)
        self.assertEqual(report.historically_compromised, 2)
        self.assertEqual(report.missing_artifacts, 0)
        self.assertEqual(report.unresolved_digest_mismatches, 0)
        self.assertEqual(report.invalid_dispositions, 0)
        self.assertEqual(report.invalid_approvals, 0)
        self.assertEqual(report.historical_byte_recovery, "INCOMPLETE")
        self.assertIn(old_receipt, report.failures_by_evidence)
        self.assertNotIn("HISTORICALLY_COMPROMISED", report.failures_by_evidence[old_receipt])

        old, positions = roadmap.baseline(REPO)
        obligations = lifecycle.definitions(self.cards)
        current = lifecycle.evaluate(
            REPO, self.cards, old, obligations, self.policy["validation_evidence"],
            report.failures_by_evidence, self.policy.get("toolchain_transition"),
        )
        registry = self.registry_result()
        integrity._finalize_current_qualification(
            report, self.cards, self.policy, registry, report.artifact_results, current)
        report.integrity_policy_result = "PASS" if (
            report.current_qualification_valid
            and report.compromised_active_qualification == 0
            and report.invalid_dispositions == 0
            and report.invalid_approvals == 0
            and report.missing_artifacts == 0
            and report.unresolved_digest_mismatches == 0
        ) else "FAIL"

        self.assertEqual(report.integrity_policy_result, "PASS")
        self.assertTrue(report.current_qualification_valid)
        self.assertEqual(report.compromised_active_qualification, 0)
        self.assertEqual(report.classifications.count({
            "task_id": "BST-CFG-0023",
            "receipt_id": old_receipt,
            "artifact_id": "focused-domain",
            "path": integrity.AUTHORIZED_ARTIFACTS["focused-domain"]["path"],
            "sha256": integrity.AUTHORIZED_ARTIFACTS["focused-domain"]["observed"],
            "classification": "HISTORICALLY_COMPROMISED",
        }), 1)
        classification_counts = report.as_json()["classification_counts"]
        self.assertEqual(classification_counts, {
            "HISTORICALLY_COMPROMISED": 2,
            "VERIFIED": report.digest_verified,
        })
        self.assertEqual(sum(classification_counts.values()), report.artifact_references)
        for obligation in ("BST-CFG-0023/T01", "BST-CFG-0023/T15"):
            self.assertEqual(current[obligation].status, "PASS")
            records = self.cards["BST-CFG-0023"].row.get("toolchain_transition_evidence", [])
            successors = [integrity._toolchain_successor("BST-CFG-0023", record, self.policy)
                          for record in records]
            selected = [receipt for item in successors if item
                        for key, receipt in [item] if key == obligation]
            self.assertEqual(current[obligation].receipt,
                             selected[-1] if selected else "bst-cfg-0023-20261129-corrective-final")

    def test_transition_successors_do_not_modify_the_preserved_inventory(self):
        import os
        fd = os.open(EVIDENCE_ROOT.parent / "incidents" / integrity.PRESERVATION_BUNDLE_ID, os.O_RDONLY)
        try:
            integrity._validate_preserved_original_records(fd, self.cards, self.policy)
            cards = dict(self.cards)
            card = deepcopy(cards["BST-CFG-0023"])
            cards[card.id] = card
            records = card.row["toolchain_transition_evidence"]
            card.row["implementation_and_validation_evidence"].append(deepcopy(records[0]))
            with self.assertRaisesRegex(integrity.IntegrityError, "original task evidence"):
                integrity._validate_preserved_original_records(fd, cards, self.policy)
        finally:
            os.close(fd)

    def test_transition_successor_requires_exact_independent_binding(self):
        task = "BST-CFG-0023"
        records = self.cards[task].row["toolchain_transition_evidence"]
        self.assertTrue(integrity._valid_transition_chain(task, records, self.policy))
        for index, record in enumerate(records):
            with self.subTest(evidence=record["evidence_id"]):
                self.assertIsNotNone(integrity._toolchain_successor(task, record, self.policy))
                for mutate in (
                    lambda r: r["replaces_selected_receipts"].clear(),
                    lambda r: r["external_artifacts"].clear(),
                    lambda r: r.update(evidence_id="UNRELATED-EVIDENCE"),
                    lambda r: r.update(receipt_ids=["unrelated"]),
                ):
                    cards = dict(self.cards)
                    card = deepcopy(cards[task])
                    cards[task] = card
                    mutate(card.row["toolchain_transition_evidence"][index])
                    self.assertTrue(integrity.validate_registry(cards, self.policy).errors)
                policy = deepcopy(self.policy)
                receipt_id = record["receipt_ids"][0]
                policy["validation_evidence"][receipt_id]["claims"][0]["requires"] = {"other": "receipt"}
                self.assertIsNone(integrity._toolchain_successor(task, record, policy))

    def test_later_successor_must_extend_exact_independent_chain(self):
        task = "BST-CFG-0023"
        records = deepcopy(self.cards[task].row["toolchain_transition_evidence"])
        policy = deepcopy(self.policy)
        previous = records[-1]
        previous_id = previous["receipt_ids"][0]
        receipt = deepcopy(policy["validation_evidence"][previous_id])
        claim = receipt["claims"][0]
        evidence_id = "CFG0023-EXACT-REQUALIFICATION-FIXTURE"
        current_id = "cfg0023-exact-requalification-fixture"
        receipt["evidence_id"] = evidence_id
        claim["generation"] += 1
        policy["validation_evidence"][current_id] = receipt
        current = {
            "evidence_id": evidence_id, "receipt_ids": [current_id],
            "replaces_selected_receipts": {claim["obligation"]: previous_id},
            "external_artifacts": [{"id": current_id, "path": "fixture/independent-current.json",
                                    "sha256": "a" * 64}],
        }
        self.assertTrue(integrity._valid_transition_chain(task, [*records, current], policy))
        self.assertFalse(integrity._valid_transition_chain(task, [current, *records], policy))
        fork = deepcopy(current)
        fork["replaces_selected_receipts"][claim["obligation"]] = records[0]["receipt_ids"][0]
        self.assertFalse(integrity._valid_transition_chain(task, [*records, fork], policy))
        current["external_artifacts"][0]["path"] = previous["external_artifacts"][0]["path"]
        self.assertFalse(integrity._valid_transition_chain(task, [*records, current], policy))

    def test_next_toolchain_preserves_the_prior_independent_successors(self):
        task = "BST-CFG-0023"
        records = deepcopy(self.cards[task].row["toolchain_transition_evidence"])
        policy = deepcopy(self.policy)
        previous = records[-1]
        previous_id = previous["receipt_ids"][0]
        receipt = deepcopy(policy["validation_evidence"][previous_id])
        claim = receipt["claims"][0]
        obligation = claim["obligation"]
        claim["generation"] += 1
        prior = dict(policy["toolchain_transition"])
        history = prior.pop("previous", [])
        pin = "f" * 64
        policy["toolchain_transition"] = {
            "authorization": "fixture second transition",
            "pin_sha256": pin,
            "first_generation": {obligation: claim["generation"]},
            "previous": [*history, prior],
        }
        receipt["evidence_id"] = "CFG0023-SECOND-TOOLCHAIN-FIXTURE"
        current_id = "cfg0023-second-toolchain-fixture"
        receipt["environment"]["toolchain_sha256"] = pin
        policy["validation_evidence"][current_id] = receipt
        current = {
            "evidence_id": receipt["evidence_id"], "receipt_ids": [current_id],
            "replaces_selected_receipts": {obligation: previous_id},
            "external_artifacts": [{"id": current_id, "path": "fixture/second-transition.json",
                                    "sha256": "a" * 64}],
        }
        self.assertTrue(integrity._valid_transition_chain(task, [*records, current], policy))
        receipt["environment"]["toolchain_sha256"] = prior["pin_sha256"]
        self.assertFalse(integrity._valid_transition_chain(task, [*records, current], policy))

    def test_scope_mutations_fail_closed(self):
        mutations = {
            "unknown receipt": lambda p, d: d.update(receipt_id="unknown-receipt"),
            "wrong task": lambda p, d: d.update(task_id="BST-CFG-0024"),
            "wrong generation": lambda p, d: d.update(receipt_generation=3),
            "unknown artifact": lambda p, d: d.update(artifact_id="roadmap-python-suite"),
            "wrong path": lambda p, d: d.update(artifact_path="other/path.log"),
            "wrong expected digest": lambda p, d: d.update(original_expected_sha256="1" * 64),
            "wrong observed digest": lambda p, d: d.update(observed_sha256="2" * 64),
            "wrong incident": lambda p, d: d.update(incident_id="another-incident"),
            "wrong approval": lambda p, d: d.update(approval_id="another-approval"),
            "wrong preservation digest": lambda p, d: d["preservation"].update(manifest_sha256="3" * 64),
            "wrong recovery evidence": lambda p, d: d["recovery"].update(evidence_sha256="4" * 64),
            "wrong replacement": lambda p, d: d["replacement_qualification"].update(receipt_id="unrelated"),
            "wrong replacement generation": lambda p, d: d["replacement_qualification"].update(receipt_generation=2),
        }
        for label, mutate in mutations.items():
            with self.subTest(label=label):
                policy = deepcopy(self.policy)
                disposition = policy["historical_evidence_integrity"]["dispositions"][0]
                mutate(policy, disposition)
                result = self.registry_result(policy)
                self.assertTrue(result.errors or result.disposition_errors or result.approvals_errors)

    def test_duplicate_blank_and_unapproved_dispositions_fail_closed(self):
        for label, change in (
            ("duplicate", lambda entries: entries.append(deepcopy(entries[0]))),
            ("extra unauthorized", lambda entries: entries.append({**deepcopy(entries[0]), "id": "BST-CFG-0023-EXTRA"})),
            ("missing authorized", lambda entries: entries.pop()),
        ):
            with self.subTest(label=label):
                policy = deepcopy(self.policy)
                change(policy["historical_evidence_integrity"]["dispositions"])
                result = self.registry_result(policy)
                self.assertTrue(result.errors or result.disposition_errors)

    def test_approval_replay_or_scope_expansion_is_rejected(self):
        for mutate in (
            lambda approval: approval["scope"].pop(),
            lambda approval: approval["scope"][0].update(observed_sha256="9" * 64),
            lambda approval: approval.update(cryptographic_signature="fabricated"),
            lambda approval: approval.update(authorization_source={"path": "elsewhere", "sha256": "a" * 64}),
        ):
            with self.subTest(mutation=repr(mutate)):
                policy = deepcopy(self.policy)
                mutate(policy["historical_evidence_integrity"]["approvals"][0])
                result = self.registry_result(policy)
                self.assertTrue(result.errors or result.disposition_errors or result.approvals_errors)

    def test_replacement_must_be_current_and_independent(self):
        report = self.audit_real_root()
        old, _ = roadmap.baseline(REPO)
        obligations = lifecycle.definitions(self.cards)
        current = lifecycle.evaluate(
            REPO, self.cards, old, obligations, self.policy["validation_evidence"],
            report.failures_by_evidence, self.policy.get("toolchain_transition"),
        )
        current["BST-CFG-0023/T01"] = lifecycle.Result("STALE", "bst-cfg-0023-20261129-corrective-final")
        integrity._finalize_current_qualification(
            report, self.cards, self.policy, self.registry_result(), report.artifact_results, current)
        self.assertFalse(report.current_qualification_valid)
        self.assertEqual(report.compromised_active_qualification, 0)

    def test_unregistered_mismatch_never_gets_an_automatic_exception(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "run.log").write_bytes(b"changed bytes")
            card = type("FixtureCard", (), {
                "id": "BST-DEV-0032",
                "row": {"implementation_and_validation_evidence": [{
                    "evidence_id": "fixture-evidence",
                    "external_artifact_root_environment": "BYSTORE_EVIDENCE_ROOT",
                    "external_artifacts": [{"id": "artifact", "path": "run.log", "sha256": "0" * 64}],
                }]},
            })()
            report = integrity.audit_external_evidence(
                {"BST-DEV-0032": card}, {}, environ={"BYSTORE_EVIDENCE_ROOT": directory})
            self.assertEqual(report.digest_verified, 0)
            self.assertEqual(report.historically_compromised, 0)
            self.assertEqual(report.unresolved_digest_mismatches, 1)
            self.assertEqual(report.integrity_policy_result, "FAIL")

    def test_observed_bytes_change_after_disposition_is_unresolved(self):
        target = integrity.AUTHORIZED_ARTIFACTS["focused-domain"]["path"]
        original_reader = integrity._read_external_hash

        def changed(root, relative):
            if relative == target:
                return "9" * 64, 123
            return original_reader(root, relative)

        with patch.object(integrity, "_read_external_hash", side_effect=changed):
            report = self.audit_real_root()
        self.assertEqual(report.historically_compromised, 1)
        self.assertEqual(report.unresolved_digest_mismatches, 1)
        self.assertEqual(report.invalid_dispositions, 0)
        self.assertEqual(report.integrity_policy_result, "FAIL")

    def test_missing_compromised_artifact_does_not_use_preservation_as_current_bytes(self):
        target = integrity.AUTHORIZED_ARTIFACTS["focused-domain"]["path"]
        original_reader = integrity._read_external_hash

        def missing(root, relative):
            if relative == target:
                raise FileNotFoundError(relative)
            return original_reader(root, relative)

        with patch.object(integrity, "_read_external_hash", side_effect=missing):
            report = self.audit_real_root()
        self.assertEqual(report.missing_artifacts, 1)
        self.assertEqual(report.historically_compromised, 1)
        self.assertEqual(report.integrity_policy_result, "FAIL")

    def test_preservation_failure_cannot_yield_a_historical_disposition(self):
        with patch.object(integrity, "_validate_disposition_preservation",
                          side_effect=integrity.IntegrityError("injected preservation failure")):
            report = self.audit_real_root()
        self.assertEqual(report.historically_compromised, 0)
        self.assertEqual(report.invalid_dispositions, 2)
        self.assertEqual(report.unresolved_digest_mismatches, 2)
        self.assertEqual(report.integrity_policy_result, "FAIL")

    def test_original_bytes_require_explicit_disposition_closure(self):
        target = integrity.AUTHORIZED_ARTIFACTS["focused-domain"]
        original_reader = integrity._read_external_hash
        baseline = self.audit_real_root()

        def recovered(root, relative):
            if relative == target["path"]:
                return target["expected"], 1
            return original_reader(root, relative)

        with patch.object(integrity, "_read_external_hash", side_effect=recovered):
            report = self.audit_real_root()
        self.assertEqual(report.artifact_references, baseline.artifact_references)
        self.assertEqual(report.digest_verified, baseline.digest_verified + 1)
        self.assertEqual(report.historically_compromised, baseline.historically_compromised - 1)
        self.assertEqual(report.invalid_dispositions, baseline.invalid_dispositions + 1)
        # The exact original bytes are now present, so this is a disposition
        # closure failure rather than an unresolved digest mismatch.
        self.assertEqual(report.unresolved_digest_mismatches,
                         baseline.unresolved_digest_mismatches)
        self.assertEqual(report.integrity_policy_result, "FAIL")


if __name__ == "__main__":
    unittest.main()
