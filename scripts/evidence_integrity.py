"""Canonical external-artifact integrity and historical disposition checks.

Historical dispositions are exact audit records. They never convert a digest
mismatch into a verified artifact and never replace the roadmap lifecycle
evaluator used to select active qualification receipts.
"""

from collections import defaultdict
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat


SHA256 = re.compile(r"[0-9a-f]{64}")
DISPOSITION_ID = re.compile(r"[A-Z0-9][A-Z0-9-]{7,127}")
MAX_JSON_BYTES = 8 * 1024 * 1024
MAX_PRESERVED_FILE_BYTES = 256 * 1024 * 1024
MAX_PRESERVED_FILES = 256
MAX_PRESERVED_BUNDLE_BYTES = 512 * 1024 * 1024
OLD_INCIDENT_BUNDLE = "BST-CFG-0023-evidence-integrity-20261129T115504Z-e4c52f0b"
OLD_ANALYSIS_BUNDLE = "BST-CFG-0023-evidence-analysis-20261129T120321Z-e2a207ff"
PRESERVATION_BUNDLE_ID = "BST-CFG-0023-evidence-resolution-preservation-20261129T142558Z"
PRESERVATION_MANIFEST_SHA256 = "a84317201d583c17f8cb41d8c6656d5e92024ae811e59c97a255b14c8ed6814b"
PRESERVED_AUTHORIZATION_SHA256 = "febab78b8c1c25bec7709f6e370fd0bf83922c316bc5624c5f12423048bff51d"
PRESERVED_GOVERNANCE_SHA256 = "63940d4a0c9ca4a1985e25df2b5c97455985d9856d28b81294643e6ee5d91cb1"
PRESERVED_TASK_CATALOG_SHA256 = "1408ac3a3edede6b41dd41d97e225de2bb48ccd480ec2fb063e1bdd5d0915a32"
RECOVERY_REPORT_SHA256 = "d2f39d84e186ceab8f559538977cf9aac000744f8597c885f067a5fa7b9ab578"
INCIDENT_ID = OLD_INCIDENT_BUNDLE
APPROVAL_ID = "BST-CFG-0023-EXPLICIT-HISTORICAL-EVIDENCE-AUTH-20261129"
APPROVER = "Requesting user (recorded in supplied task attachment; identity not cryptographically authenticated)"
APPROVAL_STATEMENT = (
    "Explicit authorization applies only to the two listed BST-CFG-0023 generation-2 artifacts; "
    "original receipts and expected digests remain unchanged; no other artifact or future mismatch is authorized."
)
GENERATION_2_RECEIPT_ID = "BST-CFG-0023-20261129-CORRECTIVE-T01-T15"
GENERATION_3_RECEIPT_ID = "BST-CFG-0023-20261129-CORRECTIVE-FINAL-T01-T15"
PRESERVED_RECEIPT_SET = {
    "BST-CFG-0023-20261128-T01-T15",
    GENERATION_2_RECEIPT_ID,
    GENERATION_3_RECEIPT_ID,
}
AUTHORIZED_ARTIFACTS = {
    "focused-domain": {
        "path": "BST-CFG-0023/20261129-corrective/focused-domain.log",
        "expected": "070ef3e109a8c310a3b43ae3008fdab9ec8218468debdfec3d1e63d013ec2e4b",
        "observed": "f497dc39c523cc54728fccb5439bfb0607d9f117697d2fd217b10c24627d25af",
        "preserved_path": "receipt-artifacts/generation-2/BST-CFG-0023/20261129-corrective/focused-domain.log",
        "disposition_id": "BST-CFG-0023-G2-FOCUSED-DOMAIN-HISTORICALLY-COMPROMISED",
    },
    "domain-suite": {
        "path": "BST-CFG-0023/20261129-corrective/domain-suite.log",
        "expected": "5f82c3aae873a66965cb8e49796b3f97ca21fec255aa1ccbea2f6a95a94b94ad",
        "observed": "bc5971d867af1a4adda611b4aa3e6db8132b8e45f97df06076acfff199595917",
        "preserved_path": "receipt-artifacts/generation-2/BST-CFG-0023/20261129-corrective/domain-suite.log",
        "disposition_id": "BST-CFG-0023-G2-DOMAIN-SUITE-HISTORICALLY-COMPROMISED",
    },
}


class IntegrityError(ValueError):
    """The integrity registry or external evidence is invalid."""


def _portable_relative(value):
    if not isinstance(value, str) or not value or "\\" in value or "\x00" in value:
        return False
    parsed = PurePosixPath(value)
    return (not parsed.is_absolute() and str(parsed) == value
            and all(part not in {"", ".", ".."} for part in parsed.parts))


def _is_sha256(value):
    return isinstance(value, str) and SHA256.fullmatch(value) is not None


def _open_absolute_directory(path):
    path = Path(path)
    if not path.is_absolute():
        raise IntegrityError("integrity root must be an absolute path")
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    directory = getattr(os, "O_DIRECTORY", 0)
    if not nofollow or not directory:
        raise IntegrityError("descriptor-relative no-follow access is unavailable")
    flags = os.O_RDONLY | nofollow | directory
    descriptor = os.open(path.anchor, flags)
    try:
        for component in path.parts[1:]:
            child = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        if not stat.S_ISDIR(os.fstat(descriptor).st_mode):
            raise IntegrityError("integrity root is not a directory")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def _open_relative_file(root_fd, relative):
    if not _portable_relative(relative):
        raise IntegrityError("integrity artifact path is not a normalized relative path")
    parts = PurePosixPath(relative).parts
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    directory = getattr(os, "O_DIRECTORY", 0)
    if not nofollow or not directory:
        raise IntegrityError("descriptor-relative no-follow access is unavailable")
    flags = os.O_RDONLY | nofollow | directory
    parent = os.dup(root_fd)
    try:
        for component in parts[:-1]:
            child = os.open(component, flags, dir_fd=parent)
            os.close(parent)
            parent = child
        file_flags = os.O_RDONLY | nofollow | getattr(os, "O_NONBLOCK", 0)
        descriptor = os.open(parts[-1], file_flags, dir_fd=parent)
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode):
            os.close(descriptor)
            raise IntegrityError("integrity artifact is not a regular file")
        return descriptor
    finally:
        os.close(parent)


def _signature(metadata):
    return (metadata.st_dev, metadata.st_ino, metadata.st_mode, metadata.st_size,
            getattr(metadata, "st_mtime_ns", metadata.st_mtime))


