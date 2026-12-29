#!/usr/bin/env python3
"""Validate canonical task records and render their synchronized planning views."""

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys

import roadmap_lifecycle as lifecycle
import evidence_integrity
from roadmap_lifecycle import PlanError, require

ROOT = Path(__file__).resolve().parent.parent
ROADMAP = "docs/roadmap"
GOVERNANCE = f"{ROADMAP}/plan-governance.json"
# This is the protected historical baseline, not a hardcoded count of current records.
BASELINE = "b324a7788c0d66e7619bac79f2edbca66e9dd347"
HISTORICAL_THROUGH = "BST-PST-0005"

TASK_ID = re.compile(r"BST-[A-Z]+-[0-9]{4}")
TASK_HEADING = re.compile(r"^#### (" + TASK_ID.pattern + r") — ([^\n]+)$", re.M)
TASK_BLOCK = re.compile(r"^```yaml[ \t]*\n(\{.*?\})[ \t\n]*^```[ \t]*$", re.M | re.S)
TASK_LINK = re.compile(r"\[(" + TASK_ID.pattern + r")\]\(([^)]+)\)")
MODULE = re.compile(r"M(?:0[1-9]|1[0-8])")
OUTPUT_ID = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
SHA = re.compile(r"[0-9a-f]{40}")
SHA256 = re.compile(r"[0-9a-f]{64}")
ROOT_ENV = re.compile(r"BYSTORE_[A-Z0-9_]+")
STAGES = ("implementation", "qualification", "real_use", "distribution")
COMPATIBLE_OUTPUT = {
    "implementation": {"implementation"},
    "qualification": {"implementation", "qualification", "real_use"},
    "real_use": {"implementation", "qualification", "real_use"},
    "distribution": set(STAGES),
}
IMPLEMENTATION = ("DRAFT", "READY", "IN_PROGRESS", "IMPLEMENTED", "BLOCKED")
VALIDATION = ("NOT_RUN", "IN_PROGRESS", "PASS", "FAIL", "BLOCKED")
ROLES = ("implementation", "integration", "qualification")
GROUP_FILES = {
    "feature-setting": "crosswalks-features-settings.md",
    "workflow-contract": "crosswalks-workflows-contracts-decisions.md",
    "dependency": "crosswalks-dependencies.md",
}
ARCH_ANCHOR = re.compile(
    r'<a id="(feat-[0-9]+|set-[0-9]+|wf-[0-9]+|ent-[0-9]+|con-m[0-9]+|'
    r'dg-[0-9]+|dep-[0-9]+|[tgqp][0-9]{2}|prod-[a-z0-9-]+)"'
)
LOCAL_ABSOLUTE_PATH = re.compile(
    r"(?<![A-Za-z0-9:])/(?:Users/[^/\s`\"<>]+|home/[^/\s`\"<>]+|"
    r"var/folders(?:/|$)|tmp(?:/|$)|private/tmp(?:/|$)|Applications/Xcode\.app(?:/|$))"
)


class EvidenceDrift(PlanError):
    """A declared delivery no longer matches its recorded artifacts."""

def nonempty(value):
    return isinstance(value, (str, list, dict)) and bool(value)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"Duplicate JSON field {key}")
        result[key] = value
    return result


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique_object)


def validate_portable_documentation(root):
    """Reject workstation-specific roots in canonical planning and validation inputs."""
    roadmap = root / ROADMAP
    candidates = [p for p in roadmap.rglob("*") if p.is_file() and p.suffix in {".md", ".json"}]
    candidates.extend(p for p in (root / "docs/ROADMAP.md", root / "docs/STRUCTURE.md") if p.is_file())
    scripts = root / "scripts"
    if scripts.is_dir():
        candidates.extend(p for p in scripts.rglob("*.py") if p.is_file())
    for path in candidates:
        require(not LOCAL_ABSOLUTE_PATH.search(path.read_text()),
                f"{path.relative_to(root)}: hardcoded local absolute path; use a repository-relative path, stable artifact ID, or configured root")


def validate_task_evidence_metadata(cards):
    """Validate stable evidence identifiers and portable external artifact locators."""
    evidence_ids = set()
    for key, card in cards.items():
        records = card.row.get("implementation_and_validation_evidence", [])
        require(isinstance(records, list), f"{key}: task evidence must be a list")
        transition_records = card.row.get("toolchain_transition_evidence", [])
        require(isinstance(transition_records, list) and (not transition_records or key == "BST-CFG-0023"),
                f"{key}: invalid toolchain transition evidence")
        for record in [*records, *transition_records]:
            require(isinstance(record, dict), f"{key}: invalid task evidence record")
            evidence_id = record.get("evidence_id")
            require(isinstance(evidence_id, str) and re.fullmatch(r"[A-Z0-9]+(?:-[A-Z0-9]+)*", evidence_id),
                    f"{key}: invalid stable task evidence identifier")
            require(evidence_id not in evidence_ids, f"Duplicate task evidence identifier {evidence_id}")
            evidence_ids.add(evidence_id)
            artifacts = record.get("external_artifacts", [])
            require(isinstance(artifacts, list), f"{key}/{evidence_id}: external artifacts must be a list")
            if artifacts:
                require(isinstance(record.get("external_artifact_root_environment"), str)
                        and ROOT_ENV.fullmatch(record["external_artifact_root_environment"]),
                        f"{key}/{evidence_id}: external artifacts require a configured BYSTORE root")
            artifact_ids, paths = set(), set()
            for artifact in artifacts:
                require(isinstance(artifact, dict), f"{key}/{evidence_id}: invalid external artifact")
                artifact_id, path, digest = artifact.get("id"), artifact.get("path"), artifact.get("sha256")
                require(isinstance(artifact_id, str) and artifact_id.strip() and artifact_id not in artifact_ids,
                        f"{key}/{evidence_id}: missing or duplicate external artifact ID")
                require(relative_path(path) and path not in paths and SHA256.fullmatch(digest or ""),
                        f"{key}/{evidence_id}: invalid or nonportable external artifact metadata")
                artifact_ids.add(artifact_id)
                paths.add(path)


def verify_external_task_artifacts(cards, explicit_root=None, environ=None, policy=None, *, return_report=False):
    """Check external task artifact hashes and return failures by stable evidence ID."""
    try:
        report = evidence_integrity.audit_external_evidence(
            cards, policy or {}, explicit_root, environ)
    except evidence_integrity.IntegrityError as error:
        raise PlanError(str(error)) from error
    failures = dict(report.failures_by_evidence)
    if return_report:
        return report.digest_verified, failures, report
    return report.digest_verified, failures


@dataclass(frozen=True)
class Card:
    path: str
    row: dict
    line: int

    @property
    def id(self):
        return self.row["task_id"]

    @property
    def schedule(self):
        return self.row["schedule"]

    @property
    def owner(self):
        return self.row["modules_involved"]["primary_owner"]

    @property
    def requires(self):
        if self.schedule["historical"]:
            return self.row["scheduling_dependencies"]
        return self.row["dependencies"]

    @property
    def locator(self):
        return f"{self.path}#{self.id.lower()}"


def read_cards(documents, *, historical_sources=False):
    """Task headings and JSON fences define enrolled cards within the catalogs."""
    cards = {}
    for path, document in sorted(documents.items()):
        headings = list(TASK_HEADING.finditer(document))
        require(headings, f"Catalog has no canonical tasks: {path}")
        for i, heading in enumerate(headings):
            key, title = heading.groups()
            boundary = headings[i + 1].start() if i + 1 < len(headings) else len(document)
            match = TASK_BLOCK.search(document, heading.end(), boundary)
            require(match is not None, f"{key}: missing canonical JSON record in {path}")
            require(key not in cards, f"Duplicate task ID {key} in {path}")
            row = decode(match[1])
            require(row["task_id"] == key and row["title"] == title, f"{key}: heading / record mismatch")
            if not historical_sources:
                require(document.count(f'<a id="{key.lower()}"></a>') == 1, f"{key}: missing or duplicate anchor")
            cards[key] = Card(path, row, document.count("\n", 0, heading.start()) + 1)
        require(
            not any(line.startswith("#### BST-") and " — " in line and not TASK_HEADING.fullmatch(line)
                    for line in document.splitlines()),
            f"{path}: malformed task heading",
        )
    return cards


