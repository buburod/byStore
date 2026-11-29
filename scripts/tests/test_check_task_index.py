"""Exercise the canonical validator against controlled positive and negative plans."""

from copy import deepcopy
import hashlib
from pathlib import Path
import sys
import tempfile
import unittest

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
                "tvOS and Top Shelf": "planned-platform-no-current-product",
                "Support source and recipes": "matching-source-and-build-inputs",
                "ByStoreIntegrationTests": "test-only",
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

    def test_matching_source_commitment_is_required(self):
        self.profile["source_delivery"].pop("install_and_relink")
        with self.assertRaisesRegex(roadmap.PlanError, "missing source, notice"):
            self.check()

    def test_planning_approval_is_not_publication_authority(self):
        self.profile["publication_authorized"] = True
        with self.assertRaisesRegex(roadmap.PlanError, "claims publication authority"):
            self.check()


if __name__ == "__main__":
    unittest.main()