def _hash_descriptor(descriptor, *, maximum=None, require_single_link=False):
    before = os.fstat(descriptor)
    if not stat.S_ISREG(before.st_mode):
        raise IntegrityError("integrity artifact is not a regular file")
    if require_single_link and before.st_nlink != 1:
        raise IntegrityError("preserved evidence artifact has an unaccounted hard-link alias")
    if maximum is not None and before.st_size > maximum:
        raise IntegrityError("preservation record exceeds the bounded verification size")
    os.lseek(descriptor, 0, os.SEEK_SET)
    digest = hashlib.sha256()
    size = 0
    while True:
        block = os.read(descriptor, 1024 * 1024)
        if not block:
            break
        size += len(block)
        if maximum is not None and size > maximum:
            raise IntegrityError("preservation record exceeds the bounded verification size")
        digest.update(block)
    after = os.fstat(descriptor)
    if _signature(before) != _signature(after) or size != after.st_size:
        raise IntegrityError("integrity artifact changed while being verified")
    return digest.hexdigest(), size


def _read_json(root_fd, relative):
    descriptor = _open_relative_file(root_fd, relative)
    try:
        digest, size = _hash_descriptor(descriptor, maximum=MAX_JSON_BYTES, require_single_link=True)
        os.lseek(descriptor, 0, os.SEEK_SET)
        data = bytearray()
        while len(data) <= MAX_JSON_BYTES:
            block = os.read(descriptor, min(1024 * 1024, MAX_JSON_BYTES + 1 - len(data)))
            if not block:
                break
            data.extend(block)
        if len(data) != size:
            raise IntegrityError("preservation JSON changed while being read")
        return json.loads(data), digest, size
    finally:
        os.close(descriptor)


def _hash_relative(root_fd, relative, *, require_single_link=False):
    descriptor = _open_relative_file(root_fd, relative)
    try:
        return _hash_descriptor(descriptor, maximum=MAX_PRESERVED_FILE_BYTES,
                                require_single_link=require_single_link)
    finally:
        os.close(descriptor)


def _receipt_index(cards, policy):
    evidence = {}
    records = {}
    for task_id, card in cards.items():
        task_records = [*card.row.get("implementation_and_validation_evidence", []),
                        *card.row.get("toolchain_transition_evidence", [])]
        for record in task_records:
            evidence[(task_id, record.get("evidence_id"))] = record
    for policy_key, receipt in policy.get("validation_evidence", {}).items():
        evidence_id = receipt.get("evidence_id")
        task_id = receipt.get("owner")
        if isinstance(evidence_id, str) and isinstance(task_id, str):
            generations = {claim.get("generation") for claim in receipt.get("claims", [])}
            records[(task_id, evidence_id)] = {
                "policy_key": policy_key,
                "receipt": receipt,
                "generation": next(iter(generations)) if len(generations) == 1 else None,
            }
    return evidence, records


def _artifact_identity(task_id, receipt_id, generation, artifact):
    return (task_id, receipt_id, generation, artifact.get("id"), artifact.get("path"), artifact.get("sha256"))


def _scope_identity(entry):
    return (entry.get("task_id"), entry.get("receipt_id"), entry.get("receipt_generation"),
            entry.get("artifact_id"), entry.get("artifact_path"), entry.get("original_expected_sha256"),
            entry.get("observed_sha256"), entry.get("disposition_id", entry.get("id")))


def _disposition_identity(disposition):
    return (disposition.get("task_id"), disposition.get("receipt_id"),
            disposition.get("receipt_generation"), disposition.get("artifact_id"),
            disposition.get("artifact_path"), disposition.get("original_expected_sha256"),
            disposition.get("observed_sha256"), disposition.get("id"))


@dataclass
class RegistryValidation:
    errors: list = field(default_factory=list)
    artifact_results: dict = field(default_factory=dict, repr=False)
    disposition_errors: dict = field(default_factory=dict)
    approvals_errors: list = field(default_factory=list)
    by_artifact: dict = field(default_factory=dict)
    by_id: dict = field(default_factory=dict)
    receipt_index: dict = field(default_factory=dict)
    evidence_index: dict = field(default_factory=dict)
    lifecycle_invalidations: dict = field(default_factory=dict)


def _toolchain_successor(task_id, record, policy):
    """Recognize only the authorized, independently scoped successor to the preserved incident receipt."""
    if task_id != "BST-CFG-0023" or not isinstance(record, dict):
        return None
    transition = policy.get("toolchain_transition", {})
    history = transition.get("previous", [])
    replacements = record.get("replaces_selected_receipts", {})
    receipt_ids = record.get("receipt_ids", [])
    artifacts = record.get("external_artifacts", [])
    receipts = policy.get("validation_evidence", {})
    if (not isinstance(history, list) or not isinstance(replacements, dict)
            or len(replacements) != 1 or not isinstance(receipt_ids, list) or len(receipt_ids) != 1
            or not isinstance(artifacts, list) or not any(a.get("id") == receipt_ids[0] for a in artifacts)):
        return None
    obligation, previous = next(iter(replacements.items()))
    if obligation not in {"BST-CFG-0023/T01", "BST-CFG-0023/T15"}:
        return None
    original_key = "bst-cfg-0023-20261129-corrective-final"
    receipt = receipts.get(receipt_ids[0], {})
    prior = receipts.get(previous, {})
    original_claims = {c.get("obligation"): c for c in receipts.get(original_key, {}).get("claims", [])}
    claims = receipt.get("claims", [])
    generations = {}
    for epoch in [*history, transition]:
        if (not isinstance(epoch, dict) or not epoch.get("authorization")
                or not _is_sha256(epoch.get("pin_sha256"))):
            return None
        floors = epoch.get("first_generation")
        if not isinstance(floors, dict):
            return None
        if obligation not in floors:
            continue
        floor = floors[obligation]
        if type(floor) is not int or floor <= max(generations, default=3):
            return None
        generations[floor] = epoch["pin_sha256"]
    if not generations or len(claims) != 1:
        return None
    claim = claims[0]
    generation = claim.get("generation")
    if type(generation) is not int or generation < min(generations):
        return None
    if generation == min(generations):
        if previous != original_key:
            return None
    else:
        prior_claims = prior.get("claims", [])
        prior_pin = generations[max(floor for floor in generations if floor < generation)]
        if (len(prior_claims) != 1 or prior.get("owner") != task_id or prior.get("kind") != "execution"
                or prior.get("result") != "PASS" or prior_claims[0].get("obligation") != obligation
                or prior_claims[0].get("generation") != generation - 1
                or prior.get("environment", {}).get("toolchain_sha256") != prior_pin):
            return None
    pin = generations[max(floor for floor in generations if floor <= generation)]
    if (receipt.get("kind") != "execution" or receipt.get("owner") != task_id or receipt.get("result") != "PASS"
            or receipt.get("evidence_id") != record.get("evidence_id")
            or receipt.get("environment", {}).get("toolchain_sha256") != pin
            or claim.get("obligation") != obligation or claim.get("requires") != {}
            or claim.get("scope") != original_claims.get(obligation, {}).get("scope")):
        return None
    return obligation, receipt_ids[0]