def git(root, *args):
    return subprocess.check_output(
        ["git", "-C", str(root), *args], text=True,
        env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"}, stderr=subprocess.PIPE,
    ).rstrip("\n")


def baseline(root):
    names = git(root, "ls-tree", "-r", "--name-only", BASELINE, ROADMAP).splitlines()
    paths = [p for p in names if PurePosixPath(p).name.startswith("tasks-") and p.endswith(".md")]
    cards = read_cards({p: git(root, "show", f"{BASELINE}:{p}") for p in paths}, historical_sources=True)
    index = git(root, "show", f"{BASELINE}:{ROADMAP}/task-index.md")
    section = between(index, "SEQUENCE", "historical task index")
    pattern = re.compile(r"^\|\s*(\d+) x?\s*\|\s*\[(BST-[A-Z]+-\d+)\]\([^)]+\)\s*\|\s*\[(BATCH-\d+)\]", re.M)
    positions = {k: (int(i), batch) for i, k, batch in pattern.findall(section)}
    require(set(positions) == set(cards), "Baseline order does not match canonical task history")
    return cards, positions


def required_sources(root):
    decisions = accepted_decisions(root)
    docs = {
        "docs/ARCHITECTURE.md": ARCH_ANCHOR,
        "docs/DECISIONS.md": re.compile(r'<a id="(adr-\d+)"'),
        "docs/STRUCTURE.md": re.compile(r"^\s*- \*\*(C0\d):", re.M),
    }
    return {
        key.upper(): path
        for path, pattern in docs.items()
        for key in pattern.findall((root / path).read_text())
        if decisions.get(key.upper()) != "SUPERSEDED"
    }


def accepted_decisions(root):
    rows = re.findall(
        r"^\|\s*\[(ADR-\d+)\b[^\]]*\]\(#adr-\d+\)\s*\|\s*(ACCEPTED|PENDING|SUPERSEDED)\b",
        (root / "docs/DECISIONS.md").read_text(), re.M,
    )
    return dict(rows)


def relative_path(name):
    p = PurePosixPath(name)
    return bool(p.parts) and not p.is_absolute() and ".." not in p.parts


def receipt_path(root, value):
    if not isinstance(value, str):
        return False
    path = value.split("#")[0]
    candidate = root / path
    return relative_path(path) and candidate.resolve().is_relative_to(root.resolve()) and candidate.is_file()


def verify_live_receipt(root, receipt, stage, label, required_files=()):
    kinds = {"implementation": {"test", "inspection", "decision"}, "qualification": {"integration", "device", "inspection"},
             "real_use": {"authorization", "device"}, "distribution": {"release", "authorization"},
             "local_validation": {"test", "inspection"}}
    require(isinstance(receipt, dict), f"{label}: missing structured receipt")
    require(receipt.get("type") in kinds[stage], f"{label}: incompatible evidence type for {stage}")
    require(receipt.get("subject") == label, f"{label}: receipt subject does not match the exact output or gate")
    require(receipt.get("result") == "PASS" and nonempty(receipt.get("scope")) and nonempty(receipt.get("observation")),
            f"{label}: scope, observation and passing result required")
    require(nonempty(receipt.get("method")), f"{label}: executed command or reviewed primary evidence required")
    if not receipt_path(root, receipt.get("record")):
        raise EvidenceDrift(f"{label}: missing evidence record")
    inputs = receipt.get("sha256", {})
    require(isinstance(inputs, dict) and set(required_files) <= set(inputs) and inputs,
            f"{label}: missing required evidence digests")
    for path, digest in inputs.items():
        require(relative_path(path) and "#" not in path and SHA256.fullmatch(digest),
                f"{label}: invalid evidence file {path}")
        if not receipt_path(root, path) or hashlib.sha256((root / path).read_bytes()).hexdigest() != digest:
            raise EvidenceDrift(f"{label}: evidence digest drift at {path}")


def verify_historical_receipt(root, card, output, cache):
    receipt = output["receipt"]
    label = f"{card.id}/{output['id']}"
    require(card.schedule["historical"] and output["stage"] == "implementation",
            f"{label}: historical evidence only supports committed implementation")
    require(isinstance(receipt, dict) and SHA.fullmatch(receipt.get("commit", "")),
            f"{label}: invalid historical commit")
    require(receipt["record"] == f"{PurePosixPath(card.path).name}#{card.id.lower()}",
            f"{label}: missing historic evidence anchor")
    commit = receipt["commit"]
    if commit not in cache:
        require(git(root, "merge-base", commit, BASELINE) == commit, f"{label}: receipt commit is outside protected history")
        cache[commit] = set(git(root, "ls-tree", "-r", "--name-only", commit).splitlines())
    require(set(output["files"]) <= cache[commit], f"{label}: named file missing from committed receipt")
    if not all((root / p).is_file() for p in output["files"]):
        raise EvidenceDrift(f"{label}: historic delivery file missing from checkout")


def historical_delivery_identity(card, output):
    """Bind a current path reconciliation to immutable historical delivery facts."""
    identity = {
        "task_id": card.id,
        "position": card.schedule["position"],
        "title": card.row["title"],
        "objective": card.row["objective"],
        "acceptance_criteria": card.row["acceptance_criteria"],
        "expected_files": card.row["expected_files"],
        "output": {key: output[key] for key in (
            "id", "stage", "description", "files", "exclusive", "receipt"
        )},
    }
    return lifecycle.canonical_digest(identity)


def git_blob_bytes(root, commit, path):
    """Read exact historical bytes without materializing or changing a checkout."""
    return subprocess.check_output(
        ["git", "-C", str(root), "show", f"{commit}:{path}"], stderr=subprocess.PIPE
    )


