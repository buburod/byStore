"""Exercise the canonical validator against controlled positive and negative plans."""

from copy import deepcopy
import hashlib
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_task_index as roadmap
import roadmap_lifecycle as lifecycle


BASE = "BST-PST-0005"
REPAIR = "BST-DEV-0032"
END = "BST-VAL-0043"
CATALOG = "docs/roadmap/tasks-fixture.md"


class RoadmapValidatorTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for path in ("Sources/base.swift", "Sources/repair.swift", "Sources/final.swift"):
            local = self.root / path
            local.parent.mkdir(exist_ok=True)
            local.write_text("recorded test fixture\n")
        self.sources = {"FEAT-001": "docs/ARCHITECTURE.md"}
        self.entries = {
            BASE: self.card(BASE, 1, "base", historical=True),
            REPAIR: self.card(REPAIR, 2, "repair"),
            END: self.card(END, 3, "final"),
        }
        catalog = self.root / CATALOG
        catalog.parent.mkdir(parents=True, exist_ok=True)
        catalog.write_text("\n".join(
            f"#### {key}\nImplementation and Validation Evidence: {key}-T01"
            for key in self.entries
        ) + "\n")
        frozen = self.row(BASE)
        frozen["implementation_status"] = "IMPLEMENTED"
        frozen["validation_status"] = "PASS"
        frozen["derived_done"] = True
        frozen["local_validation"]["status"] = "PASS"
        path = "Sources/base.swift"
        frozen["delivery"][0]["status"] = "VERIFIED"
        frozen["delivery"][0]["receipt"] = self.receipt(path, BASE+"/scoped-result")
        self.original = {BASE: roadmap.Card(CATALOG, deepcopy({
            k: v for k, v in frozen.items() if k not in {"delivery", "schedule", "local_validation",
                                              "scope_review", "conditions", "scheduling_dependencies",
                                              "closure_stages"}
        }), 1)}
        self.positions = {BASE: (1, "BATCH-001")}
        self.input(REPAIR, BASE)
        self.input(END, REPAIR)
        self.row(END)["implementation_status"] = "DRAFT"
        self.policy = {
            "version": 2,
            "baseline": {"revision": roadmap.BASELINE, "historical_through": BASE},
            "admitted_tasks": {REPAIR: "tasks-fixture.md", END: "tasks-fixture.md"},
            "terminal": {"task": END, "required_named_ancestors": [REPAIR]},
            "validation_evidence": {},
            "acceptance_transfers": {},
            "requirements": {
                "FEAT-001": {"id": "FEAT-001", "source": "docs/ARCHITECTURE.md", "group": "feature-setting",
                             "implementation": BASE, "integration": REPAIR, "qualification": END,
                             "supporting": []}
            },
        }
        self.row(BASE)["responsibilities"] = {"implementation": ["FEAT-001"]}
        self.row(REPAIR)["responsibilities"] = {"integration": ["FEAT-001"]}
        self.row(END)["responsibilities"] = {"qualification": ["FEAT-001"]}
        self.record_result(BASE, "T01", BASE, "base-pass")

    def card(self, key, position, file, *, historical=False):
        path = f"Sources/{file}.swift"
        deps = {s: [] for s in roadmap.STAGES}
        row = {
            "task_id": key, "title": "Produce scoped result " + file,
            "schedule": {"position": position, "baseline_position": position if historical else None,
                         "batch": "BATCH-001" if historical else f"RUN-{position:03d}",
                         "baseline_batch": "BATCH-001" if historical else None, "historical": historical},
            "modules_involved": {"primary_owner": "M17"},
            "objective": "Deliver test fixture", "implementation_requirements": {"behavior": ["bound test"]},
            "inputs": ["locked scope"], "outputs": ["Scoped result"],
            "expected_files": {"create": [path], "modify": []},
            "related_adr_ids": [],
            "tests": {s: "Execute named positive and negative fixtures" for s in
                      ("automated", "integration", "physical_device", "regression")},
            "acceptance_criteria": ["Accept only the scoped result"],
            "validation_evidence": {"local": "Recorded task evidence"},
            "implementation_and_validation_evidence": [
                {"evidence_id": key + "-T01", "summary": "Controlled task-level evidence"}
            ],
            "validation_gates": [{"id":"T01", "mandatory":True, "applicable":True,
                                  "status":"PASS" if historical else "NOT_RUN",
                                  "artifact_matrix_revision":"fixture boundary and environment",
                                  "obligation":{"owner":key, "lane":"local_validation", "environment":"host",
                                                "acceptance":"Accept exact fixture or fail closed", "files":[path]}}],
            "dependencies": {"implementation": [], "validation": [], "redistribution_release": []} if historical else deps,
            "implementation_status": "READY", "validation_status": "NOT_RUN", "derived_done": False,
            "delivery": [{"id":"scoped-result", "exclusive":file, "stage":"implementation", "files":[path],
                          "description":"Scoped write/read evidence", "status":"PENDING", "receipt":None}],
            "local_validation": {"status":"NOT_RUN"}, "closure_stages": [],
            "scope_review": {"status":"VERIFIED", "basis":"Reviewed fixture", "receipt":f"{CATALOG}#{key.lower()}"},
            "conditions": [],
        }
        if historical:
            row["scheduling_dependencies"] = deps
        return roadmap.Card(CATALOG, row, position)

    def row(self, key):
        return self.entries[key].row

    def input(self, consumer, parent, *, stage="implementation", output="scoped-result"):
        self.entries[consumer].requires[stage].append(
            {"provider":parent, "output":output, "required_output":"Exact scoped input"})

    def receipt(self, path, subject, kind="inspection"):
        owner = subject.split("/", 1)[0]
        return {"type":kind, "subject":subject,"record":self.entries[owner].locator, "result":"PASS",
                "scope":"Fixture identity and revision", "observation":"Bounded outcome and rejection",
                "method":"read and compare controlled input", "sha256":{path:hashlib.sha256((self.root/path).read_bytes()).hexdigest()}}

    def validate(self, *, refresh=False):
        return roadmap.validate(self.root, self.entries, self.policy, self.original, self.positions, self.sources, {}, refresh=refresh)

    def deliver(self, key):
        row = self.row(key)
        path = row["delivery"][0]["files"][0]
        row["implementation_status"] = "IMPLEMENTED"
        row["delivery"][0]["status"] = "VERIFIED"
        row["delivery"][0]["receipt"] = self.receipt(path, key+"/scoped-result", kind="test")
        row["implementation_acceptance"] = {
            "criteria":lifecycle.canonical_digest(row["acceptance_criteria"]),
            "receipt":self.receipt(path, key+"/implementation-acceptance", kind="test"),
        }

    def add_gate(self, target, name, owner, *, lane="qualification", applicable=True):
        path = self.row(target)["delivery"][0]["files"][0]
        self.row(target)["validation_gates"].append({
            "id":name, "applicable":applicable, "mandatory":True, "status":"NOT_RUN",
            "rationale":"Explicitly excluded fixture cell" if not applicable else "Required controlled fixture",
            "artifact_matrix_revision":"same revision, controlled host fixture",
            "obligation":{"owner":owner, "lane":lane, "environment":"host",
                          "acceptance":"Fixture check " + name, "files":[path]},
        })

    def record_result(self, target, name, owner, rid, *, result="PASS", generation=1, requires=None):
        key = target+"/"+name
        case = lifecycle.definitions(self.entries)[key]
        files = {p:hashlib.sha256((self.root/p).read_bytes()).hexdigest() for p in case.files}
        inputs = dict(files)
        receipt = {
            "kind":"execution", "owner":owner, "result":result,
            "revision":lifecycle.canonical_digest(files),
            "environment":{"kind":case.environment, "identity":"Controlled unit fixture"},
            "record":self.entries[owner].locator, "evidence_id":owner + "-T01",
            "method":"Test fixture observation", "observation":"Deterministic expected result",
            "sha256":inputs,
            "claims":[{"obligation":key, "scope":case.scope, "generation":generation,
                       "requires":requires or {}}],
        }
        self.policy["validation_evidence"][rid] = receipt
        return receipt

    def test_execution_evidence_is_resolved_from_the_canonical_task(self):
        receipt = self.policy["validation_evidence"]["base-pass"]
        self.assertEqual(receipt["record"], self.entries[BASE].locator)
        self.assertNotIn(CATALOG, receipt["sha256"])
        self.assertEqual(self.cases()[BASE+"/T01"].status, "PASS")

    def test_local_execution_and_implementation_handoff_stay_valid_with_distribution_pending(self):
        gate = "DG-001"
        self.add_gate(BASE, gate, END, lane="distribution")
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["local_validation"]["status"], "PASS")
        self.assertEqual(self.row(BASE)["validation_status"], "BLOCKED")
        self.assertFalse(self.row(BASE)["derived_done"])
        self.assertEqual(self.row(REPAIR)["implementation_status"], "READY")
        self.assertEqual(self.cases()[f"{BASE}/{gate}"].status, "PENDING")

    def test_execution_evidence_does_not_self_hash_its_task_catalog(self):
        receipt = self.policy["validation_evidence"]["base-pass"]
        receipt["sha256"][CATALOG] = hashlib.sha256((self.root/CATALOG).read_bytes()).hexdigest()
        catalog = self.root / CATALOG
        catalog.write_text(catalog.read_text() + "Updated derived status and receipt metadata.\n")
        self.assertEqual(self.cases()[BASE+"/T01"].status, "PASS")

    def test_execution_evidence_rejects_a_separate_markdown_record(self):
        receipt = self.policy["validation_evidence"]["base-pass"]
        receipt["record"] = "docs/fixture-evidence.md"
        self.fails("execution evidence must point to its canonical owner task")

    def test_execution_evidence_requires_task_evidence_identifier(self):
        self.row(BASE)["implementation_and_validation_evidence"] = []
        self.fails("missing canonical task evidence identifier")

    def test_legacy_baseline_command_accepts_only_portable_scratch_root(self):
        slash = chr(47)
        original = "swift test --scratch-path " + slash + "tmp" + slash + "build-123/Domain"
        portable = 'swift test --scratch-path "${BYSTORE_TASK_TMP_ROOT%/}/build-123/Domain"'
        self.assertEqual(lifecycle.portable_evidence_text(original), portable)
        self.assertNotEqual(lifecycle.portable_evidence_text(original),
                            lifecycle.portable_evidence_text(portable.replace("build-123", "different")))
        obligation = lifecycle.definitions(self.entries)[BASE + "/T01"]
        legacy = {**obligation.__dict__, "acceptance": lifecycle.legacy_temp_evidence_text(obligation.acceptance)}
        self.assertTrue(lifecycle.scope_matches(lifecycle.canonical_digest(legacy), obligation))
        changed = {**legacy, "matrix": "different test matrix"}
        self.assertFalse(lifecycle.scope_matches(lifecycle.canonical_digest(changed), obligation))

    def test_portable_documentation_rejects_machine_local_paths(self):
        catalog = self.root / CATALOG
        slash = chr(47)
        catalog.write_text("Use " + slash + "Users" + slash + "example/build or " + slash + "tmp" + slash + "run for local output.\n")
        with self.assertRaisesRegex(roadmap.PlanError, "hardcoded local absolute path"):
            roadmap.validate_portable_documentation(self.root)
        catalog.write_text('Use "$BYSTORE_TASK_TMP_ROOT/run" and BYSTORE_SHELF_ROOT.\n')
        summary = self.root / "docs/ROADMAP.md"
        summary.parent.mkdir(parents=True, exist_ok=True)
        summary.write_text("Use " + slash + "tmp" + slash + "run for local output.\n")
        with self.assertRaisesRegex(roadmap.PlanError, "hardcoded local absolute path"):
            roadmap.validate_portable_documentation(self.root)
        summary.write_text('Use "$BYSTORE_TASK_TMP_ROOT/run" and BYSTORE_SHELF_ROOT.\n')
        roadmap.validate_portable_documentation(self.root)

    def test_external_task_evidence_hashes_use_configured_portable_root(self):
        evidence = self.row(BASE)["implementation_and_validation_evidence"][0]
        evidence["external_artifact_root_environment"] = "BYSTORE_EVIDENCE_ROOT"
        artifact_root = self.root / "external"
        artifact = artifact_root / "logs/run.log"
        artifact.parent.mkdir(parents=True)
        artifact.write_bytes(b"verified fixture log")
        evidence["external_artifacts"] = [{
            "id": "BASE-RUN-LOG", "path": "logs/run.log",
            "sha256": hashlib.sha256(artifact.read_bytes()).hexdigest(),
        }]
        verified, failures = roadmap.verify_external_task_artifacts(
            self.entries, environ={"BYSTORE_EVIDENCE_ROOT": str(artifact_root)})
        self.assertEqual(verified, 1)
        self.assertEqual(failures, {})
        with self.assertRaisesRegex(roadmap.PlanError, "Set BYSTORE_EVIDENCE_ROOT"):
            roadmap.verify_external_task_artifacts(self.entries, environ={})
        artifact.write_bytes(b"tampered fixture log")
        _, failures = roadmap.verify_external_task_artifacts(
            self.entries, environ={"BYSTORE_EVIDENCE_ROOT": str(artifact_root)})
        self.assertIn("digest drift", failures[BASE + "-T01"])
        results = lifecycle.evaluate(self.root, self.entries, self.original,
                                     lifecycle.definitions(self.entries), self.policy["validation_evidence"], failures)
        self.assertEqual(results[BASE + "/T01"].status, "STALE")
        self.assertEqual(results[REPAIR + "/T01"].status, "PENDING")

    def test_external_task_evidence_reports_every_mismatch_in_a_receipt(self):
        evidence = self.row(BASE)["implementation_and_validation_evidence"][0]
        evidence["external_artifact_root_environment"] = "BYSTORE_EVIDENCE_ROOT"
        artifact_root = self.root / "external"
        artifact_root.mkdir()
        artifacts = []
        for artifact_id, relative, content, expected in (
            ("first-log", "logs/first.log", b"changed first", "0" * 64),
            ("second-log", "logs/second.log", b"changed second", "1" * 64),
            ("third-log", "logs/third.log", b"verified third", hashlib.sha256(b"verified third").hexdigest()),
            ("missing-log", "logs/missing.log", None, "2" * 64),
        ):
            artifact = artifact_root / relative
            if content is not None:
                artifact.parent.mkdir(parents=True, exist_ok=True)
                artifact.write_bytes(content)
            artifacts.append({"id": artifact_id, "path": relative, "sha256": expected})
        evidence["external_artifacts"] = artifacts

        verified, failures = roadmap.verify_external_task_artifacts(
            self.entries, environ={"BYSTORE_EVIDENCE_ROOT": str(artifact_root)})

        self.assertEqual(verified, 1)
        diagnostic = failures[BASE + "-T01"]
        self.assertIn("first-log", diagnostic)
        self.assertIn("logs/first.log", diagnostic)
        self.assertIn("second-log", diagnostic)
        self.assertIn("logs/second.log", diagnostic)
        self.assertIn("missing-log", diagnostic)
        self.assertIn("logs/missing.log", diagnostic)
        self.assertNotIn("third-log", diagnostic)

    def test_shared_immutable_artifact_can_be_referenced_by_multiple_receipts(self):
        artifact = self.root / "external/shared/run.log"
        artifact.parent.mkdir(parents=True)
        artifact.write_bytes(b"shared immutable fixture")
        expected = hashlib.sha256(artifact.read_bytes()).hexdigest()
        for task in (BASE, REPAIR):
            evidence = self.row(task)["implementation_and_validation_evidence"][0]
            evidence["external_artifact_root_environment"] = "BYSTORE_EVIDENCE_ROOT"
            evidence["external_artifacts"] = [{
                "id": "SHARED-RUN-LOG", "path": "shared/run.log", "sha256": expected,
            }]

        verified, failures = roadmap.verify_external_task_artifacts(
            self.entries, environ={"BYSTORE_EVIDENCE_ROOT": str(artifact.parents[1])})

        self.assertEqual(verified, 2)
        self.assertEqual(failures, {})

    def test_conflicting_shared_path_reports_each_receipt(self):
        artifact = self.root / "external/shared/run.log"
        artifact.parent.mkdir(parents=True)
        artifact.write_bytes(b"shared immutable fixture")
        actual = hashlib.sha256(artifact.read_bytes()).hexdigest()
        for task, expected in ((BASE, actual), (REPAIR, "f" * 64)):
            evidence = self.row(task)["implementation_and_validation_evidence"][0]
            evidence["external_artifact_root_environment"] = "BYSTORE_EVIDENCE_ROOT"
            evidence["external_artifacts"] = [{
                "id": "SHARED-RUN-LOG", "path": "shared/run.log", "sha256": expected,
            }]

        verified, failures = roadmap.verify_external_task_artifacts(
            self.entries, environ={"BYSTORE_EVIDENCE_ROOT": str(artifact.parents[1])})

        self.assertEqual(verified, 1)
        self.assertEqual(set(failures), {REPAIR + "-T01"})
        self.assertIn("shared/run.log", failures[REPAIR + "-T01"])

    def cases(self):
        cases = lifecycle.definitions(self.entries)
        return lifecycle.evaluate(self.root, self.entries, self.original, cases, self.policy["validation_evidence"])

    def fails(self, reason):
        with self.assertRaisesRegex(roadmap.PlanError, reason):
            self.validate()

    def test_valid_plan_counts_and_exact_readiness(self):
        order, graph, pending, lanes, ancestors = self.validate()
        self.assertEqual(order, [BASE, REPAIR, END])
        self.assertEqual(ancestors, {BASE, REPAIR})
        self.assertEqual(graph[END]["implementation"], {REPAIR})
        self.assertEqual(pending[END]["implementation"], 1)
        self.assertEqual(lanes[REPAIR]["implementation"], "READY")
        self.assertEqual(lanes[END]["implementation"], "DRAFT")

    def test_positive_receipts_admit_exact_consumer(self):
        self.deliver(REPAIR)
        self.record_result(REPAIR, "T01", REPAIR, "repair-pass")
        refreshed = self.validate(refresh=True)
        self.assertEqual(refreshed[3][END]["implementation"], "READY")
        self.assertEqual(self.row(END)["implementation_status"], "READY")
        self.validate()

    def test_real_use_pending_does_not_block_independent_implementation(self):
        self.row(REPAIR)["conditions"].append({"id":"authorized-device", "owner":"M17", "stage":"real_use",
                                              "status":"PENDING", "requirement":"Authorized device cell",
                                              "obligation":{"owner":REPAIR,"lane":"real_use","environment":"authorization",
                                                            "acceptance":"Owner authorizes exact fixture", "files":[]}})
        self.validate(refresh=True)
        lanes = self.validate()[3][REPAIR]
        self.assertEqual(lanes["real_use"], "WAITING")
        self.assertEqual(lanes["implementation"], "READY")

    def test_duplicate_task_heading_and_json_keys_fail(self):
        row = '{ "task_id": "BST-PST-0005", "title": "Delivery" }'
        card = '<a id="bst-pst-0005"></a>\n#### BST-PST-0005 — Delivery\n```yaml\n' + row + "\n```\n"
        duplicate = card + card.split("\n", 1)[1]
        with self.assertRaisesRegex(roadmap.PlanError, "Duplicate task ID"):
            roadmap.read_cards({CATALOG:duplicate})
        with self.assertRaisesRegex(roadmap.PlanError, "Duplicate JSON field"):
            roadmap.decode('{"stage": "implementation", "stage": "distribution"}')

    def test_task_heading_without_canonical_record_fails(self):
        with self.assertRaisesRegex(roadmap.PlanError, "missing canonical JSON record"):
            roadmap.read_cards({CATALOG:'<a id="bst-pst-0005"></a>\n#### BST-PST-0005 — Delivery\n'})

    def test_missing_enrolled_id_fails_even_without_index(self):
        self.policy["admitted_tasks"]["BST-PST-0011"] = "tasks-fixture.md"
        self.fails("Enrolled task IDs mismatch")

    def test_missing_existing_id_fails(self):
        self.original["BST-APP-0001"] = self.original[BASE]
        self.fails("Missing baseline task IDs")

    def test_only_the_owner_approved_retirements_reserve_positions(self):
        decisions = {"ADR-034": "ACCEPTED", "ADR-011": "SUPERSEDED"}
        slots = {"BST-WGT-0008": 266, "BST-DEV-0027": 268, "BST-APP-0048": 275, "BST-WGT-0009": 276}
        record = {"decision": "ADR-034", "revision": roadmap.RETIREMENT_BASE, "positions": slots}
        policy = {"scope_retirement": record}
        self.assertEqual(roadmap.check_retirements(self.entries, policy, decisions), slots)
        for change in ({"positions": {**slots, END: 4}}, {"positions": {**slots, "BST-WGT-0008": 267}},
                       {"decision": "ADR-011"}, {"revision": "0" * 40}):
            with self.assertRaises(roadmap.PlanError):
                roadmap.check_retirements(self.entries, {"scope_retirement": {**record, **change}}, decisions)
        with self.assertRaises(roadmap.PlanError):
            roadmap.check_retirements({**self.entries, "BST-DEV-0027": self.entries[END]}, policy, decisions)
        for invalid in ({}, {**decisions, "ADR-011": "ACCEPTED"}):
            with self.assertRaises(roadmap.PlanError):
                roadmap.check_retirements(self.entries, policy, invalid)
        with self.assertRaises(roadmap.PlanError):
            roadmap.check_retirements(self.entries, {}, decisions)

    def test_canonical_positions_are_contiguous_and_unique(self):
        self.row(END)["schedule"]["position"] = 2
        self.fails("positions must be unique and contiguous")

    def test_missing_producer_and_missing_output_fail(self):
        edge = self.entries[END].requires["implementation"][0]
        edge["provider"] = "BST-APP-8888"
        self.fails("missing dependency task")
        edge["provider"] = REPAIR
        edge["output"] = "wrong-receipt"
        self.fails("required producer output is undeclared")

    def test_implementation_cycle_fails(self):
        self.input(REPAIR, END)
        self.fails("Cycle in implementation dependencies")

    def test_forward_dependency_fails(self):
        self.entries[END].requires["implementation"].clear()
        self.input(REPAIR, END)
        self.fails("forward implementation dependency")

    def test_wrong_stage_and_output_classification_fail(self):
        row = self.row(REPAIR)
        row["dependencies"]["mystery"] = []
        self.fails("invalid dependency stage classification")
        del row["dependencies"]["mystery"]
        outcome = {**deepcopy(row["delivery"][0]), "id":"runtime", "exclusive":"runtime",
                   "stage":"real_use"}
        row["delivery"].append(outcome)
        self.entries[END].requires["implementation"][0]["output"] = "runtime"
        self.fails("incompatible producer stage")

    def test_ready_cannot_use_undelivered_output(self):
        self.row(END)["implementation_status"] = "READY"
        self.fails("READY has undelivered named implementation prerequisites")

    def test_ready_cannot_ignore_exact_implementation_condition(self):
        self.row(REPAIR)["conditions"] = [{"id":"site-input", "stage":"implementation", "owner":"M17",
                                           "requirement":"Protected input", "status":"PENDING"}]
        self.fails("READY has undelivered named implementation prerequisites")

    def test_implemented_without_current_local_validation_fails(self):
        self.row(REPAIR)["implementation_status"] = "IMPLEMENTED"
        self.fails("implementation status and declared delivery disagree")

    def test_stale_receipt_artifact_recalculates_downstream_readiness(self):
        self.deliver(REPAIR)
        self.record_result(REPAIR, "T01", REPAIR, "repair-pass")
        self.validate(refresh=True)
        self.assertEqual(self.row(END)["implementation_status"], "READY")
        (self.root/"Sources/repair.swift").write_text("Changed file")
        self.validate(refresh=True)
        self.assertEqual(self.row(REPAIR)["validation_status"], "BLOCKED")
        self.assertEqual(self.row(END)["implementation_status"], "DRAFT")
        self.assertEqual(self.cases()[REPAIR+"/T01"].status, "STALE")

    def test_reusing_an_unrelated_receipt_fails(self):
        self.row(REPAIR)["delivery"][0]["status"] = "VERIFIED"
        self.row(REPAIR)["delivery"][0]["receipt"] = self.receipt("Sources/repair.swift", END+"/scoped-result")
        self.fails("receipt subject does not match")

    def test_pass_with_open_mandatory_gate_fails(self):
        self.deliver(REPAIR)
        self.validate(refresh=True)
        self.assertEqual(self.row(REPAIR)["validation_status"], "BLOCKED")
        self.row(REPAIR)["validation_status"] = "PASS"
        self.fails("stale validation_status")

    def test_invalid_done_and_false_pass_fail(self):
        self.row(END)["derived_done"] = True
        self.fails("stale derived_done")
        self.row(END)["validation_status"] = "PASS"
        self.fails("stale validation_status")

    def test_missing_implementation_owner_fails(self):
        self.row(REPAIR)["modules_involved"]["primary_owner"] = "unknown"
        self.fails("missing or invalid primary implementation owner")

    def test_duplicate_exclusive_output_fails(self):
        self.row(END)["delivery"][0]["exclusive"] = "repair"
        self.fails("duplicate exclusive output")

    def test_duplicate_creation_path_fails(self):
        self.row(END)["expected_files"]["create"] = ["Sources/repair.swift"]
        self.fails("exclusive creation")

    def test_missing_crosswalk_mapping_and_qualification_owner_fail(self):
        requirement = self.policy["requirements"].pop("FEAT-001")
        self.fails("Missing or unrecognized requirement mappings")
        self.policy["requirements"]["FEAT-001"] = requirement
        del requirement["integration"]
        self.fails("missing integration owner")
        requirement["integration"] = REPAIR
        del requirement["qualification"]
        self.fails("missing qualification owner")

    def test_broken_terminal_ancestry_fails(self):
        self.entries[END].requires["implementation"].clear()
        self.row(END)["implementation_status"] = "READY"
        self.fails("Final release acceptance is missing a named ancestor")

    def test_device_repair_ancestor_cannot_be_removed_from_policy(self):
        self.policy["terminal"]["required_named_ancestors"] = []
        self.entries[END].requires["implementation"].clear()
        self.input(END, BASE)
        self.row(END)["implementation_status"] = "READY"
        self.fails("including BST-DEV-0032")

    def test_committed_history_scope_mutation_fails(self):
        self.row(BASE)["acceptance_criteria"].append("Changed contract")
        self.fails("committed task scope changed")

    def test_committed_expected_file_relocation_cannot_rewrite_history(self):
        path = "Sources/base-relocated.swift"
        (self.root / path).write_text("replacement fixture file\n")
        self.row(BASE)["expected_files"] = {"create": [path], "modify": []}
        self.row(BASE)["delivery"][0]["files"] = [path]
        self.row(BASE)["delivery"][0]["receipt"] = self.receipt(path, BASE + "/scoped-result")
        self.fails(r"committed task scope changed \(expected_files\)")

    def test_committed_prefix_reordering_fails(self):
        self.row(BASE)["schedule"]["position"] = 2
        self.row(REPAIR)["schedule"]["position"] = 1
        self.fails("Committed historical prefix order changed")

    def test_stale_counts_missing_index_task_and_changed_graph_fail(self):
        order, graph, pending, lanes, ancestors = self.validate()
        views = roadmap.render(self.entries, self.policy, order, graph, pending, lanes, ancestors)
        for path, sections in views.items():
            doc = self.root/path
            doc.parent.mkdir(parents=True, exist_ok=True)
            doc.write_text("".join(f"<!-- BEGIN ROADMAP {name} -->\n<!-- END ROADMAP {name} -->\n"
                                   for name in sections))
        roadmap.check_views(self.root, views, write=True)
        roadmap.check_views(self.root, views)
        for file, find, replacement, section in (
            ("task-index.md", "**3 tasks**", "**4 tasks**", "COUNTS"),
            ("task-index.md", "1 tasks are READY", "9 tasks are READY", "COUNTS"),
            ("task-index.md", "[BST-DEV-0032]", "[missing]", "SEQUENCE"),
            ("dependency-graph.md", "<code>scoped-result</code>", "<code>unrelated</code>", "GRAPH"),
            ("execution.md", "| 001–001 |", "| 001–002 |", "BATCHES"),
        ):
            with self.subTest(file=file, section=section):
                doc = self.root/roadmap.ROADMAP/file
                original = doc.read_text()
                doc.write_text(original.replace(find,replacement,1))
                with self.assertRaisesRegex(roadmap.PlanError, f"stale {section}"):
                    roadmap.check_views(self.root, views)
                doc.write_text(original)


    def prepare_downstream(self):
        self.add_gate(BASE, "T15", REPAIR)
        self.add_gate(BASE, "T16", REPAIR)
        self.deliver(REPAIR)
        self.record_result(REPAIR, "T01", REPAIR, "repair-pass")
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_status"], "BLOCKED")

    def test_complete_downstream_receipts_close_an_earlier_issue(self):
        self.prepare_downstream()
        self.assertFalse(self.row(BASE)["derived_done"])
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_status"], "PASS")
        self.assertTrue(self.row(BASE)["derived_done"])
        self.assertEqual(self.row(BASE)["validation_gates"][-1]["status"], "PASS")
        self.validate()

    def test_partial_downstream_receipt_keeps_issue_blocked(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_status"], "BLOCKED")
        self.assertFalse(self.row(BASE)["derived_done"])
        self.assertTrue(self.row(REPAIR)["derived_done"])

    def test_incompatible_environment_and_case_scope_cannot_close(self):
        self.prepare_downstream()
        receipt = self.record_result(BASE, "T15", REPAIR, "integration-unsupported")
        receipt["environment"]["kind"] = "build"
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        self.assertEqual(self.cases()[BASE+"/T15"].status, "STALE")
        self.assertFalse(self.row(BASE)["derived_done"])
        receipt["environment"]["kind"] = "host"
        receipt["claims"][0]["scope"] = "0"*64
        self.validate(refresh=True)
        self.assertFalse(self.row(BASE)["derived_done"])

    def test_checkpoint_retains_mandatory_evidence_and_existing_task_scope(self):
        row = self.row(REPAIR)
        row["acceptance_criteria"].append("AC42: Observe the composed failure and recovery.")
        row["review_checkpoint"] = {"type": "integration", "criterion": "AC42", "gates": ["T01"]}
        self.validate(refresh=True)
        row["review_checkpoint"]["gates"] = ["G99"]
        self.fails("review checkpoint needs applicable mandatory validation")
        row["review_checkpoint"]["gates"] = ["T01"]
        row["review_checkpoint"]["criterion"] = "AC43"
        self.fails("review checkpoint needs a concrete acceptance criterion")

    def test_retired_shelf_metadata_cannot_return_to_active_execution(self):
        self.row(BASE)["issue_shelf"] = BASE
        self.fails("issue shelves are retired historical evidence")

    def test_authorized_toolchain_requires_new_exactly_bound_receipts(self):
        pins = {"xcode_build": "fixture-current"}
        script = self.root / "scripts/tools.py"
        script.parent.mkdir()
        script.write_text("PINNED_TOOLCHAIN = " + repr(pins) + "\n")
        digest = lifecycle.canonical_digest(pins)
        transition = {"authorization": "fixture approval", "pin_sha256": digest,
                      "first_generation": {BASE + "/T01": 2}}

        def evaluate():
            return lifecycle.evaluate(self.root, self.entries, self.original, lifecycle.definitions(self.entries),
                                      self.policy["validation_evidence"], toolchain_transition=transition)

        self.assertEqual(evaluate()[BASE + "/T01"].status, "STALE")
        receipt = self.record_result(BASE, "T01", BASE, "new-toolchain", generation=2)
        receipt["environment"]["toolchain_sha256"] = "0" * 64
        self.assertEqual(evaluate()[BASE + "/T01"].status, "STALE")
        receipt["environment"]["toolchain_sha256"] = digest
        self.assertEqual(evaluate()[BASE + "/T01"].status, "PASS")
        transition["pin_sha256"] = "0" * 64
        with self.assertRaisesRegex(roadmap.PlanError, "canonical pin"):
            evaluate()

    def test_incompatible_tested_artifact_revision_fails(self):
        receipt = self.policy["validation_evidence"]["base-pass"]
        receipt["revision"] = "0"*64
        self.fails("incompatible tested artifact revision")

    def test_regression_reopens_exact_scope_and_can_be_fixed(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        unrelated = deepcopy(self.row(REPAIR))
        self.record_result(BASE, "T15", REPAIR, "integration-regressed", result="FAIL", generation=2)
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_status"], "FAIL")
        self.assertFalse(self.row(BASE)["derived_done"])
        self.assertEqual(self.row(REPAIR), unrelated)
        self.record_result(BASE, "T15", REPAIR, "integration-fixed", generation=3)
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_status"], "PASS")
        self.assertTrue(self.row(BASE)["derived_done"])
        self.assertEqual(self.row(REPAIR), unrelated)

    def test_explicit_dependency_invalidates_and_needs_retest(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "dependent-pass", requires={BASE+"/T15":"integration-pass"})
        self.validate(refresh=True)
        self.assertTrue(self.row(BASE)["derived_done"])
        self.record_result(BASE, "T15", REPAIR, "changed-basis", generation=2)
        self.validate(refresh=True)
        self.assertEqual(self.cases()[BASE+"/T16"].status, "STALE")
        self.assertFalse(self.row(BASE)["derived_done"])
        self.record_result(BASE, "T16", REPAIR, "dependent-retested", generation=2, requires={BASE+"/T15":"changed-basis"})
        self.validate(refresh=True)
        self.assertTrue(self.row(BASE)["derived_done"])

    def test_inapplicable_is_visible_and_does_not_block_done(self):
        self.add_gate(BASE, "G01", BASE, lane="real_use", applicable=False)
        self.validate(refresh=True)
        self.assertEqual(self.row(BASE)["validation_gates"][-1]["status"], "N/A")
        self.assertTrue(self.row(BASE)["derived_done"])

    def test_terminal_requires_all_earlier_mandatory_issues(self):
        self.prepare_downstream()
        self.deliver(END)
        self.record_result(END, "T01", END, "terminal-check-pass")
        self.validate(refresh=True)
        self.assertEqual(self.row(END)["validation_status"], "BLOCKED")
        self.assertFalse(self.row(END)["derived_done"])
        self.row(END)["validation_status"] = "PASS"
        self.fails("Final release acceptance has unresolved mandatory predecessors")
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        self.assertTrue(self.row(END)["derived_done"])

    def test_missing_qualification_owner_fails(self):
        self.add_gate(BASE, "T15", "BST-DEV-9988")
        self.fails("missing qualification owner")

    def test_unverified_owner_cannot_use_some_other_cases_receipt(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", BASE, "wrong-owner")
        self.fails("incompatible qualification owner")

    def test_recalculation_is_idempotent(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        computed = {k:deepcopy(c.row) for k,c in self.entries.items()}
        self.validate(refresh=True)
        self.assertEqual({k:c.row for k,c in self.entries.items()}, computed)
        self.validate()


    def test_scope_drift_leaves_unrelated_evidence_current(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        self.record_result(BASE, "T16", REPAIR, "separate-case-pass")
        self.validate(refresh=True)
        self.row(BASE)["validation_gates"][-1]["artifact_matrix_revision"] = "New approved runtime profile"
        self.validate(refresh=True)
        self.assertEqual(self.cases()[BASE+"/T16"].status, "STALE")
        self.assertEqual(self.cases()[BASE+"/T15"].status, "PASS")
        self.assertTrue(self.row(REPAIR)["derived_done"])
        self.assertFalse(self.row(BASE)["derived_done"])

    def test_split_acceptance_cannot_disappear(self):
        self.row(REPAIR)["scope_transfer"] = {"destinations":[END]}
        self.fails("lacks its original criterion mapping")

    def test_regression_blocks_only_the_qualified_output_which_uses_it(self):
        self.prepare_downstream()
        self.record_result(BASE, "T15", REPAIR, "integration-pass")
        path = "Sources/repair.swift"
        self.row(REPAIR)["delivery"].append({
            "id":"qualified-result", "exclusive":"verified-scope", "stage":"qualification",
            "files":[path], "description":"Exact qualified fixture result", "status":"VERIFIED",
            "receipt":self.receipt(path, REPAIR+"/qualified-result", kind="integration"),
            "validation_dependencies":[BASE+"/T15"],
        })
        self.input(END, REPAIR, stage="qualification", output="qualified-result")
        self.assertEqual(self.validate(refresh=True)[2][END]["qualification"], 0)
        self.record_result(BASE, "T15", REPAIR, "integration-regressed", result="FAIL", generation=2)
        _, _, missing, lanes, _ = self.validate(refresh=True)
        self.assertEqual(missing[END]["qualification"], 1)
        self.assertEqual(lanes[END]["implementation"], "READY")
        self.assertEqual(lanes[END]["qualification"], "WAITING")


    def test_one_executed_receipt_can_cover_multiple_exact_cases(self):
        self.prepare_downstream()
        first = self.record_result(BASE, "T15", REPAIR, "qualified-together")
        second = self.record_result(BASE, "T16", REPAIR, "temporary-claim")
        first["claims"].extend(second["claims"])
        del self.policy["validation_evidence"]["temporary-claim"]
        self.validate(refresh=True)
        self.assertTrue(self.row(BASE)["derived_done"])
        self.assertEqual(self.cases()[BASE+"/T15"].receipt, "qualified-together")
        self.assertEqual(self.cases()[BASE+"/T16"].receipt, "qualified-together")


class TargetReleasePolicyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "docs").mkdir()
        (self.root / "docs/DECISIONS.md").write_text('<a id="bst-val-0050-release-policy"></a>\n')
        (self.root / "LICENSE").write_text("Controlled license fixture")
        (self.root / "THIRD_PARTY_NOTICES.md").write_text("Controlled notices fixture")
        self.project = self.root / "ByStore.xcodeproj/project.pbxproj"
        self.project.parent.mkdir()
        self.project.write_text(
            "/* Begin PBXNativeTarget section */\n"
            "  name = ByStore;\n"
            '  name = "ByStoreBackupHelper";\n'
            "  name = ByStoreWidgets;\n"
            "  name = ByStoreIntegrationTests;\n"
            '  name = "ByStoreAccessibilityUITests";\n'
            "  A01400000000000000000015 = {\n"
            "    isa = PBXNativeTarget;\n"
            "    name = ByStoreDeviceAcceptanceTests;\n"
            '    productType = "com.apple.product-type.bundle.unit-test";\n'
            "  };\n"
            "/* End PBXNativeTarget section */\n"
        )
        self.profile = {
            "approval": {
                "role": "Project owner",
                "scope": "byStore-owned code within owner's licensing authority",
                "record": "docs/DECISIONS.md#bst-val-0050-release-policy",
            },
            "first_party_license": "AGPL-3.0-only",
            "preferred_binary_channel": "GitHub Releases",
            "price": "free of charge",
            "publication_authorized": False,
            "target_roles": {
                "ByStore": "qualified-ipa",
                "ByStoreWidgets": "embedded-signed-extension",
                "ByStoreBackupHelper": "separately-qualified-helper",
                "Support source and recipes": "matching-source-and-build-inputs",
                "ByStoreIntegrationTests": "test-only",
                "ByStoreAccessibilityUITests": "test-only",
                "ByStoreDeviceAcceptanceTests": "test-only",
            },
            "source_delivery": {
                "access": "public matching source with every covered release",
                "notices": "retain applicable license, copyright and modification notices",
                "install_and_relink": "provide materials where required by exact target and channel",
                "external_hosting": "first-party release assets only; third-party bytes need separate rights",
            },
            "qualification_owners": {
                "channel": "BST-VAL-0007", "pre-sign-closure": "BST-VAL-0010",
                "signed-candidate": "BST-VAL-0052", "artifact-inspection": "BST-VAL-0041",
                "signed-install": "BST-VAL-0042",
            },
        }

    def check(self):
        roadmap.check_target_release_policy(self.root, {
            "implementation_status": "IMPLEMENTED", "target_release_policy": self.profile,
        })

    def test_root_license_paths_are_valid_but_empty_and_traversal_paths_are_rejected(self):
        self.assertTrue(roadmap.relative_path("LICENSE"))
        self.assertTrue(roadmap.receipt_path(self.root, "THIRD_PARTY_NOTICES.md"))
        for bad in ("", ".", "../LICENSE", "/LICENSE"):
            with self.subTest(bad=bad):
                self.assertFalse(roadmap.relative_path(bad))

    def test_written_profile_passes_without_signed_release(self):
        self.check()

    def test_missing_owner_approval_is_rejected(self):
        self.profile.pop("approval")
        with self.assertRaisesRegex(roadmap.PlanError, "written project-owner approval"):
            self.check()

    def test_missing_owner_decision_anchor_is_rejected(self):
        (self.root / "docs/DECISIONS.md").write_text("Unrelated historical profile")
        with self.assertRaisesRegex(roadmap.PlanError, "written project-owner approval"):
            self.check()

    def test_retired_platform_cannot_claim_a_delivery_role(self):
        self.profile["target_roles"]["tvOS and Top Shelf"] = "planned-platform-no-current-product"
        with self.assertRaisesRegex(roadmap.PlanError, "unmatched target"):
            self.check()

    def test_unmatched_policy_target_is_rejected(self):
        self.profile["target_roles"]["ThirdPartyHelper"] = self.profile["target_roles"].pop("ByStoreBackupHelper")
        with self.assertRaisesRegex(roadmap.PlanError, "unmatched target"):
            self.check()

    def test_new_xcode_target_requires_matching_policy(self):
        self.project.write_text(self.project.read_text().replace(
            "/* End PBXNativeTarget section */",
            '  name = "UnreviewedTarget";\n/* End PBXNativeTarget section */',
        ))
        with self.assertRaisesRegex(roadmap.PlanError, "current Xcode targets differ"):
            self.check()

    def test_device_acceptance_target_cannot_be_a_shipped_app(self):
        self.project.write_text(self.project.read_text().replace(
            '"com.apple.product-type.bundle.unit-test"', '"com.apple.product-type.application"'))
        with self.assertRaisesRegex(roadmap.PlanError, "must remain a unit-test bundle"):
            self.check()

    def test_matching_source_commitment_is_required(self):
        self.profile["source_delivery"].pop("install_and_relink")
        with self.assertRaisesRegex(roadmap.PlanError, "missing source, notice"):
            self.check()

    def test_planning_approval_is_not_publication_authority(self):
        self.profile["publication_authorized"] = True
        with self.assertRaisesRegex(roadmap.PlanError, "claims publication authority"):
            self.check()


class HistoricalFileReconciliationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = "Configuration/Targets/ByStoreInfo.plist"
        self.destination = "Apps/ByStore/Configuration/Info.plist"
        self.old_bytes = b"historical application plist\n"
        self.current_bytes = b"current application plist with approved role metadata\n"
        destination = self.root / self.destination
        destination.parent.mkdir(parents=True)
        destination.write_bytes(self.current_bytes)
        evidence_record = self.root / CATALOG
        evidence_record.parent.mkdir(parents=True, exist_ok=True)
        evidence_record.write_text("Canonical fixture task records\n")
        self.old_digest = hashlib.sha256(self.old_bytes).hexdigest()
        self.current_digest = hashlib.sha256(self.current_bytes).hexdigest()
        self.commit = "a" * 40
        self.historical_output = {
            "id": "operation-journal-cas-and-receipts",
            "stage": "implementation",
            "description": "The original journal delivery includes the app writer role plist.",
            "files": [self.source],
            "exclusive": "bst-pst-0004-delivery",
            "status": "VERIFIED",
            "receipt": {"type": "historical", "commit": self.commit,
                        "record": f"{CATALOG}#bst-pst-0004"},
        }
        historical_row = {
            "task_id": "BST-PST-0004",
            "title": "Persist deduplication, locks and write-ahead effect receipts",
            "schedule": {"position": 41, "historical": True},
            "objective": "Persist the operation journal and app writer boundary.",
            "acceptance_criteria": ["Keep the app writer marker explicit and fail closed."],
            "expected_files": {"create": [self.source], "modify": []},
            "delivery": [self.historical_output],
            "validation_gates": [self.gate("LOCAL-SCOPED", "BST-PST-0004", "host")],
            "scheduling_dependencies": {
                "implementation": [], "qualification": [], "real_use": [], "distribution": []
            },
            "conditions": [],
        }
        self.historical_card = roadmap.Card(CATALOG, historical_row, 1)
        current_receipt = {
            "type": "inspection",
            "subject": "BST-APP-0038/unsigned-variant-and-original-resource-inputs",
            "result": "PASS",
            "scope": "Current product-owned Info.plist and target identity fixture",
            "observation": "Destination content is current and owned by the APP-0038 output.",
            "method": "Inspect target plist and verify its current source digest",
            "record": f"{CATALOG}#bst-app-0038",
            "sha256": {self.destination: self.current_digest},
        }
        self.current_output = {
            "id": "unsigned-variant-and-original-resource-inputs",
            "stage": "implementation",
            "description": "The current app target owns its product-local plist.",
            "files": [self.destination],
            "exclusive": "bst-app-0038-delivery",
            "status": "VERIFIED",
            "receipt": current_receipt,
        }
        current_row = {
            "task_id": "BST-APP-0038",
            "title": "Deliver first-party resources and unsigned product variant inputs",
            "schedule": {"position": 77, "historical": False},
            "objective": "Deliver app-owned product configuration and resources.",
            "acceptance_criteria": ["Bind product-specific files to the correct target."],
            "expected_files": {"create": [self.destination], "modify": []},
            "delivery": [self.current_output],
            "validation_gates": [self.gate("T16", "BST-APP-0038", "build")],
            "dependencies": {
                "implementation": [], "qualification": [], "real_use": [], "distribution": []
            },
            "conditions": [],
        }
        self.current_card = roadmap.Card(CATALOG, current_row, 2)
        self.cards = {
            self.historical_card.id: self.historical_card,
            self.current_card.id: self.current_card,
        }
        self.p4_receipt_id = "p4-current-plist-revalidation"
        self.app38_receipt_id = "app38-current-plist-validation"
        self.policy = {
            "validation_evidence": {
                self.p4_receipt_id: {
                    "owner": "BST-PST-0004", "result": "PASS",
                    "claims": [{"obligation": "BST-PST-0004/LOCAL-SCOPED"}],
                    "sha256": {self.destination: self.current_digest},
                },
                self.app38_receipt_id: {
                    "owner": "BST-APP-0038", "result": "PASS",
                    "claims": [{"obligation": "BST-APP-0038/T16"}],
                    "sha256": {self.destination: self.current_digest},
                },
            },
            "historical_file_reconciliations": [self.mapping()],
        }
        self.results = {
            "BST-PST-0004/LOCAL-SCOPED": lifecycle.Result("PASS", self.p4_receipt_id),
            "BST-APP-0038/T16": lifecycle.Result("PASS", self.app38_receipt_id),
        }
        self.outputs = {
            "BST-PST-0004": {self.historical_output["id"]: {
                **self.historical_output, "status": "PENDING",
                "stale": "BST-PST-0004/operation-journal-cas-and-receipts: historic delivery file missing from checkout",
            }},
            "BST-APP-0038": {self.current_output["id"]: dict(self.current_output)},
        }

    def gate(self, identifier, owner, environment):
        return {
            "id": identifier,
            "applicable": True,
            "mandatory": True,
            "artifact_matrix_revision": "bounded current-source relocation fixture",
            "obligation": {
                "owner": owner,
                "lane": "local_validation",
                "environment": environment,
                "acceptance": "Bind the exact current app plist and target responsibility.",
                "files": [self.destination],
            },
        }

    def mapping(self):
        card = getattr(self, "historical_card", None)
        delivery_identity = (roadmap.historical_delivery_identity(card, self.historical_output)
                             if card else "")
        return {
            "id": "p4-app38-infoplist-relocation",
            "historical_task": "BST-PST-0004",
            "historical_output": "operation-journal-cas-and-receipts",
            "historical_commit": self.commit,
            "historical_path": self.source,
            "historical_sha256": self.old_digest,
            "historical_delivery_identity_sha256": delivery_identity,
            "current_task": "BST-APP-0038",
            "current_output": "unsigned-variant-and-original-resource-inputs",
            "current_path": self.destination,
            "current_sha256": self.current_digest,
            "validation_receipts": [
                {"obligation": "BST-PST-0004/LOCAL-SCOPED", "receipt": self.p4_receipt_id},
                {"obligation": "BST-APP-0038/T16", "receipt": self.app38_receipt_id},
            ],
        }

    def test_exact_current_named_output_reconciles_without_rewriting_history(self):
        original_receipt = deepcopy(self.historical_output["receipt"])
        original_files = list(self.historical_output["files"])
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, self.cards, self.outputs, self.policy, self.results
            )
        effective = self.outputs["BST-PST-0004"][self.historical_output["id"]]
        self.assertEqual(effective["status"], "VERIFIED")
        self.assertEqual(effective["current_file_reconciliations"], ["p4-app38-infoplist-relocation"])
        self.assertEqual(self.historical_output["receipt"], original_receipt)
        self.assertEqual(self.historical_output["files"], original_files)
        self.assertFalse((self.root / self.source).exists())

    def test_legitimate_receipt_replacement_preserves_unchanged_reconciliation(self):
        mapping = self.policy["historical_file_reconciliations"][0]
        prior_ids = ("p4-reconciliation-original", "app38-reconciliation-original")
        current_ids = ("p4-reconciliation-replacement", "app38-reconciliation-replacement")
        obligations = ("BST-PST-0004/LOCAL-SCOPED", "BST-APP-0038/T16")
        owners = ("BST-PST-0004", "BST-APP-0038")
        mapping["validation_receipts"] = [
            {"obligation": obligation, "receipt": receipt_id}
            for obligation, receipt_id in zip(obligations, prior_ids)
        ]
        receipt_bindings = [*zip(obligations, owners, prior_ids), *zip(obligations, owners, current_ids)]
        for obligation, owner, receipt_id in receipt_bindings:
            self.policy["validation_evidence"][receipt_id] = {
                "owner": owner,
                "result": "PASS",
                "claims": [{"obligation": obligation}],
                "sha256": {self.destination: self.current_digest},
            }
        self.results = {
            obligation: lifecycle.Result("PASS", receipt_id)
            for obligation, receipt_id in zip(obligations, current_ids)
        }

        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, self.cards, self.outputs, self.policy, self.results
            )

        effective = self.outputs["BST-PST-0004"][self.historical_output["id"]]
        self.assertEqual(effective["status"], "VERIFIED")
        self.assertEqual(effective["current_file_reconciliations"], ["p4-app38-infoplist-relocation"])
        self.assertEqual(mapping["current_sha256"], self.current_digest)
        self.assertFalse((self.root / self.source).exists())

    def test_missing_current_file_keeps_historical_output_unavailable(self):
        (self.root / self.destination).unlink()
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, self.cards, self.outputs, self.policy, self.results
            )
        effective = self.outputs["BST-PST-0004"][self.historical_output["id"]]
        self.assertEqual(effective["status"], "PENDING")
        self.assertIn("digest drift", effective["stale"])

    def test_stale_current_source_validation_keeps_output_unavailable(self):
        self.results["BST-PST-0004/LOCAL-SCOPED"] = lifecycle.Result("STALE", self.p4_receipt_id)
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, self.cards, self.outputs, self.policy, self.results
            )
        self.assertEqual(self.outputs["BST-PST-0004"][self.historical_output["id"]]["status"], "PENDING")

    def test_current_digest_mismatch_keeps_output_unavailable(self):
        self.policy["historical_file_reconciliations"][0]["current_sha256"] = "0" * 64
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, self.cards, self.outputs, self.policy, self.results
            )
        self.assertEqual(self.outputs["BST-PST-0004"][self.historical_output["id"]]["status"], "PENDING")

    def test_unrelated_destination_is_not_an_authorized_owner_output(self):
        self.policy["historical_file_reconciliations"][0]["current_output"] = "unrelated-output"
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            with self.assertRaisesRegex(roadmap.PlanError, "missing or ambiguous named output"):
                roadmap.reconcile_historical_file_deliveries(
                    self.root, self.cards, self.outputs, self.policy, self.results
                )
        self.assertEqual(self.outputs["BST-PST-0004"][self.historical_output["id"]]["status"], "PENDING")

    def test_ambiguous_mapping_is_rejected(self):
        self.policy["historical_file_reconciliations"].append(deepcopy(
            self.policy["historical_file_reconciliations"][0]
        ))
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            with self.assertRaisesRegex(roadmap.PlanError, "duplicate or invalid ID"):
                roadmap.reconcile_historical_file_deliveries(
                    self.root, self.cards, self.outputs, self.policy, self.results
                )

    def test_two_current_destinations_for_one_source_are_rejected(self):
        duplicate = deepcopy(self.policy["historical_file_reconciliations"][0])
        duplicate["id"] = "p4-app38-infoplist-relocation-second"
        self.policy["historical_file_reconciliations"].append(duplicate)
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            with self.assertRaisesRegex(roadmap.PlanError, "ambiguous historical source or current destination"):
                roadmap.reconcile_historical_file_deliveries(
                    self.root, self.cards, self.outputs, self.policy, self.results
                )

    def test_historical_delivery_identity_mismatch_is_rejected(self):
        self.policy["historical_file_reconciliations"][0]["historical_delivery_identity_sha256"] = "0" * 64
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            with self.assertRaisesRegex(roadmap.PlanError, "historical delivery identity digest differs"):
                roadmap.reconcile_historical_file_deliveries(
                    self.root, self.cards, self.outputs, self.policy, self.results
                )

    def test_existing_historical_path_is_not_accepted_as_a_relocation_alias(self):
        source = self.root / self.source
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes(self.old_bytes)
        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            with self.assertRaisesRegex(roadmap.PlanError, "cannot create an alias"):
                roadmap.reconcile_historical_file_deliveries(
                    self.root, self.cards, self.outputs, self.policy, self.results
                )

    def test_verified_relocation_reduces_only_its_dependency_edge(self):
        pending_output = {
            "id": "scoped-app-0031", "stage": "implementation",
            "description": "A deliberately unavailable independent fixture output.",
            "files": ["Sources/Unavailable.swift"], "exclusive": "fixture-app31",
            "status": "PENDING", "receipt": None,
        }
        app31 = roadmap.Card(CATALOG, {
            "task_id": "BST-APP-0031", "title": "Fixture app output provider",
            "schedule": {"position": 76, "historical": False},
            "delivery": [pending_output], "expected_files": {"create": ["Sources/Unavailable.swift"], "modify": []},
            "validation_gates": [], "conditions": [],
            "dependencies": {"implementation": [], "qualification": [], "real_use": [], "distribution": []},
        }, 3)
        consumer = roadmap.Card(CATALOG, {
            "task_id": "BST-APP-0006", "title": "Fixture consumer",
            "schedule": {"position": 78, "historical": False},
            "delivery": [], "expected_files": {"create": [], "modify": []},
            "validation_gates": [], "conditions": [],
            "dependencies": {"implementation": [
                {"provider": "BST-PST-0004", "output": "operation-journal-cas-and-receipts",
                 "required_output": "Original journal writer and role contract."},
                {"provider": "BST-APP-0031", "output": "scoped-app-0031",
                 "required_output": "Scoped app composition seam."},
            ], "qualification": [], "real_use": [], "distribution": []},
        }, 4)
        cards = {**self.cards, app31.id: app31, consumer.id: consumer}
        outputs = {**self.outputs, app31.id: {pending_output["id"]: dict(pending_output)}}
        _, before = roadmap.check_inputs(cards, outputs)
        self.assertEqual(before[consumer.id]["implementation"], 2)

        with patch.object(roadmap, "git_blob_bytes", return_value=self.old_bytes):
            roadmap.reconcile_historical_file_deliveries(
                self.root, cards, outputs, self.policy, self.results
            )
        _, after = roadmap.check_inputs(cards, outputs)
        self.assertEqual(after[consumer.id]["implementation"], 1)
        self.assertEqual(outputs["BST-PST-0004"][self.historical_output["id"]]["status"], "VERIFIED")
        self.assertEqual(outputs["BST-APP-0031"][pending_output["id"]]["status"], "PENDING")