def _valid_transition_chain(task_id, records, policy):
    if not isinstance(records, list):
        return False
    original = "bst-cfg-0023-20261129-corrective-final"
    previous = {"BST-CFG-0023/T01": original, "BST-CFG-0023/T15": original}
    seen_bindings = set()
    for record in records:
        successor = _toolchain_successor(task_id, record, policy)
        if successor is None:
            return False
        obligation, receipt_id = successor
        if record["replaces_selected_receipts"][obligation] != previous[obligation]:
            return False
        # The two original transition records and every subsequent observation
        # retain independent artifact paths for their specific claim.
        paths = {a["path"] for a in record["external_artifacts"] if _portable_relative(a.get("path"))}
        if len(paths) != len(record["external_artifacts"]) or seen_bindings.intersection(paths):
            return False
        seen_bindings.update(paths)
        previous[obligation] = receipt_id
    return all(receipt_id != original for receipt_id in previous.values())


def validate_registry(cards, policy):
    """Validate exact identities and approval scope without trusting disk bytes."""
    result = RegistryValidation()
    registry = policy.get("historical_evidence_integrity")
    if registry is None:
        return result
    if (not isinstance(registry, dict) or registry.get("version") != 1
            or set(registry) != {"version", "approvals", "dispositions"}):
        result.errors.append("historical_evidence_integrity: unsupported registry schema")
        return result
    approvals = registry.get("approvals")
    dispositions = registry.get("dispositions")
    if not isinstance(approvals, list) or not isinstance(dispositions, list):
        result.errors.append("historical_evidence_integrity: approvals and dispositions must be lists")
        return result
    # This authorization is incident-specific. Adding another JSON exception
    # cannot authorize a future mismatch; that needs a separate review and code change.
    if len(approvals) != 1 or len(dispositions) != len(AUTHORIZED_ARTIFACTS):
        result.errors.append("historical_evidence_integrity: registry exceeds the two-artifact authorization")
    for task_id, card in cards.items():
        extra = card.row.get("toolchain_transition_evidence", [])
        if extra and not _valid_transition_chain(task_id, extra, policy):
            result.errors.append(f"{task_id}: invalid toolchain transition evidence")
    evidence_index, receipt_index = _receipt_index(cards, policy)
    result.evidence_index = evidence_index
    result.receipt_index = receipt_index

    receipt_artifacts = {}
    for (task_id, receipt_id), record in evidence_index.items():
        receipt_meta = receipt_index.get((task_id, receipt_id))
        if not receipt_meta:
            continue
        generation = receipt_meta["generation"]
        for artifact in record.get("external_artifacts", []):
            key = _artifact_identity(task_id, receipt_id, generation, artifact)
            receipt_artifacts.setdefault(key, []).append((record, artifact))

    approval_by_id = {}
    for index, approval in enumerate(approvals):
        if not isinstance(approval, dict):
            result.approvals_errors.append(f"approval[{index}]: approval must be an object")
            continue
        approval_id = approval.get("id")
        if not isinstance(approval_id, str) or not DISPOSITION_ID.fullmatch(approval_id):
            result.approvals_errors.append(f"approval[{index}]: invalid approval reference")
            continue
        if approval_id in approval_by_id:
            result.approvals_errors.append(f"{approval_id}: duplicate approval reference")
            continue
        approval_by_id[approval_id] = approval

    disposition_ids = set()
    disposition_keys = set()
    used_approval_scopes = defaultdict(list)
    for index, disposition in enumerate(dispositions):
        if not isinstance(disposition, dict):
            result.errors.append(f"disposition[{index}]: disposition must be an object")
            result.disposition_errors[f"invalid-{index}"] = "disposition must be an object"
            continue
        disposition_id = disposition.get("id")
        label = disposition_id if isinstance(disposition_id, str) else f"disposition[{index}]"
        if not isinstance(disposition_id, str) or not DISPOSITION_ID.fullmatch(disposition_id):
            result.disposition_errors[label] = "invalid disposition identity"
        elif disposition_id in disposition_ids:
            result.disposition_errors[label] = "duplicate disposition identity"
        if isinstance(disposition_id, str):
            disposition_ids.add(disposition_id)

        identity = _disposition_identity(disposition)
        task_id, receipt_id, generation, artifact_id, path, expected, observed, _ = identity
        valid = True
        if (not isinstance(task_id, str) or task_id not in cards
                or not isinstance(receipt_id, str) or not isinstance(generation, int)
                or isinstance(generation, bool) or not isinstance(artifact_id, str)
                or not _portable_relative(path) or not _is_sha256(expected)
                or not _is_sha256(observed) or expected == observed):
            result.disposition_errors.setdefault(label, "invalid exact artifact identity or digest fields")
            valid = False
        authorized = AUTHORIZED_ARTIFACTS.get(artifact_id) if isinstance(artifact_id, str) else None
        if (authorized is None or task_id != "BST-CFG-0023"
                or receipt_id != GENERATION_2_RECEIPT_ID or generation != 2
                or path != (authorized or {}).get("path")
                or expected != (authorized or {}).get("expected")
                or observed != (authorized or {}).get("observed")
                or disposition_id != (authorized or {}).get("disposition_id")):
            result.disposition_errors.setdefault(label, "disposition is outside the exact approved artifact scope")
            valid = False
        receipt_meta = receipt_index.get((task_id, receipt_id)) if valid else None
        if not receipt_meta or receipt_meta["generation"] != generation:
            result.disposition_errors.setdefault(label, "unknown task receipt or mismatched generation")
            valid = False
        matches = receipt_artifacts.get((task_id, receipt_id, generation, artifact_id, path, expected), []) if valid else []
        if len(matches) != 1:
            result.disposition_errors.setdefault(label, "artifact identity does not match exactly one canonical reference")
            valid = False
        if not isinstance(disposition.get("status"), str) or disposition.get("status") not in {
                "ACTIVE", "CLOSED_EXACT_RECOVERY"}:
            result.disposition_errors.setdefault(label, "invalid disposition lifecycle status")
            valid = False
        if disposition.get("incident_id") != INCIDENT_ID:
            result.disposition_errors.setdefault(label, "missing incident identity")
            valid = False
        preservation = disposition.get("preservation")
        if not isinstance(preservation, dict):
            result.disposition_errors.setdefault(label, "missing preservation binding")
            valid = False
        else:
            bundle_id = preservation.get("bundle_id")
            manifest_path = preservation.get("manifest_path")
            if (bundle_id != PRESERVATION_BUNDLE_ID
                    or manifest_path != f"{bundle_id}/preservation-manifest.json"
                    or preservation.get("manifest_sha256") != PRESERVATION_MANIFEST_SHA256
                    or not _portable_relative(preservation.get("artifact_path"))
                    or preservation.get("artifact_path") != (authorized or {}).get("preserved_path")
                    or preservation.get("artifact_sha256") != observed
                    or preservation.get("authorization_sha256") != PRESERVED_AUTHORIZATION_SHA256):
                result.disposition_errors.setdefault(label, "invalid bounded preservation reference")
                valid = False
        recovery = disposition.get("recovery")
        if (not isinstance(recovery, dict)
                or recovery.get("evidence_path") != "prior-analysis/historical-recovery-results-final.json"
                or recovery.get("evidence_sha256") != RECOVERY_REPORT_SHA256
                or recovery.get("outcome") != "original-bytes-not-recovered"
                or recovery.get("cause") != "unknown"):
            result.disposition_errors.setdefault(label, "invalid recovery investigation binding")
            valid = False
        approval_id = disposition.get("approval_id")
        if not isinstance(approval_id, str) or approval_id not in approval_by_id:
            result.disposition_errors.setdefault(label, "missing or unknown approval reference")
            valid = False
        else:
            used_approval_scopes[approval_id].append(disposition)
        replacement = disposition.get("replacement_qualification")
        if (not isinstance(replacement, dict)
                or replacement.get("receipt_id") == receipt_id
                or not isinstance(replacement.get("receipt_id"), str)
                or replacement.get("receipt_id") != GENERATION_3_RECEIPT_ID
                or not isinstance(replacement.get("receipt_generation"), int)
                or isinstance(replacement.get("receipt_generation"), bool)
                or replacement.get("receipt_generation") != 3
                or not isinstance(replacement.get("obligations"), list)
                or not replacement.get("obligations")
                or any(not isinstance(item, str) for item in replacement.get("obligations", []))
                or set(replacement.get("obligations", [])) != {
                    "BST-CFG-0023/T01", "BST-CFG-0023/T15"}
                or len(replacement["obligations"]) != len(set(replacement["obligations"]))):
            result.disposition_errors.setdefault(label, "invalid independent replacement qualification binding")
            valid = False
        else:
            replacement_meta = receipt_index.get((task_id, replacement["receipt_id"]))
            if (not replacement_meta or replacement_meta["generation"] != replacement["receipt_generation"]
                    or replacement_meta["receipt"].get("result") != "PASS"):
                result.disposition_errors.setdefault(label, "replacement receipt is unavailable or not a passing task receipt")
                valid = False
            elif any(claim.get("obligation") not in replacement["obligations"]
                     and claim.get("generation") == replacement["receipt_generation"]
                     for claim in replacement_meta["receipt"].get("claims", [])):
                result.disposition_errors.setdefault(label, "replacement scope does not bind its exact receipt obligations")
                valid = False
            elif any(claim.get("requires") for claim in replacement_meta["receipt"].get("claims", [])
                     if claim.get("obligation") in replacement["obligations"]):
                result.disposition_errors.setdefault(label, "replacement qualification is not independent")
                valid = False
        if disposition.get("status") == "CLOSED_EXACT_RECOVERY":
            if (not isinstance(recovery, dict)
                    or recovery.get("outcome") != "exact-original-bytes-recovered"
                    or recovery.get("recovered_artifact_sha256") != expected):
                result.disposition_errors.setdefault(label, "closed disposition lacks exact original-byte recovery")
                valid = False
        key = (task_id, receipt_id, generation, artifact_id, path, expected) if valid else None
        if key is not None and key in disposition_keys:
            result.disposition_errors.setdefault(label, "conflicting or duplicate disposition for exact artifact")
            valid = False
        if key is not None:
            disposition_keys.add(key)
        if valid and label not in result.disposition_errors:
            result.by_artifact[key] = disposition
            result.by_id[disposition_id] = disposition

    # Approval source and exact scope are bound to the same sealed preservation bundle.
    referenced_approval_ids = {d.get("approval_id") for d in dispositions
                               if isinstance(d, dict) and isinstance(d.get("approval_id"), str)}
    for approval_id, approval in approval_by_id.items():
        scope = approval.get("scope")
        source = approval.get("authorization_source")
        manifest = approval.get("preservation_manifest")
        if approval_id not in referenced_approval_ids:
            result.approvals_errors.append(f"{approval_id}: unused approval record")
        if (approval.get("kind") != "explicit-user-authorization"
                or approval.get("approver") != APPROVER
                or approval.get("statement") != APPROVAL_STATEMENT
                or approval.get("cryptographic_signature") is not None):
            result.approvals_errors.append(f"{approval_id}: approval source or trust boundary is invalid")
        if (approval_id != APPROVAL_ID or not isinstance(source, dict)
                or source.get("path") != "approval/source-request.txt"
                or source.get("sha256") != PRESERVED_AUTHORIZATION_SHA256):
            result.approvals_errors.append(f"{approval_id}: authorization source is not content-bound")
        if (not isinstance(manifest, dict)
                or not isinstance(manifest.get("bundle_id"), str)
                or manifest["bundle_id"] != PRESERVATION_BUNDLE_ID
                or manifest.get("path") != f"{manifest.get('bundle_id')}/preservation-manifest.json"
                or manifest.get("sha256") != PRESERVATION_MANIFEST_SHA256):
            result.approvals_errors.append(f"{approval_id}: approval preservation manifest is invalid")
        expected_scope = [_scope_identity(d) for d in used_approval_scopes.get(approval_id, [])]
        scope_fields = ("task_id", "receipt_id", "receipt_generation", "artifact_id", "artifact_path",
                        "original_expected_sha256", "observed_sha256", "disposition_id")
        scope_is_well_typed = isinstance(scope, list) and all(
            isinstance(item, dict)
            and all(isinstance(item.get(field), str) for field in scope_fields if field != "receipt_generation")
            and isinstance(item.get("receipt_generation"), int)
            and not isinstance(item.get("receipt_generation"), bool)
            for item in scope
        )
        actual_scope = [_scope_identity(item) for item in scope] if scope_is_well_typed else []
        if (not scope_is_well_typed or len(scope) != len(expected_scope)
                or set(actual_scope) != set(expected_scope)):
            result.approvals_errors.append(f"{approval_id}: authorization scope does not exactly match dispositions")
        for disposition in used_approval_scopes.get(approval_id, []):
            if (not isinstance(manifest, dict) or not isinstance(disposition.get("preservation"), dict)
                    or disposition["preservation"].get("bundle_id") != manifest.get("bundle_id")
                    or disposition["preservation"].get("manifest_path") != manifest.get("path")
                    or disposition["preservation"].get("manifest_sha256") != manifest.get("sha256")
                    or not isinstance(source, dict)
                    or not isinstance(disposition.get("preservation"), dict)
                    or disposition["preservation"].get("authorization_sha256") != source.get("sha256")):
                result.approvals_errors.append(f"{approval_id}: disposition is outside approval preservation scope")
                break

    for approval_id, members in used_approval_scopes.items():
        if len(members) != len(used_approval_scopes[approval_id]):
            result.approvals_errors.append(f"{approval_id}: reused approval scope conflict")
    if result.approvals_errors:
        for approval_id, members in used_approval_scopes.items():
            for disposition in members:
                label = disposition.get("id", "unknown-disposition")
                result.disposition_errors.setdefault(label, "approval record failed exact scope validation")

    for label, message in result.disposition_errors.items():
        result.errors.append(f"{label}: {message}")

    # Even a checker invocation that cannot read the external volume must not
    # let an explicitly compromised historical receipt act as current evidence.
    for disposition in result.by_artifact.values():
        if disposition.get("status") == "ACTIVE":
            receipt_meta = receipt_index[(disposition["task_id"], disposition["receipt_id"])]
            evidence_id = receipt_meta["receipt"].get("evidence_id")
            result.lifecycle_invalidations[evidence_id] = (
                f"historically compromised artifact {disposition['artifact_id']} is not active qualification evidence"
            )

    return result