def reconcile_historical_file_deliveries(root, cards, outputs, policy, results):
    """Restore availability only for a proven historical-to-current named-output relocation.

    This is deliberately narrower than a path-alias facility: the historical path must be
    absent, its exact committed bytes and delivery identity must match, the destination
    must belong to a verified current implementation output, and fresh selected local
    validation for both the original producer and current product owner must bind that
    exact destination. Replacing a validation receipt does not invalidate the relocation
    when the recorded proof and the newly selected proof both bind the unchanged digest.
    """
    mappings = policy.get("historical_file_reconciliations", [])
    require(isinstance(mappings, list), "Historical file reconciliations must be a list")
    ids, sources, destinations = set(), set(), set()
    validated = defaultdict(list)
    unavailable = {}
    expected_keys = {
        "id", "historical_task", "historical_output", "historical_commit",
        "historical_path", "historical_sha256", "historical_delivery_identity_sha256",
        "current_task", "current_output", "current_path", "current_sha256",
        "validation_receipts",
    }
    for mapping in mappings:
        require(isinstance(mapping, dict) and set(mapping) == expected_keys,
                "Historical file reconciliation has an invalid shape")
        mid = mapping["id"]
        require(isinstance(mid, str) and re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", mid)
                and mid not in ids, "Historical file reconciliation has a duplicate or invalid ID")
        ids.add(mid)
        historical_task, historical_output_id = mapping["historical_task"], mapping["historical_output"]
        current_task, current_output_id = mapping["current_task"], mapping["current_output"]
        require(historical_task in cards and current_task in cards,
                f"{mid}: missing historical or current task")
        historical_card, current_card = cards[historical_task], cards[current_task]
        require(historical_card.schedule["historical"] and not current_card.schedule["historical"]
                and current_card.schedule["position"] > historical_card.schedule["position"],
                f"{mid}: reconciliation must connect historical output to a later current owner")
        historical_matches = [o for o in historical_card.row["delivery"] if o["id"] == historical_output_id]
        current_matches = [o for o in current_card.row["delivery"] if o["id"] == current_output_id]
        require(len(historical_matches) == len(current_matches) == 1,
                f"{mid}: missing or ambiguous named output")
        historical_output, current_output = historical_matches[0], current_matches[0]
        require(historical_output["stage"] == "implementation"
                and historical_output["receipt"].get("type") == "historical"
                and historical_output["receipt"].get("commit") == mapping["historical_commit"],
                f"{mid}: historical receipt identity differs")
        require(mapping["historical_path"] in historical_output["files"]
                and mapping["historical_path"] != mapping["current_path"],
                f"{mid}: source path is outside the historical output or aliases the destination")
        require(mapping["historical_delivery_identity_sha256"] ==
                historical_delivery_identity(historical_card, historical_output),
                f"{mid}: historical delivery identity digest differs")
        for field in ("historical_sha256", "current_sha256"):
            require(SHA256.fullmatch(mapping[field] or ""), f"{mid}: invalid {field}")
        source = mapping["historical_path"]
        destination = mapping["current_path"]
        require(relative_path(source) and relative_path(destination),
                f"{mid}: reconciliation paths must be repository-relative")
        require(source not in sources and destination not in destinations,
                f"{mid}: ambiguous historical source or current destination")
        sources.add(source)
        destinations.add(destination)
        source_path = root / PurePosixPath(source)
        require(not os.path.lexists(source_path),
                f"{mid}: historical path still exists; reconciliation cannot create an alias")
        try:
            historical_bytes = git_blob_bytes(root, mapping["historical_commit"], source)
        except subprocess.CalledProcessError as exc:
            raise PlanError(f"{mid}: historical source cannot be read from its committed revision") from exc
        require(hashlib.sha256(historical_bytes).hexdigest() == mapping["historical_sha256"],
                f"{mid}: historical source digest differs")

        declared_current_paths = set(current_card.row["expected_files"]["create"] +
                                     current_card.row["expected_files"]["modify"])
        require(destination in declared_current_paths and destination in current_output["files"]
                and current_output["stage"] == "implementation",
                f"{mid}: destination is not owned by the declared current named output")
        # A current output must be independently verified; its receipt is not a renamed
        # copy of the historical receipt.
        require(current_output["status"] == "VERIFIED"
                and not (isinstance(current_output.get("receipt"), dict)
                         and current_output["receipt"].get("type") == "historical"),
                f"{mid}: current owner output is not independently verified")
        label = f"{current_task}/{current_output_id}"
        try:
            verify_live_receipt(root, current_output.get("receipt"), current_output["stage"],
                                label, current_output["files"])
        except EvidenceDrift as exc:
            unavailable[(historical_task, historical_output_id)] = f"{mid}: {exc}"
            continue
        destination_path = root / PurePosixPath(destination)
        if destination_path.is_symlink() or not destination_path.is_file():
            unavailable[(historical_task, historical_output_id)] = f"{mid}: current required file is missing or not a regular file"
            continue
        if not destination_path.resolve().is_relative_to(root.resolve()):
            unavailable[(historical_task, historical_output_id)] = f"{mid}: current required file escapes the repository"
            continue
        destination_digest = hashlib.sha256(destination_path.read_bytes()).hexdigest()
        if destination_digest != mapping["current_sha256"]:
            unavailable[(historical_task, historical_output_id)] = f"{mid}: current required file digest differs"
            continue
        if current_output["receipt"].get("sha256", {}).get(destination) != destination_digest:
            unavailable[(historical_task, historical_output_id)] = f"{mid}: current output receipt does not bind the destination"
            continue

        required_validation_keys = {
            f"{historical_task}/LOCAL-SCOPED", f"{current_task}/T16"
        }
        validations = mapping["validation_receipts"]
        require(isinstance(validations, list) and all(
            isinstance(v, dict) and set(v) == {"obligation", "receipt"} for v in validations
        ), f"{mid}: invalid current validation receipt references")
        by_obligation = {v["obligation"]: v["receipt"] for v in validations}
        require(len(by_obligation) == len(validations) and set(by_obligation) == required_validation_keys,
                f"{mid}: current producer and product-owner validations are both required")
        obligations = lifecycle.definitions(cards)
        for obligation_key, receipt_id in by_obligation.items():
            require(obligation_key in obligations and destination in obligations[obligation_key].files,
                    f"{mid}: validation obligation does not cover the current destination")
            recorded_receipt = policy["validation_evidence"].get(receipt_id)
            if (not isinstance(recorded_receipt, dict)
                    or recorded_receipt.get("result") != "PASS"
                    or recorded_receipt.get("owner") != obligations[obligation_key].owner
                    or not any(claim.get("obligation") == obligation_key
                               for claim in recorded_receipt.get("claims", [])
                               if isinstance(claim, dict))
                    or recorded_receipt.get("sha256", {}).get(destination) != destination_digest):
                unavailable[(historical_task, historical_output_id)] = (
                    f"{mid}: recorded reconciliation receipt does not prove the exact destination"
                )
                break
            outcome = results.get(obligation_key)
            if outcome is None or outcome.status != "PASS" or not outcome.receipt:
                unavailable[(historical_task, historical_output_id)] = (
                    f"{mid}: no selected passing validation remains for {obligation_key}"
                )
                break
            current_receipt = policy["validation_evidence"].get(outcome.receipt)
            if (not isinstance(current_receipt, dict)
                    or current_receipt.get("result") != "PASS"
                    or current_receipt.get("owner") != obligations[obligation_key].owner
                    or not any(claim.get("obligation") == obligation_key
                               for claim in current_receipt.get("claims", [])
                               if isinstance(claim, dict))
                    or current_receipt.get("sha256", {}).get(destination) != destination_digest):
                unavailable[(historical_task, historical_output_id)] = (
                    f"{mid}: selected validation receipt does not bind the exact destination"
                )
                break
        if (historical_task, historical_output_id) in unavailable:
            continue
        validated[(historical_task, historical_output_id)].append(mid)

    # Apply reconciliations only after all mappings have passed structural and provenance
    # checks. A partially mapped multi-file delivery remains unavailable.
    for (task, output_id), reason in unavailable.items():
        outputs[task][output_id]["stale"] = reason
    for (task, output_id), mapping_ids in validated.items():
        original = next(o for o in cards[task].row["delivery"] if o["id"] == output_id)
        state = outputs[task][output_id]
        missing_paths = {path for path in original["files"] if not (root / path).is_file()}
        mapped_paths = {m["historical_path"] for m in mappings
                        if m["id"] in mapping_ids}
        if state["status"] == "PENDING" and missing_paths and missing_paths <= mapped_paths:
            state["status"] = "VERIFIED"
            state.pop("stale", None)
            state["current_file_reconciliations"] = sorted(mapping_ids)