class InfoPlistRelocationContractTests(unittest.TestCase):
    def test_current_product_plist_preserves_historical_writer_contract(self):
        root = roadmap.ROOT
        cards = roadmap.read_cards({
            str(path.relative_to(root)): path.read_text()
            for path in (root / "docs/roadmap").glob("tasks-*.md")
        })
        policy = roadmap.decode((root / roadmap.GOVERNANCE).read_text())
        mappings = policy.get("historical_file_reconciliations", [])
        mapping = next(item for item in mappings if item["id"] == "p4-app38-infoplist-relocation")
        self.assertEqual(mapping["historical_task"], "BST-PST-0004")
        self.assertEqual(mapping["historical_path"], "Configuration/Targets/ByStoreInfo.plist")
        self.assertEqual(mapping["current_task"], "BST-APP-0038")
        self.assertEqual(mapping["current_path"], "Apps/ByStore/Configuration/Info.plist")
        historical = cards[mapping["historical_task"]]
        output = next(o for o in historical.row["delivery"] if o["id"] == mapping["historical_output"])
        old_bytes = roadmap.git_blob_bytes(root, mapping["historical_commit"], mapping["historical_path"])
        new_bytes = (root / mapping["current_path"]).read_bytes()
        self.assertEqual(hashlib.sha256(old_bytes).hexdigest(), mapping["historical_sha256"])
        self.assertEqual(hashlib.sha256(new_bytes).hexdigest(), mapping["current_sha256"])
        self.assertEqual(mapping["historical_delivery_identity_sha256"],
                         roadmap.historical_delivery_identity(historical, output))
        old, new = plistlib.loads(old_bytes), plistlib.loads(new_bytes)
        self.assertEqual(set(old) - set(new), set())
        self.assertEqual({key: new[key] for key in old}, old)
        self.assertEqual(set(new) - set(old), {"ByStoreBuildVariant", "ByStoreProductRole", "CFBundleURLTypes"})
        self.assertEqual(new["CFBundleURLTypes"], [{
            "CFBundleTypeRole": "Viewer",
            "CFBundleURLName": "$(PRODUCT_BUNDLE_IDENTIFIER).install",
            "CFBundleURLSchemes": ["bystore"],
        }])
        self.assertIs(new["ByStorePrivateStoreWriter"], True)
        config = (root / "Configuration/Targets/ByStore.xcconfig").read_text()
        self.assertIn("INFOPLIST_FILE = $(SRCROOT)/Apps/ByStore/Configuration/Info.plist", config)
        self.assertFalse((root / mapping["historical_path"]).exists())


if __name__ == "__main__":
    unittest.main()