@dataclass
class EvidenceAudit:
    artifact_references: int = 0
    unique_artifact_paths: int = 0
    digest_verified: int = 0
    historically_compromised: int = 0
    missing_artifacts: int = 0
    unresolved_digest_mismatches: int = 0
    invalid_dispositions: int = 0
    invalid_approvals: int = 0
    compromised_active_qualification: int = 0
    integrity_policy_result: str = "FAIL"
    historical_byte_recovery: str = "INCOMPLETE"
    current_qualification_valid: bool = False
    failures_by_evidence: dict = field(default_factory=dict)
    lifecycle_invalidations: dict = field(default_factory=dict)
    classifications: list = field(default_factory=list)
    invalid_disposition_ids: list = field(default_factory=list)
    invalid_approval_ids: list = field(default_factory=list)
    replacement_details: list = field(default_factory=list)
    errors: list = field(default_factory=list)

    def as_json(self):
        classification_counts = defaultdict(int)
        for item in self.classifications:
            classification_counts[item["classification"]] += 1
        return {
            "artifact_references": self.artifact_references,
            "unique_artifact_paths": self.unique_artifact_paths,
            "digest_verified": self.digest_verified,
            "historically_compromised": self.historically_compromised,
            "missing_artifacts": self.missing_artifacts,
            "unresolved_digest_mismatches": self.unresolved_digest_mismatches,
            "invalid_dispositions": self.invalid_dispositions,
            "invalid_approvals": self.invalid_approvals,
            "compromised_active_qualification": self.compromised_active_qualification,
            "integrity_policy_result": self.integrity_policy_result,
            "historical_byte_recovery": self.historical_byte_recovery,
            "current_qualification_valid": self.current_qualification_valid,
            "failures_by_evidence": self.failures_by_evidence,
            "lifecycle_invalidations": self.lifecycle_invalidations,
            "errors": self.errors,
            "invalid_disposition_ids": sorted(set(self.invalid_disposition_ids)),
            "invalid_approval_ids": sorted(set(self.invalid_approval_ids)),
            "replacement_details": self.replacement_details,
            "classification_counts": dict(sorted(classification_counts.items())),
        }