def check_card(root, card, file_owners, output_owners, receipts, decisions):
    row = card.row
    key = card.id
    require("issue_shelf" not in row, f"{key}: issue shelves are retired historical evidence")
    require(TASK_ID.fullmatch(key), f"Invalid task ID {key}")
    require(MODULE.fullmatch(card.owner), f"{key}: missing or invalid primary implementation owner")
    for name in ("objective", "implementation_requirements", "outputs", "expected_files",
                 "inputs", "acceptance_criteria", "validation_evidence", "validation_gates"):
        require(nonempty(row.get(name)), f"{key}: incomplete task record ({name})")
    for name in ("automated", "integration", "physical_device", "regression"):
        require(nonempty(row.get("tests", {}).get(name)), f"{key}: missing {name} validation")
    require(type(card.schedule["position"]) is int and card.schedule["position"] > 0,
            f"{key}: invalid canonical position")
    require(type(card.schedule["historical"]) is bool, f"{key}: invalid history classification")
    require(re.fullmatch(r"(?:BATCH|RUN)-\d+", card.schedule["batch"]), f"{key}: invalid execution group")
    if "review_checkpoint" in row:
        checkpoint = row["review_checkpoint"]
        require(isinstance(checkpoint, dict) and set(checkpoint) == {"type", "criterion", "gates"}
                and checkpoint["type"] in ("integration", "parity", "release"),
                f"{key}: invalid review checkpoint")
        criterion = checkpoint["criterion"]
        require(isinstance(criterion, str) and any(c.startswith(criterion + ": ") for c in row["acceptance_criteria"]),
                f"{key}: review checkpoint needs a concrete acceptance criterion")
        mandatory = {g["id"] for g in row["validation_gates"] if g["mandatory"] and g["applicable"]}
        gates = checkpoint["gates"]
        require(isinstance(gates, list) and gates and len(set(gates)) == len(gates) and set(gates) <= mandatory,
                f"{key}: review checkpoint needs applicable mandatory validation")
    path_expectations = row["expected_files"]
    declared_paths = [*path_expectations["create"], *path_expectations["modify"]]
    require(declared_paths, f"{key}: missing expected file paths")
    for name in path_expectations["create"]:
        require(name not in file_owners, f"{key}: exclusive creation of {name} also assigned to {file_owners.get(name)}")
        file_owners[name] = key
    if not card.schedule["historical"]:
        for path in declared_paths:
            require(relative_path(path) and not path.startswith("ref/"), f"{key}: invalid owned path {path}")
    require(row["implementation_status"] in IMPLEMENTATION and row["validation_status"] in VALIDATION,
            f"{key}: invalid implementation or validation state")
    require(type(row["derived_done"]) is bool, f"{key}: derived_done must be boolean")
    require(set(card.requires) == set(STAGES), f"{key}: invalid dependency stage classification")
    require(row["scope_review"]["status"] in {"VERIFIED", "PENDING"}, f"{key}: invalid scope review")
    if row["scope_review"]["status"] == "VERIFIED":
        require(nonempty(row["scope_review"]["basis"]) and receipt_path(root, row["scope_review"]["receipt"]),
                f"{key}: incomplete scope review receipt")
    for adr in row["related_adr_ids"]:
        require(adr in decisions, f"{key}: missing decision {adr}")

    delivery = {}
    for output in row["delivery"]:
        oid = output["id"]
        label = f"{key}/{oid}"
        require(OUTPUT_ID.fullmatch(oid) and oid not in delivery, f"{label}: duplicate or invalid output ID")
        require(OUTPUT_ID.fullmatch(output["exclusive"]), f"{label}: missing exclusive output identity")
        require(output["exclusive"] not in output_owners,
                f"{label}: duplicate exclusive output {output['exclusive']}")
        output_owners[output["exclusive"]] = label
        require(output["stage"] in STAGES, f"{label}: invalid output stage")
        prerequisite_stages = output.get("prerequisite_stages", [output["stage"]])
        require(output["stage"] in prerequisite_stages and set(prerequisite_stages) <= set(STAGES)
                and len(set(prerequisite_stages)) == len(prerequisite_stages),
                f"{label}: invalid output prerequisite stages")
        if output["stage"] == "implementation":
            require(prerequisite_stages == ["implementation"],
                    f"{label}: implementation output cannot require live or distribution evidence")
        require(nonempty(output["description"]), f"{label}: missing exact output contract")
        require(output["files"] and len(output["files"]) == len(set(output["files"])),
                f"{label}: missing or duplicate output files")
        require(set(output["files"]) <= set(declared_paths), f"{label}: output files outside scoped delivery")
        require(output["status"] in {"PENDING", "VERIFIED"}, f"{label}: invalid receipt status")
        if output["status"] == "VERIFIED":
            receipt = output["receipt"]
            try:
                if isinstance(receipt, dict) and receipt.get("type") == "historical":
                    verify_historical_receipt(root, card, output, receipts)
                else:
                    verify_live_receipt(root, receipt, output["stage"], label, output["files"])
            except EvidenceDrift as exc:
                delivery[oid] = {**output, "status":"PENDING", "stale":str(exc)}
                continue
        else:
            require(output["receipt"] is None, f"{label}: pending output claims evidence")
        delivery[oid] = dict(output)
    require(any(o["stage"] == "implementation" for o in delivery.values()), f"{key}: no implementation output")

    seen_conditions = set()
    for condition in row["conditions"]:
        cid = condition["id"]
        require(cid not in seen_conditions and condition["stage"] in STAGES,
                f"{key}: duplicate condition or invalid condition stage {cid}")
        seen_conditions.add(cid)
        require(nonempty(condition["owner"]) and nonempty(condition["requirement"]), f"{key}: unowned condition {cid}")
        require(condition["status"] in {"PENDING", "VERIFIED"}, f"{key}: invalid condition state {cid}")
        if condition["status"] == "VERIFIED":
            if condition["stage"] == "implementation":
                # Implementation admission owns a separate scope decision, such as hunk reconciliation.
                try:
                    verify_live_receipt(root, condition.get("receipt"), "implementation", f"{key}/{cid}")
                except EvidenceDrift:
                    pass
    return delivery


def check_target_release_policy(root, row):
    """Check the written authority and exact delivery roles for BST-VAL-0050."""
    profile = row.get("target_release_policy")
    if profile is None and row["implementation_status"] != "IMPLEMENTED":
        return
    require(isinstance(profile, dict), "BST-VAL-0050: missing approved target release policy")
    approval = profile.get("approval")
    decision = "docs/DECISIONS.md#bst-val-0050-release-policy"
    decision_file, _, anchor = decision.partition("#")
    require(isinstance(approval, dict) and approval.get("role") == "Project owner"
            and approval.get("scope") == "byStore-owned code within owner's licensing authority"
            and approval.get("record") == decision
            and receipt_path(root, decision)
            and f'<a id="{anchor}"></a>' in (root / decision_file).read_text(),
            "BST-VAL-0050: missing exact written project-owner approval")
    require(profile.get("first_party_license") == "AGPL-3.0-only"
            and profile.get("preferred_binary_channel") == "GitHub Releases"
            and profile.get("price") == "free of charge"
            and profile.get("publication_authorized") is False,
            "BST-VAL-0050: policy differs from approved terms or claims publication authority")
    expected_roles = {
        "ByStore": "qualified-ipa",
        "ByStoreWidgets": "embedded-signed-extension",
        "ByStoreBackupHelper": "separately-qualified-helper",
        "Support source and recipes": "matching-source-and-build-inputs",
        "ByStoreIntegrationTests": "test-only",
        "ByStoreAccessibilityUITests": "test-only",
        "ByStoreDeviceAcceptanceTests": "test-only",
    }
    require(profile.get("target_roles") == expected_roles, "BST-VAL-0050: unmatched target or artifact role")
    project = (root / "ByStore.xcodeproj/project.pbxproj").read_text()
    _, begin, remainder = project.partition("/* Begin PBXNativeTarget section */")
    native_section, end, _ = remainder.partition("/* End PBXNativeTarget section */")
    native_targets = [quoted or plain for quoted, plain in
                      re.findall(r'^\s*name = (?:"([^"]+)"|([^;]+));$', native_section, re.M)]
    current_roles = {
        "ByStore", "ByStoreWidgets", "ByStoreBackupHelper", "ByStoreIntegrationTests",
        "ByStoreAccessibilityUITests", "ByStoreDeviceAcceptanceTests",
    }
    require(begin and end and len(native_targets) == len(current_roles) and set(native_targets) == current_roles,
            "BST-VAL-0050: current Xcode targets differ from the reviewed roles")
    device_target = next((body for body in re.findall(r"\{([^{}]*)\};", native_section)
                          if re.search(r'^\s*name = "?ByStoreDeviceAcceptanceTests"?;', body, re.M)), "")
    require(re.search(r'^\s*productType = "com\.apple\.product-type\.bundle\.unit-test";', device_target, re.M),
            "BST-VAL-0050: device acceptance must remain a unit-test bundle")
    require(profile.get("source_delivery") == {
        "access": "public matching source with every covered release",
        "notices": "retain applicable license, copyright and modification notices",
        "install_and_relink": "provide materials where required by exact target and channel",
        "external_hosting": "first-party release assets only; third-party bytes need separate rights",
    } and all(receipt_path(root, p) for p in ("LICENSE", "THIRD_PARTY_NOTICES.md")),
        "BST-VAL-0050: missing source, notice, installation or hosting commitment")
    require(profile.get("qualification_owners") == {
        "channel": "BST-VAL-0007", "pre-sign-closure": "BST-VAL-0010",
        "signed-candidate": "BST-VAL-0052", "artifact-inspection": "BST-VAL-0041",
        "signed-install": "BST-VAL-0042",
    }, "BST-VAL-0050: missing downstream qualification owner")


# ADR-034 withdrew only these unimplemented slots. Their complete pre-decision
# contracts remain addressable in Git, outside the active graph and lifecycle.
RETIRED_POSITIONS = {"BST-WGT-0008": 266, "BST-DEV-0027": 268, "BST-APP-0048": 275, "BST-WGT-0009": 276}
RETIREMENT_BASE = "dc64bf30ae23cc9dd17e0b87111e4b7e3b09e378"


def check_retirements(cards, policy, decisions):
    record = policy.get("scope_retirement")
    if record is None:
        require("ADR-034" not in decisions, "Missing ADR-034 retirement record")
        return {}
    require(record == {"decision": "ADR-034", "revision": RETIREMENT_BASE, "positions": RETIRED_POSITIONS}
            and decisions.get("ADR-034") == "ACCEPTED" and decisions.get("ADR-011") == "SUPERSEDED",
            "Unapproved task retirement or missing platform decision")
    require(not RETIRED_POSITIONS.keys() & cards.keys(), "Retired task re-enrolled")
    return RETIRED_POSITIONS


def check_history(root, cards, order, old, positions, policy, retired):
    protected = policy["baseline"]
    require(protected == {"revision": BASELINE, "historical_through": HISTORICAL_THROUGH}, "Protected baseline changed")
    through = positions[HISTORICAL_THROUGH][0]
    prefix = sorted((k for k, v in positions.items() if v[0] <= through), key=lambda k: positions[k][0])
    require(order[:through] == prefix, "Committed historical prefix order changed")
    enrolled = set(cards) | set(retired)
    require(set(old) <= enrolled, f"Missing baseline task IDs: {sorted(set(old) - enrolled)}")
    admitted = policy["admitted_tasks"]
    require(not (set(old) & set(admitted)), "Historical ID redeclared as a new issue")
    require(enrolled == set(old) | set(admitted),
            f"Enrolled task IDs mismatch; missing {sorted(set(admitted) - enrolled)}, unexpected {sorted(enrolled - set(old) - set(admitted))}")
    for k in order:
        card = cards[k]
        schedule = card.schedule
        require(schedule["historical"] == (k in prefix), f"{k}: incorrect committed-prefix classification")
        if k in old:
            pos, batch = positions[k]
            require((schedule["baseline_position"], schedule["baseline_batch"]) == (pos, batch),
                    f"{k}: baseline position or batch changed")
        else:
            require(schedule["baseline_position"] is None and schedule["baseline_batch"] is None,
                    f"{k}: new issue has a historical position")
            require(card.path == f"{ROADMAP}/{admitted[k]}", f"{k}: enrollment catalog mismatch")
        if k in prefix:
            previous = old[k]
            require(schedule["position"] == pos and schedule["batch"] == batch and card.path == previous.path,
                    f"{k}: committed position, batch or file changed")
            # Active state and evidence can change. Preserve the committed task identity, original scope and position.
            for field in ("task_id", "title", "objective", "acceptance_criteria", "expected_files", "modules_involved"):
                require(card.row.get(field) == previous.row.get(field), f"{k}: committed task scope changed ({field})")
            stages = {"implementation": "implementation", "validation": "qualification", "redistribution_release": "distribution"}
            expected = {(staged, e["provider"]) for prior, staged in stages.items()
                        for e in previous.row["dependencies"][prior] if e.get("provider") in old}
            current = {(s, e["provider"]) for s, inputs in card.requires.items() for e in inputs}
            require(expected == current, f"{k}: committed task dependencies changed")


def check_inputs(cards, outputs):
    missing = defaultdict(Counter)
    graph = {}
    for key, card in cards.items():
        graph[key] = defaultdict(set)
        for stage, inputs in card.requires.items():
            seen = set()
            for edge in inputs:
                parent, oid = edge["provider"], edge["output"]
                name = f"{key}: {stage} input {parent}/{oid}"
                require((parent, oid) not in seen, f"{name}: duplicate dependency")
                seen.add((parent, oid))
                require(parent in outputs, f"{name}: missing dependency task")
                require(oid in outputs[parent], f"{name}: required producer output is undeclared")
                output = outputs[parent][oid]
                require(output["stage"] in COMPATIBLE_OUTPUT[stage], f"{name}: incompatible producer stage")
                require(nonempty(edge["required_output"]), f"{name}: missing consumer requirement")
                if output["status"] != "VERIFIED":
                    missing[key][stage] += 1
                graph[key][stage].add(parent)
    return graph, missing


def check_order(cards, graph, order):
    visited, active = set(), set()

    def visit(key):
        require(key not in active, f"Cycle in implementation dependencies at {key}")
        if key not in visited:
            active.add(key)
            for parent in graph[key]["implementation"]:
                visit(parent)
            active.remove(key)
            visited.add(key)

    for key in order:
        visit(key)
    for key in order:
        position = cards[key].schedule["position"]
        for stage, parents in graph[key].items():
            for parent in parents:
                require(cards[parent].schedule["position"] < position,
                        f"{key}: forward {stage} dependency {parent}")


def materialize(actual, key, value, label, refresh, detail=""):
    if actual.get(key) != value:
        if not refresh:
            raise PlanError(f"{label}: stale {key}, recorded {actual.get(key)!r}, expected {value!r}. {detail or 'Regenerate with --write.'}")
        actual[key] = value


def aggregate(states):
    if not states:
        return "N/A"
    if "FAIL" in states:
        return "FAIL"
    return "PASS" if all(s == "PASS" for s in states) else "BLOCKED"


def active_conditions(root, card, case_results):
    pending = Counter()
    for condition in card.row["conditions"]:
        cid = condition["id"]
        stage = condition["stage"]
        if stage == "implementation":
            if condition["status"] != "VERIFIED":
                pending[stage] += 1
                continue
            try:
                verify_live_receipt(root, condition.get("receipt"), stage, f"{card.id}/{cid}")
            except EvidenceDrift:
                pending[stage] += 1
        else:
            result = case_results.get(f"{card.id}/{cid}") or case_results[f"{card.id}/condition:{cid}"]
            if result.status not in {"PASS", "N/A"}:
                pending[stage] += 1
    return pending