def _read_external_hash(root, relative):
    if not _portable_relative(relative):
        raise IntegrityError("external artifact path is not portable")
    resolved_root = Path(root).expanduser().resolve(strict=True)
    resolved_path = (resolved_root / PurePosixPath(relative)).resolve(strict=True)
    if not resolved_path.is_relative_to(resolved_root):
        raise IntegrityError("external artifact escapes its configured root")
    descriptor = _open_absolute_directory(resolved_root)
    try:
        # Preserve established in-root symlinked build outputs while opening the
        # already-confined resolved target from the root descriptor.
        resolved_relative = resolved_path.relative_to(resolved_root).as_posix()
        file_descriptor = _open_relative_file(descriptor, resolved_relative)
        try:
            return _hash_descriptor(file_descriptor)
        finally:
            os.close(file_descriptor)
    finally:
        os.close(descriptor)


def _verify_preservation_bundle(incident_root_fd, preservation, incident_id, cache):
    bundle_id = preservation["bundle_id"]
    key = (bundle_id, preservation["manifest_sha256"])
    if key in cache:
        return cache[key]
    if bundle_id != PRESERVATION_BUNDLE_ID:
        raise IntegrityError("preservation bundle is outside the authorized incident boundary")
    manifest_path = f"{bundle_id}/preservation-manifest.json"
    if preservation.get("manifest_path") != manifest_path:
        raise IntegrityError("preservation manifest path does not match its bundle identity")
    manifest, digest, _ = _read_json(incident_root_fd, manifest_path)
    if digest != preservation["manifest_sha256"]:
        raise IntegrityError("preservation manifest digest mismatch")
    sidecar, _, _ = _read_json_text(incident_root_fd, f"{bundle_id}/preservation-manifest.sha256")
    checksum_fields = sidecar.split()
    if not checksum_fields or checksum_fields[0] != digest:
        raise IntegrityError("preservation manifest checksum sidecar mismatch")
    if (manifest.get("schema") != "bystore-evidence-preservation-v1"
            or manifest.get("bundle_id") != bundle_id or manifest.get("incident_id") != incident_id):
        raise IntegrityError("preservation manifest identity does not match disposition")
    files = manifest.get("files")
    if not isinstance(files, list) or len(files) > MAX_PRESERVED_FILES:
        raise IntegrityError("preservation manifest has no artifact inventory")
    file_index = {}
    total_size = 0
    bundle_fd = _open_relative_directory(incident_root_fd, bundle_id)
    try:
        for entry in files:
            if not isinstance(entry, dict) or not _portable_relative(entry.get("path")):
                raise IntegrityError("preservation manifest contains an invalid path")
            relative = entry["path"]
            if relative in file_index or not SHA256.fullmatch(entry.get("sha256", "")):
                raise IntegrityError("preservation manifest contains duplicate or invalid artifact metadata")
            actual, size = _hash_relative(bundle_fd, relative, require_single_link=True)
            if actual != entry["sha256"] or size != entry.get("size"):
                raise IntegrityError(f"preserved artifact integrity failure at {relative}")
            total_size += size
            if total_size > MAX_PRESERVED_BUNDLE_BYTES:
                raise IntegrityError("preservation bundle exceeds the bounded verification budget")
            file_index[relative] = entry
        for required_path, required_digest in (
                ("pre-change-repository/docs/roadmap/plan-governance.json", PRESERVED_GOVERNANCE_SHA256),
                ("pre-change-repository/docs/roadmap/tasks-039-079.md", PRESERVED_TASK_CATALOG_SHA256),
                ("approval/source-request.txt", PRESERVED_AUTHORIZATION_SHA256),
                ("prior-analysis/historical-recovery-results-final.json", RECOVERY_REPORT_SHA256)):
            if required_path not in file_index or file_index[required_path]["sha256"] != required_digest:
                raise IntegrityError(f"preservation manifest is missing its required audit input: {required_path}")
        expected_previous = {
            OLD_INCIDENT_BUNDLE: ("prior-incident/incident-manifest.json",
                                  "5330d74217f18881ec4ec4c082ad8f7a72f781f27dc69f0bc697d8c54309fd1c"),
            OLD_ANALYSIS_BUNDLE: ("prior-analysis/analysis-manifest.json",
                                  "3b7e7a7e7c9f45f2ce90aaf7c9a92635debdfa61ea591ae5ae1b39ebc431208a"),
        }
        previous = manifest.get("prior_bundles")
        if not isinstance(previous, list) or {item.get("bundle_id") for item in previous if isinstance(item, dict)} != set(expected_previous):
            raise IntegrityError("preservation manifest does not bind both original incident bundles")
        for item in previous:
            expected_path, expected_hash = expected_previous[item["bundle_id"]]
            if item.get("manifest") != expected_path or item.get("manifest_sha256") != expected_hash:
                raise IntegrityError("original incident bundle identity changed")
            nested, nested_hash, _ = _read_json(bundle_fd, expected_path)
            if nested_hash != expected_hash:
                raise IntegrityError("copied original incident manifest digest mismatch")
            nested_files = nested.get("files")
            if not isinstance(nested_files, list) or len(nested_files) != item.get("files"):
                raise IntegrityError("copied original incident manifest inventory differs")
            prefix = "prior-incident/" if item["bundle_id"] == OLD_INCIDENT_BUNDLE else "prior-analysis/"
            for nested_entry in nested_files:
                if not isinstance(nested_entry, dict) or not _portable_relative(nested_entry.get("path")):
                    raise IntegrityError("copied original incident manifest has an invalid path")
                copy_path = prefix + nested_entry["path"]
                if copy_path not in file_index or file_index[copy_path]["sha256"] != nested_entry.get("sha256"):
                    raise IntegrityError("original incident artifact is not bound by the new preservation record")
        cache[key] = (manifest, file_index, bundle_fd)
        return cache[key]
    except BaseException:
        os.close(bundle_fd)
        raise