def check_states(root, cards, order, outputs, obligations, results, decisions, terminal, refresh):
    readiness, missing = {}, {}
    cases = defaultdict(list)
    for name, obligation in obligations.items():
        cases[obligation.task].append((obligation, results[name]))

    for key in order:
        card = cards[key]
        row = card.row
        input_counts = Counter({
            stage: sum(outputs[e["provider"]][e["output"]]["status"] != "VERIFIED" for e in edges)
            for stage, edges in card.requires.items()
        })
        missing[key] = input_counts
        conditions = active_conditions(root, card, results)
        conditions["implementation"] += sum(decisions[x] != "ACCEPTED" for x in row["related_adr_ids"])
        pending = input_counts + conditions

        declared = row["implementation_status"]
        implementation = declared
        if declared not in {"IN_PROGRESS", "IMPLEMENTED"}:
            implementation = ("BLOCKED" if conditions["implementation"] else
                              "DRAFT" if input_counts["implementation"] or row["scope_review"]["status"] != "VERIFIED" else
                              "READY")
        hint = ("READY has undelivered named implementation prerequisites."
                if declared == "READY" else "Regenerate with --write.")
        materialize(row, "implementation_status", implementation, key, refresh, hint)
        complete = implementation == "IMPLEMENTED"
        implementation_outputs = [o for o in row["delivery"] if o["stage"] == "implementation"]
        require(all((o["status"] == "VERIFIED") == complete for o in implementation_outputs),
                f"{key}: implementation status and declared delivery disagree")
        require(not complete or row["scope_review"]["status"] == "VERIFIED", f"{key}: implemented scope lacks acceptance review")
        require(not complete or card.schedule["historical"] or row.get("implementation_acceptance"),
                f"{key}: implemented scope lacks evidence for its implementation acceptance criteria")
        acceptance = row.get("implementation_acceptance")
        if acceptance:
            require(SHA256.fullmatch(acceptance.get("criteria", "")),
                    f"{key}: invalid implementation acceptance criteria digest")
            if acceptance["criteria"] != lifecycle.canonical_digest(row["acceptance_criteria"]):
                pending["implementation"] += 1
            try:
                verify_live_receipt(root, acceptance.get("receipt"), "local_validation", f"{key}/implementation-acceptance")
            except EvidenceDrift:
                pending["implementation"] += 1

        for output in outputs[key].values():
            bindings = output.get("validation_dependencies", [])
            require(len(bindings) == len(set(bindings)) and all(b in results for b in bindings),
                    f"{key}/{output['id']}: unknown or duplicate validation dependency")
            if output["stage"] != "implementation":
                if not complete or any(pending[s] for s in output.get("prerequisite_stages", [output["stage"]])):
                    output["status"] = "PENDING"
            if pending["implementation"] or any(results[b].status != "PASS" for b in bindings):
                output["status"] = "PENDING"

        required = [(o, r) for o, r in cases[key] if o.required]
        local_cases = [r.status for o, r in required if o.lane == "local_validation"]
        local = aggregate(local_cases) if complete or any(r in {"PASS", "FAIL", "STALE"} for r in local_cases) else "NOT_RUN"
        all_cases = [r.status for _, r in required]
        # Additional qualified delivery receipts count only when the task declared that closure stage.
        closure_stages = row.get("closure_stages", [])
        require(len(closure_stages) == len(set(closure_stages)) and set(closure_stages) <= set(STAGES[1:]),
                f"{key}: invalid scoped closure stages")
        closes = all(o["status"] == "VERIFIED" for o in outputs[key].values()
                     if o["stage"] in {"implementation", *closure_stages})
        external_pending = sum(conditions.values()) > conditions["implementation"]
        release_pending = key == terminal and any(not cards[p].row["derived_done"] for p in order[:-1])
        if "FAIL" in all_cases:
            validation = "FAIL"
        elif complete:
            validation = ("PASS" if all(s == "PASS" for s in all_cases) and closes and not any(pending.values()) and not release_pending
                          else "BLOCKED")
        else:
            attempted = any(r.status in {"PASS", "STALE"} for _, r in required)
            validation = "BLOCKED" if attempted or external_pending or conditions["implementation"] else "NOT_RUN"
        done = complete and validation == "PASS"
        state_error = "Final release acceptance has unresolved mandatory predecessors." if release_pending else ""
        materialize(row, "validation_status", validation, key, refresh, state_error)
        materialize(row, "derived_done", done, key, refresh)
        materialize(row["local_validation"], "status", local, f"{key}/local", refresh)
        for gate in row["validation_gates"]:
            result = results[f"{key}/{gate['id']}"]
            status = {"STALE":"BLOCKED", "PENDING":"BLOCKED" if complete else "NOT_RUN"}.get(result.status, result.status)
            materialize(gate, "status", status, f"{key}/{gate['id']}", refresh)

        lane = {"implementation": implementation, "local_validation": local}
        for stage in STAGES[1:]:
            qualifying = [o for o in outputs[key].values() if o["stage"] == stage]
            scoped = [r.status for o, r in required if o.lane == stage]
            if not qualifying and not scoped and not card.requires[stage]:
                lane[stage] = "N/A"
            elif "FAIL" in scoped:
                lane[stage] = "FAIL"
            elif pending[stage] or any(s in {"PENDING", "STALE"} for s in scoped) and complete:
                lane[stage] = "WAITING"
            elif not complete:
                lane[stage] = "PENDING_CODE"
            elif (qualifying or scoped) and all(o["status"] == "VERIFIED" for o in qualifying) and all(s == "PASS" for s in scoped):
                lane[stage] = "VERIFIED"
            else:
                lane[stage] = "ELIGIBLE"
        readiness[key] = lane
    return readiness, missing


def check_requirements(cards, registry, sources):
    require(set(registry) == set(sources),
            f"Missing or unrecognized requirement mappings: missing {sorted(set(sources) - set(registry))}, extra {sorted(set(registry) - set(sources))}")
    backreferences = defaultdict(lambda: defaultdict(set))
    for key, mapping in registry.items():
        require(mapping["id"] == key and mapping["source"] == sources[key], f"{key}: invalid requirement source")
        require(mapping["group"] in GROUP_FILES, f"{key}: invalid requirement view")
        for role in ROLES:
            task = mapping.get(role)
            require(task in cards, f"{key}: missing {role} owner")
            backreferences[task][role].add(key)
        supporting = mapping["supporting"]
        require(len(supporting) == len(set(supporting)) and set(supporting) <= set(cards),
                f"{key}: missing or duplicate supporting task")
    for key, card in cards.items():
        actual = card.row.get("responsibilities", {})
        require(all(len(v) == len(set(v)) and v for v in actual.values()), f"{key}: duplicated responsibility")
        require({role: set(v) for role, v in actual.items()} == backreferences[key],
                f"{key}: requirement-to-task responsibility mismatch")



def check_terminal(cards, graph, order, policy):
    terminal = policy["terminal"]
    root = terminal["task"]
    require(root == order[-1], "Final release acceptance must terminate the canonical sequence")
    pending = [root]
    reachable = set()
    while pending:
        child = pending.pop()
        for parents in graph[child].values():
            for p in parents - reachable:
                reachable.add(p)
                pending.append(p)
    require((set(terminal["required_named_ancestors"]) | {"BST-DEV-0032"}) <= reachable,
            "Final release acceptance is missing a named ancestor, including BST-DEV-0032")
    require(reachable == set(cards) - {root},
            f"Broken final acceptance reachability: {sorted(set(cards) - reachable - {root})}")
    return reachable


def check_transfers(cards, policy, release_scope):
    transfers = policy["acceptance_transfers"]
    split = {k for k,c in cards.items() if c.row.get("scope_transfer", {}).get("destinations")}
    require(set(transfers) == split, "An extracted acceptance scope lacks its original criterion mapping")
    for key, transfer in transfers.items():
        original = cards[key].row["scope_transfer"].get("historical_acceptance")
        items = transfer["criteria"]
        if original:
            require([r["original"] for r in items] == original, f"{key}: original acceptance transfer differs")
            require([r["id"] for r in items] == [f"AC{i+1}" for i in range(len(original))],
                    f"{key}: missing or duplicate transferred criteria")
        else:
            require(len(items) == 1 and items[0]["id"] == "PROPOSAL-AC", f"{key}: missing proposal acceptance transfer")
            require(lifecycle.canonical_digest(items[0]["original"]) ==
                    cards[key].row["scope_transfer"].get("proposal_acceptance_digest"),
                    f"{key}: proposal acceptance transfer differs")
        for item in items:
            require(nonempty(item["original"]) and nonempty(item["evidence"]),
                    f"{key}/{item['id']}: incomplete transfer scope or proof")
            for role in ROLES:
                ids = item[role]
                require(ids and len(ids) == len(set(ids)) and set(ids) <= release_scope,
                        f"{key}/{item['id']}: missing or unreachable {role} transfer")
            for qual in item["qualification"]:
                require(any(g["mandatory"] and g["applicable"] for g in cards[qual].row["validation_gates"]),
                        f"{key}/{item['id']}: no applicable qualification scope at {qual}")