def _open_relative_directory(root_fd, relative):
    if not _portable_relative(relative):
        raise IntegrityError("incident bundle path is not normalized")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_DIRECTORY", 0)
    descriptor = os.dup(root_fd)
    try:
        for component in PurePosixPath(relative).parts:
            child = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def _read_json_text(root_fd, relative):
    descriptor = _open_relative_file(root_fd, relative)
    try:
        _, size = _hash_descriptor(descriptor, maximum=1024)
        os.lseek(descriptor, 0, os.SEEK_SET)
        raw = os.read(descriptor, 1025)
        if len(raw) != size:
            raise IntegrityError("preservation checksum sidecar changed while being read")
        return raw.decode("utf-8"), hashlib.sha256(raw).hexdigest(), size
    finally:
        os.close(descriptor)


def _read_text(root_fd, relative, *, maximum=MAX_JSON_BYTES):
    descriptor = _open_relative_file(root_fd, relative)
    try:
        _, size = _hash_descriptor(descriptor, maximum=maximum, require_single_link=True)
        os.lseek(descriptor, 0, os.SEEK_SET)
        chunks = bytearray()
        while len(chunks) <= maximum:
            block = os.read(descriptor, min(1024 * 1024, maximum + 1 - len(chunks)))
            if not block:
                break
            chunks.extend(block)
        if len(chunks) != size:
            raise IntegrityError("preserved record changed while being read")
        return chunks.decode("utf-8")
    finally:
        os.close(descriptor)


def _validate_preserved_original_records(bundle_fd, cards, policy):
    preserved_policy, policy_digest, _ = _read_json(
        bundle_fd, "pre-change-repository/docs/roadmap/plan-governance.json")
    if policy_digest != PRESERVED_GOVERNANCE_SHA256:
        raise IntegrityError("pre-change governance snapshot digest mismatch")
    receipt_keys = {
        "bst-cfg-0023-20261128-local": "BST-CFG-0023-20261128-T01-T15",
        "bst-cfg-0023-20261129-corrective": GENERATION_2_RECEIPT_ID,
        "bst-cfg-0023-20261129-corrective-final": GENERATION_3_RECEIPT_ID,
    }
    before = preserved_policy.get("validation_evidence", {})
    current = policy.get("validation_evidence", {})
    for key, evidence_id in receipt_keys.items():
        if (key not in before or key not in current
                or before[key] != current[key]
                or before[key].get("evidence_id") != evidence_id):
            raise IntegrityError("original validation receipt changed after its preservation snapshot")

    catalog_path = "pre-change-repository/docs/roadmap/tasks-039-079.md"
    catalog = _read_text(bundle_fd, catalog_path, maximum=4 * 1024 * 1024)
    if hashlib.sha256(catalog.encode("utf-8")).hexdigest() != PRESERVED_TASK_CATALOG_SHA256:
        raise IntegrityError("pre-change task catalog digest mismatch")
    heading = re.search(r"^#### BST-CFG-0023 — [^\n]+$", catalog, re.M)
    if heading is None:
        raise IntegrityError("pre-change task record is unavailable")
    block = re.search(r"^```yaml[ \t]*\n(\{.*?\})[ \t\n]*^```[ \t]*$", catalog[heading.end():], re.M | re.S)
    if block is None:
        raise IntegrityError("pre-change task record cannot be decoded")
    original_row = json.loads(block[1])
    current_row = cards.get("BST-CFG-0023")
    if current_row is None or original_row.get("implementation_and_validation_evidence") != \
            current_row.row.get("implementation_and_validation_evidence"):
        raise IntegrityError("original task evidence identities or artifact digests changed")
    preserved_ids = {record.get("evidence_id") for record in
                     original_row.get("implementation_and_validation_evidence", [])}
    if preserved_ids != PRESERVED_RECEIPT_SET:
        raise IntegrityError("pre-change task evidence inventory does not match preserved receipt identities")