def validate(root, cards, policy, old, positions, sources, decisions, *, refresh=False,
             external_evidence_failures=None, external_evidence_audit=None):
    validate_portable_documentation(root)
    validate_task_evidence_metadata(cards)
    require(policy["version"] == 2, "Unsupported roadmap governance schema")
    require("issue_shelf_registry" not in policy, "Issue shelves are retired historical evidence")
    outputs = {}
    file_owners, output_owners, receipts = {}, {}, {}
    for key, card in cards.items():
        outputs[key] = check_card(root, card, file_owners, output_owners, receipts, decisions)
    order = sorted(cards, key=lambda key: cards[key].schedule["position"])
    retired = check_retirements(cards, policy, decisions)
    slots = [cards[k].schedule["position"] for k in order] + list(retired.values())
    require(sorted(slots) == list(range(1, len(slots) + 1)),
            "Canonical positions must be unique and contiguous")
    check_history(root, cards, order, old, positions, policy, retired)
    for key in order:
        card = cards[key]
        if card.schedule["historical"]:
            continue
        for path in card.row["expected_files"]["modify"]:
            earlier = file_owners.get(path)
            require((root / path).is_file() or (earlier and cards[earlier].schedule["position"] < card.schedule["position"]),
                    f"{key}: expected modification has no existing or earlier created file: {path}")
    graph, _ = check_inputs(cards, outputs)
    check_order(cards, graph, order)
    if "BST-VAL-0050" in cards:
        check_target_release_policy(root, cards["BST-VAL-0050"].row)
    check_requirements(cards, policy["requirements"], sources)
    ancestors = check_terminal(cards, graph, order, policy)
    obligations = lifecycle.definitions(cards)
    integrity_registry = evidence_integrity.validate_registry(cards, policy)
    require(not integrity_registry.errors and not integrity_registry.disposition_errors
            and not integrity_registry.approvals_errors,
            "Invalid historical evidence integrity registry: "
            + "; ".join(integrity_registry.errors + list(integrity_registry.disposition_errors.values())
                         + integrity_registry.approvals_errors))
    subjects = ancestors | {order[-1]}
    check_transfers(cards, policy, subjects)
    for obligation in obligations.values():
        require(obligation.owner in subjects, f"{obligation.key}: qualification owner is outside release coverage")
    lifecycle_evidence_failures = dict(integrity_registry.lifecycle_invalidations)
    lifecycle_evidence_failures.update(external_evidence_failures or {})
    results = lifecycle.evaluate(root, cards, old, obligations, policy["validation_evidence"],
                                lifecycle_evidence_failures, policy.get("toolchain_transition"))
    reconcile_historical_file_deliveries(root, cards, outputs, policy, results)
    if external_evidence_audit is not None:
        evidence_integrity._finalize_current_qualification(
            external_evidence_audit, cards, policy, integrity_registry,
            external_evidence_audit.artifact_results, results)
        external_evidence_audit.integrity_policy_result = (
            "PASS"
            if external_evidence_audit.current_qualification_valid
            and external_evidence_audit.compromised_active_qualification == 0
            and external_evidence_audit.invalid_dispositions == 0
            and external_evidence_audit.invalid_approvals == 0
            and external_evidence_audit.missing_artifacts == 0
            and external_evidence_audit.unresolved_digest_mismatches == 0
            and not external_evidence_audit.errors
            else "FAIL"
        )
    # Reconciliation affects named-output availability only. Re-evaluate the exact
    # implementation edges after the current-source proofs have been checked.
    graph, missing = check_inputs(cards, outputs)
    check_order(cards, graph, order)
    readiness, missing = check_states(root, cards, order, outputs, obligations, results, decisions, order[-1], refresh)
    return order, graph, missing, readiness, ancestors


def between(document, name, path):
    start = f"<!-- BEGIN ROADMAP {name} -->"
    end = f"<!-- END ROADMAP {name} -->"
    require(document.count(start) == document.count(end) == 1, f"{path}: missing or duplicate {name} markers")
    prefix, found, tail = document.partition(start)
    require(found and end in tail and end not in prefix, f"{path}: invalid {name} markers")
    return tail.partition(end)[0]


def link(card, prefix=""):
    return f"[{card.id}]({prefix}{PurePosixPath(card.path).name}#{card.id.lower()})"


def markdown_table(columns, rows):
    return "\n".join(["| " + " | ".join(columns) + " |",
                      "| " + " | ".join("---" for _ in columns) + " |",
                      *("| " + " | ".join(str(v).replace("|", "\\|").replace("\n", " ") for v in row) + " |" for row in rows)])


def counts(cards, graph, missing):
    impl = Counter(c.row["implementation_status"] for c in cards.values())
    val = Counter(c.row["validation_status"] for c in cards.values())
    edges = Counter()
    for stages in graph.values():
        for stage, providers in stages.items():
            edges[stage] += len(providers)
    awaiting = sum(c.row["implementation_status"] != "IMPLEMENTED" and not missing[k]["implementation"]
                   for k, c in cards.items())
    return impl, val, edges, awaiting


def render(cards, policy, order, graph, missing, readiness, ancestors):
    impl, val, edges, awaiting = counts(cards, graph, missing)
    done = sum(c.row["derived_done"] for c in cards.values())
    historic = sum(c.schedule["historical"] for c in cards.values())
    stage_count = ", ".join(f"{edges[s]} {s.replace('_', ' ')}" for s in STAGES)
    totals = [f"**{len(cards)} tasks** and **{sum(edges.values()):,} staged task edges** ({stage_count}).",
              "Implementation totals are " + ", ".join(f"{impl[s]} {s}" for s in IMPLEMENTATION) + ".",
              "Validation totals are " + ", ".join(f"{val[s]} {s}" for s in VALIDATION) + f". Derived DONE is {done}.",
              f"{historic} committed historical positions. {impl['READY']} tasks are READY. {awaiting} unfinished tasks have zero pending named implementation outputs."]
    index_rows, graph_rows = [], []
    batches, old_batches = defaultdict(list), defaultdict(list)
    for k in order:
        c = cards[k]
        row = c.row
        s = c.schedule
        batch = s["batch"]
        batches[batch].append(k)
        if s["baseline_batch"]:
            old_batches[s["baseline_batch"]].append(batch)
        lane = readiness[k]
        position = f"{s['position']:03d}"
        if row.get("review_checkpoint", {}).get("type") == "integration" and not row["derived_done"]:
            position += "*"
        index_rows.append((position, link(c), f"[{batch}](execution.md#{batch.lower()})",
                           row["title"], c.owner, lane["implementation"], row["validation_status"],
                           str(row["derived_done"]).lower(), missing[k]["implementation"],
                           *(lane[n] for n in ("local_validation", "qualification", "real_use", "distribution"))))
        graph_rows.append((link(c), *(", ".join(f"{link(cards[e['provider']])} <code>{e['output']}</code>"
                                               for e in c.requires[stage]) or "—" for stage in STAGES)))

    batch_rows = [(f'<a id="{group.lower()}"></a>{group}', f"{cards[keys[0]].schedule['position']:03d}–{cards[keys[-1]].schedule['position']:03d}",
                   ", ".join(link(cards[k]) for k in keys))
                  for group, keys in batches.items()]
    legacy_rows = [(f'<a id="{b.lower()}"></a>{b}', ", ".join(f"[{g}](#{g.lower()})" for g in dict.fromkeys(groups)))
                   for b,groups in sorted(old_batches.items()) if b not in batches]
    frontier = next(c for c in (cards[k] for k in order) if not c.schedule["historical"])
    first_ready = next((cards[k] for k in order if cards[k].row["implementation_status"] == "READY"), None)
    ready = (f"The first separately READY entry is {link(first_ready, 'roadmap/')} "
             f"at {first_ready.schedule['position']:03d}." if first_ready else "There are no READY entries.")
    overview = "\n\n".join([
        f"The active sequence retains committed positions 001–{historic:03d} and enrolls {len(cards)} issues.",
        f"The first post-prefix issue is {link(frontier, 'roadmap/')} at {frontier.schedule['position']:03d}, "
        f"{frontier.row['implementation_status']} / {frontier.row['validation_status']}. {ready}",
        f"Terminal acceptance {link(cards[order[-1]], 'roadmap/')} reaches all {len(ancestors)} preceding issues. "
        "The graph tracks exact deliverables and scope independently of execution, device, rights and release evidence.",
    ])
    checkpoint_rows = [
        (f"{cards[k].schedule['position']:03d}", link(cards[k]), item["type"], item["criterion"], ", ".join(item["gates"]))
        for k in order if (item := cards[k].row.get("review_checkpoint"))
    ]
    if retirement := policy.get("scope_retirement"):
        rows = [(f"{number:03d}", key) for key, number in
                sorted(retirement["positions"].items(), key=lambda item: item[1])]
        totals.extend(("", "### Reserved positions", "",
                       f"[ADR-034](../DECISIONS.md#adr-034) retired these tasks before implementation. "
                       f"The original contracts remain at `{retirement['revision']}`.",
                       markdown_table(("Position", "Retired ID"), rows)))
    if checkpoint_rows:
        totals.extend(("", "### Formal review checkpoints", "",
                       "An asterisk in the execution sequence marks an open integration checkpoint.", "",
                       markdown_table(("Position", "Task", "Review", "Criterion", "Mandatory gates"), checkpoint_rows)))
    generated = {
        f"{ROADMAP}/task-index.md": {"COUNTS":"\n\n".join(totals), "SEQUENCE":markdown_table(
            ("P.","Task","Group","Title","Owner","Implementation","Validation","DONE","Pending implementation outputs",
             "Local tests","Integration qualification","Real use","Distribution"), index_rows)},
        f"{ROADMAP}/dependency-graph.md":{"GRAPH": markdown_table(("Consumer","Implementation","Qualification","Real use","Distribution"),graph_rows)},
        f"{ROADMAP}/execution.md":{"BATCHES":markdown_table(("Group","Positions","Tasks in sequence"), batch_rows),
                                 "LEGACY BATCHES":markdown_table(("Former group","Active run positions"), legacy_rows)},
        "docs/ROADMAP.md":{"OVERVIEW":overview},
    }
    for group, name in GROUP_FILES.items():
        rows=[]
        for key, req in policy["requirements"].items():
            if req["group"] != group:
                continue
            scope = req["source"].removeprefix("docs/")
            anchor = "" if scope == "STRUCTURE.md" else f"#{key.lower()}"
            source = f"[{key}](../{scope}{anchor})"
            rows.append((source, *(f"{link(cards[req[r]])} ({cards[req[r]].owner})" for r in ROLES),
                         ", ".join(link(cards[k]) for k in req["supporting"]) or "—"))
        generated[f"{ROADMAP}/{name}"]={"OWNERSHIP":markdown_table(
            ("Requirement","Primary implementation","Integration owner","Qualification owner","Supporting scoped tasks"), rows)}
    return generated