def _validate_disposition_preservation(disposition, approval, incident_root_fd, cache, cards, policy):
    preservation = disposition["preservation"]
    manifest, files, bundle_fd = _verify_preservation_bundle(
        incident_root_fd, preservation, disposition["incident_id"], cache)
    _validate_preserved_original_records(bundle_fd, cards, policy)
    artifact_path = preservation["artifact_path"]
    matching = [entry for entry in manifest["receipt_artifacts"]
                if entry.get("receipt_id") == disposition["receipt_id"]
                and entry.get("receipt_generation") == disposition["receipt_generation"]
                and entry.get("task_id") == disposition["task_id"]
                and entry.get("artifact_id") == disposition["artifact_id"]
                and entry.get("artifact_path") == disposition["artifact_path"]
                and entry.get("original_expected_sha256") == disposition["original_expected_sha256"]
                and entry.get("observed_sha256") == disposition["observed_sha256"]
                and entry.get("preserved_path") == artifact_path]
    if len(matching) != 1 or artifact_path not in files:
        raise IntegrityError("preservation record does not contain the exact compromised artifact identity")
    actual, size = _hash_relative(bundle_fd, artifact_path, require_single_link=True)
    if actual != disposition["observed_sha256"] or actual != preservation["artifact_sha256"]:
        raise IntegrityError("preserved compromised artifact digest mismatch")
    recovery = disposition["recovery"]
    recovery_path = "prior-analysis/historical-recovery-results-final.json"
    if recovery["evidence_path"] != recovery_path or recovery_path not in files:
        raise IntegrityError("recovery investigation is not in the preserved analysis bundle")
    recovery_hash, _ = _hash_relative(bundle_fd, recovery_path, require_single_link=True)
    if recovery_hash != recovery["evidence_sha256"]:
        raise IntegrityError("recovery investigation digest mismatch")
    recovery_data, _, _ = _read_json(bundle_fd, recovery_path)
    candidates = [item for item in recovery_data.get("affected_artifacts", [])
                  if item.get("task_id") == disposition["task_id"]
                  and item.get("receipt_id") == disposition["receipt_id"]
                  and item.get("generation") == disposition["receipt_generation"]
                  and item.get("artifact_id") == disposition["artifact_id"]
                  and item.get("relative_path") == disposition["artifact_path"]]
    if len(candidates) != 1:
        raise IntegrityError("recovery report does not bind the exact artifact reference")
    candidate = candidates[0]
    if (candidate.get("expected_sha256") != disposition["original_expected_sha256"]
            or candidate.get("observed_sha256") != disposition["observed_sha256"]
            or (disposition["status"] == "ACTIVE"
                and candidate.get("exact_byte_recovery") != "not found in searched authorized sources")):
        raise IntegrityError("recovery report conflicts with the disposition")
    authorization = manifest.get("authorization_source", {})
    source = approval.get("authorization_source", {})
    if (authorization.get("path") != source.get("path")
            or authorization.get("sha256") != source.get("sha256")
            or source.get("path") != "approval/source-request.txt"
            or source.get("sha256") != approval.get("authorization_source", {}).get("sha256")
            or source["path"] not in files):
        raise IntegrityError("explicit authorization source is not independently preserved")
    source_hash, _ = _hash_relative(bundle_fd, source["path"], require_single_link=True)
    if source_hash != source["sha256"]:
        raise IntegrityError("explicit authorization source digest mismatch")
    if (approval.get("preservation_manifest", {}).get("bundle_id") != preservation["bundle_id"]
            or approval.get("preservation_manifest", {}).get("sha256") != preservation["manifest_sha256"]):
        raise IntegrityError("approval is not bound to the same preservation manifest")
    return candidate, size


def audit_external_evidence(cards, policy, explicit_root=None, environ=None, lifecycle_results=None):
    environment = os.environ if environ is None else environ
    report = EvidenceAudit()
    registry = validate_registry(cards, policy)
    report.lifecycle_invalidations.update(registry.lifecycle_invalidations)
    report.invalid_disposition_ids.extend(registry.disposition_errors)
    report.invalid_approval_ids.extend(error.split(":", 1)[0] for error in registry.approvals_errors)
    report.invalid_dispositions = len(registry.disposition_errors)
    report.invalid_approvals = len(registry.approvals_errors)
    report.errors = list(registry.errors)
    records = [(card.id, record) for card in cards.values()
               for record in [*card.row.get("implementation_and_validation_evidence", []),
                              *card.row.get("toolchain_transition_evidence", [])]
               if record.get("external_artifacts")]
    if not records:
        report.integrity_policy_result = "FAIL" if registry.errors else "PASS"
        return report
    root_variables = {record.get("external_artifact_root_environment") for _, record in records}
    if len(root_variables) != 1:
        raise IntegrityError("external task artifacts require one configured root per check")
    variable = next(iter(root_variables))
    configured = explicit_root or environment.get(variable)
    if not isinstance(configured, (str, Path)) or not str(configured).strip():
        raise IntegrityError(f"Set {variable} or pass an explicit external evidence root")
    external_root = Path(configured).expanduser().resolve(strict=True)
    incidents_root = external_root.parent / "incidents"
    incident_root_fd = _open_absolute_directory(incidents_root) if registry.by_artifact else None
    preservation_cache = {}
    approval_by_id = {a.get("id"): a for a in policy.get("historical_evidence_integrity", {}).get("approvals", [])
                      if isinstance(a, dict)}
    artifact_results = {}
    path_names = set()
    failures = defaultdict(list)
    try:
        for task_id, record in records:
            receipt_id = record.get("evidence_id")
            receipt_meta = registry.receipt_index.get((task_id, receipt_id))
            generation = receipt_meta["generation"] if receipt_meta else None
            for artifact in record["external_artifacts"]:
                report.artifact_references += 1
                path_names.add(artifact.get("path"))
                key = _artifact_identity(task_id, receipt_id, generation, artifact)
                if not _portable_relative(artifact.get("path")) or not _is_sha256(artifact.get("sha256")):
                    report.unresolved_digest_mismatches += 1
                    failures[receipt_id].append(f"Invalid external artifact metadata for {artifact.get('id')}")
                    continue
                try:
                    actual, size = _read_external_hash(external_root, artifact["path"])
                except FileNotFoundError:
                    report.missing_artifacts += 1
                    failures[receipt_id].append(f"Missing external evidence artifact {artifact['id']} at {artifact['path']}")
                    artifact_results[key] = "MISSING"
                    report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"classification":"MISSING"})
                    continue
                except (OSError, IntegrityError) as error:
                    report.missing_artifacts += 1
                    failures[receipt_id].append(f"External evidence unavailable for {artifact['id']} at {artifact['path']}: {error}")
                    artifact_results[key] = "MISSING"
                    report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"classification":"MISSING"})
                    continue
                if actual == artifact["sha256"]:
                    report.digest_verified += 1
                    artifact_results[key] = "VERIFIED"
                    report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"sha256":actual,"classification":"VERIFIED"})
                    disposition = registry.by_artifact.get(key)
                    if disposition and disposition.get("status") == "ACTIVE":
                        report.invalid_dispositions += 1
                        report.invalid_disposition_ids.append(disposition["id"])
                        failures[receipt_id].append(f"{disposition['id']}: exact original bytes are present; disposition closure is required")
                    continue
                disposition = registry.by_artifact.get(key)
                if disposition is not None and disposition.get("observed_sha256") == actual:
                    approval = approval_by_id.get(disposition.get("approval_id"))
                    try:
                        if approval is None:
                            raise IntegrityError("approval record is missing")
                        _validate_disposition_preservation(disposition, approval, incident_root_fd,
                                                            preservation_cache, cards, policy)
                        if disposition.get("status") != "ACTIVE":
                            raise IntegrityError("closed disposition still points to compromised bytes")
                        report.historically_compromised += 1
                        artifact_results[key] = "HISTORICALLY_COMPROMISED"
                        report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"sha256":actual,"classification":"HISTORICALLY_COMPROMISED"})
                        report.lifecycle_invalidations[receipt_id] = (
                            f"historically compromised artifact {artifact['id']} cannot satisfy an active validation gate"
                        )
                        failures[receipt_id].append(report.lifecycle_invalidations[receipt_id])
                    except (OSError, IntegrityError, KeyError, TypeError, ValueError) as error:
                        report.invalid_dispositions += 1
                        report.invalid_disposition_ids.append(disposition["id"])
                        report.unresolved_digest_mismatches += 1
                        artifact_results[key] = "DIGEST_MISMATCH"
                        failures[receipt_id].append(f"Invalid historical disposition {disposition['id']}: {error}")
                        report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"expected_sha256":artifact["sha256"],"observed_sha256":actual,"classification":"DIGEST_MISMATCH"})
                    continue
                report.unresolved_digest_mismatches += 1
                artifact_results[key] = "DIGEST_MISMATCH"
                failures[receipt_id].append(
                    f"External evidence digest drift for {artifact['id']} at {artifact['path']} "
                    f"(expected {artifact['sha256']}, observed {actual})"
                )
                report.classifications.append({"task_id":task_id,"receipt_id":receipt_id,"artifact_id":artifact["id"],"path":artifact["path"],"expected_sha256":artifact["sha256"],"observed_sha256":actual,"classification":"DIGEST_MISMATCH"})
    finally:
        for _, _, bundle_fd in preservation_cache.values():
            os.close(bundle_fd)
        if incident_root_fd is not None:
            os.close(incident_root_fd)
    for label, message in registry.disposition_errors.items():
        report.invalid_disposition_ids.append(label)
    report.unique_artifact_paths = len(path_names)
    report.artifact_results = artifact_results
    report.failures_by_evidence = {evidence_id:"; ".join(messages) for evidence_id,messages in failures.items()}
    if report.invalid_dispositions or report.invalid_approvals or registry.errors:
        report.integrity_policy_result = "FAIL"
    elif report.missing_artifacts or report.unresolved_digest_mismatches:
        report.integrity_policy_result = "FAIL"
    else:
        report.integrity_policy_result = "PASS"
    report.historical_byte_recovery = (
        "INCOMPLETE" if any(d.get("status") == "ACTIVE" and d.get("recovery", {}).get("outcome") != "exact-original-bytes-recovered"
                            for d in registry.by_id.values()) else "COMPLETE"
    )
    report.current_qualification_valid = not bool(registry.by_id)
    if lifecycle_results is not None and registry.by_id:
        _finalize_current_qualification(report, cards, policy, registry, artifact_results, lifecycle_results)
    if report.compromised_active_qualification or not report.current_qualification_valid:
        report.integrity_policy_result = "FAIL"
    return report


def _finalize_current_qualification(report, cards, policy, registry, artifact_results, lifecycle_results):
    required_replacements = {}
    for disposition in registry.by_id.values():
        replacement = disposition.get("replacement_qualification", {})
        task_id = disposition["task_id"]
        receipt_id = replacement.get("receipt_id")
        receipt_meta = registry.receipt_index.get((task_id, receipt_id))
        if not receipt_meta:
            report.invalid_dispositions += 1
            report.invalid_disposition_ids.append(disposition["id"])
            continue
        receipt = receipt_meta["receipt"]
        policy_key = receipt_meta["policy_key"]
        obligations = replacement.get("obligations", [])
        claims = receipt.get("claims", [])
        exact = (
            len(claims) == 2
            and set(obligations) == {claim.get("obligation") for claim in claims}
            and all(claim.get("generation") == 3 and claim.get("requires") == {} for claim in claims)
        )
        artifacts = registry.evidence_index.get((task_id, receipt_id), {}).get("external_artifacts", [])
        artifacts_verified = bool(artifacts) and all(
            artifact_results.get(_artifact_identity(task_id, receipt_id, receipt_meta["generation"], artifact)) == "VERIFIED"
            for artifact in artifacts
        )
        def current_independent_receipt(obligation):
            selected = lifecycle_results.get(obligation)
            if selected is None or selected.status != "PASS":
                return False
            if selected.receipt == policy_key:
                return True
            records = cards[task_id].row.get("toolchain_transition_evidence", [])
            for record in records:
                if _toolchain_successor(task_id, record, policy) != (obligation, selected.receipt):
                    continue
                generation = policy["validation_evidence"][selected.receipt]["claims"][0]["generation"]
                artifacts = record.get("external_artifacts", [])
                return bool(artifacts) and all(artifact_results.get(
                    _artifact_identity(task_id, record["evidence_id"], generation, artifact)
                ) == "VERIFIED" for artifact in artifacts)
            return False

        current = all(current_independent_receipt(obligation) for obligation in obligations)
        valid = exact and artifacts_verified and current
        required_replacements[(task_id, receipt_id, tuple(sorted(obligations)))] = valid
        report.replacement_details.append({"task_id":task_id,"receipt_id":receipt_id,
                                           "generation":receipt_meta["generation"],"obligations":sorted(obligations),
                                           "artifact_count":len(artifacts),"artifacts_verified":artifacts_verified,
                                           "current_receipts_selected":current,"valid":valid})
        if not valid:
            report.invalid_dispositions += 1
            report.invalid_disposition_ids.append(disposition["id"])

    compromised_receipts = {
        receipt_meta["policy_key"]
        for receipt_meta in registry.receipt_index.values()
        if receipt_meta["receipt"].get("evidence_id") in report.lifecycle_invalidations
    }
    for task_id, obligation in lifecycle_results.items():
        if obligation.receipt in compromised_receipts and obligation.status == "PASS":
            report.compromised_active_qualification += 1
    report.current_qualification_valid = bool(required_replacements) and all(required_replacements.values())