def check_views(root, generated, write=False):
    changes = {}
    for path, sections in generated.items():
        t = (root / path).read_text()
        for key, rendered in sections.items():
            current = between(t, key, path)
            wanted = "\n" + rendered + "\n"
            if wanted != current:
                require(write, f"{path}: stale {key}; regenerate from canonical records")
                marker = f"<!-- BEGIN ROADMAP {key} -->"
                t = t.replace(marker + current, marker + wanted, 1)
        changes[path] = t
    if write:
        for path, text in changes.items():
            if (root / path).read_text() != text:
                (root / path).write_text(text)


def write_cards(root, cards):
    groups = defaultdict(dict)
    for card in cards.values():
        groups[card.path][card.id] = card.row
    for path, rows in groups.items():
        file = root / path
        document = file.read_text()
        headings = list(TASK_HEADING.finditer(document))
        replacements = []
        for heading in headings:
            original = TASK_BLOCK.search(document, heading.end())
            row = rows[heading[1]]
            if decode(original[1]) != row:
                replacement = json.dumps(row, indent=2, ensure_ascii=False)
                replacements.append((original.start(1), original.end(1), replacement))
        if replacements:
            for start, end, content in reversed(replacements):
                document = document[:start] + content + document[end:]
            file.write_text(document)


def check_task_links(root, cards):
    for path in (root / "docs").glob("*.md"):
        if path.name in {"ARCHITECTURE.md", "STRUCTURE.md", "DECISIONS.md", "ROADMAP.md"}:
            check_links_in(path, root, cards)
    for path in (root / ROADMAP).glob("*.md"):
        check_links_in(path, root, cards)


def check_links_in(path, root, cards):
    for key, url in TASK_LINK.findall(path.read_text()):
        page, sep, fragment = url.partition("#")
        if "://" in page or page.startswith("/"):
            continue
        target = (path.parent / page).resolve() if page else path
        require(key in cards and sep and fragment == key.lower() and target == root / cards[key].path,
                f"{path.relative_to(root)}: missing or incorrect task link for {key}: {url}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="Regenerate views after validating canonical inputs")
    parser.add_argument("--json", action="store_true", help="Emit structured validation totals")
    parser.add_argument("--obligations", metavar="TASK", help="Show exact current obligation scopes and receipt states")
    parser.add_argument("--check-external-evidence", action="store_true",
                        help="Verify task evidence artifacts under their configured external root")
    parser.add_argument("--external-evidence-root", type=Path,
                        help="Override the task's BYSTORE_EVIDENCE_ROOT for explicit evidence verification")
    args = parser.parse_args()
    if args.external_evidence_root and not args.check_external_evidence:
        parser.error("--external-evidence-root requires --check-external-evidence.")
    try:
        root = ROOT.resolve()
        cards = read_cards({str(p.relative_to(root)): p.read_text() for p in (root / ROADMAP).glob("tasks-*.md")})
        validate_task_evidence_metadata(cards)
        if args.check_external_evidence:
            policy = decode((root / GOVERNANCE).read_text())
            external_artifact_count, external_evidence_failures, external_evidence_audit = \
                verify_external_task_artifacts(cards, args.external_evidence_root, policy=policy,
                                               return_report=True)
        else:
            external_artifact_count, external_evidence_failures, external_evidence_audit = None, None, None
            policy = decode((root / GOVERNANCE).read_text())
        old, positions = baseline(root)
        order, graph, missing, readiness, ancestors = validate(
            root, cards, policy, old, positions, required_sources(root), accepted_decisions(root),
            refresh=args.write, external_evidence_failures=external_evidence_failures,
            external_evidence_audit=external_evidence_audit)
        if args.write:
            write_cards(root, cards)
        check_views(root, render(cards, policy, order, graph, missing, readiness, ancestors), args.write)
        check_task_links(root, cards)
        impl, val, edges, waiting = counts(cards, graph, missing)
        obligations = lifecycle.definitions(cards)
        results = {"tasks":len(cards), "historical":sum(c.schedule["historical"] for c in cards.values()),
                   "done":sum(c.row["derived_done"] for c in cards.values()),
                   "mandatory_obligations":sum(o.required for o in obligations.values()),
                   "validation_receipts":len(policy["validation_evidence"]),
                   "split_acceptance_criteria":sum(len(t["criteria"]) for t in policy["acceptance_transfers"].values()),
                   "implementation":dict(impl), "validation":dict(val), "edges":dict(edges),
                   "requirements":len(policy["requirements"]), "terminal_ancestors":len(ancestors),
                   "unfinished_with_delivered_implementation_inputs":waiting,
                   "ready":[{"position":cards[k].schedule["position"],"task":k}
                            for k in order if readiness[k]["implementation"] == "READY"]}
        checkpoints = [{"task":key, "position":cards[key].schedule["position"], **cards[key].row["review_checkpoint"]}
                       for key in order if "review_checkpoint" in cards[key].row]
        if checkpoints:
            results["review_checkpoints"] = checkpoints
        if external_artifact_count is not None:
            results["verified_external_evidence_artifacts"] = external_artifact_count
            results["external_evidence_integrity"] = external_evidence_audit.as_json()
        if args.obligations:
            require(args.obligations in cards, f"Unknown issue {args.obligations}")
            evidence = lifecycle.evaluate(root, cards, old, obligations, policy["validation_evidence"],
                                          toolchain_transition=policy.get("toolchain_transition"))
            print(json.dumps([o.describe() | evidence[k].__dict__ for k, o in obligations.items()
                              if o.task == args.obligations], indent=2))
        elif args.json or args.check_external_evidence:
            print(json.dumps(results, indent=2))
        else:
            print(f"Roadmap OK: {len(cards)} tasks, {sum(edges.values()):,} staged edges, {results['requirements']} requirements, "
                  f"{results['historical']} frozen positions, {impl['READY']} READY, {len(ancestors)} terminal ancestors.")
        if external_evidence_failures:
            print(f"External evidence invalidated: {external_evidence_failures}", file=sys.stderr)
        if external_evidence_audit is not None and \
                external_evidence_audit.integrity_policy_result != "PASS":
            print("External evidence integrity policy failed", file=sys.stderr)
            return 1
        return 0
    except subprocess.CalledProcessError as exc:
        print(f"Roadmap check failed: repository input command exited {exc.returncode}", file=sys.stderr)
        return 1
    except (PlanError, KeyError, TypeError, AttributeError, OSError, json.JSONDecodeError) as exc:
        print(f"Roadmap check failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
