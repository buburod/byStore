"""Evaluate task-scoped validation obligations against recorded evidence."""

from collections import defaultdict
from dataclasses import dataclass
import hashlib
import json
from pathlib import PurePosixPath
import re
import runpy
import subprocess


class PlanError(ValueError):
    """An invalid canonical record, receipt or derived view."""


def require(condition, message):
    if not condition:
        raise PlanError(message)


SHA256 = re.compile(r"[0-9a-f]{64}")
REVISION = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
ENVIRONMENTS = {"host", "build", "app-hosted", "device", "source", "release", "authorization"}
LANES = {"local_validation", "qualification", "real_use", "distribution"}
TEMP_PATH = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(chr(47) + "tmp" + chr(47)) + r"([^\s\"'`<>]+)")


def canonical_digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def portable_evidence_text(value):
    """Normalize legacy scratch roots while preserving the recorded command scope."""
    return TEMP_PATH.sub(r'"${BYSTORE_TASK_TMP_ROOT%/}/\1"', value)


def legacy_temp_evidence_text(value):
    """Reconstruct the historical scratch argument only for digest comparison."""
    legacy_prefix = chr(47) + "tmp" + chr(47)
    return re.sub(
        r'"\$\{BYSTORE_TASK_TMP_ROOT%/\}/([^"\s]+)"',
        lambda match: legacy_prefix + match[1], value,
    )


def scope_matches(scope, obligation):
    """Accept only an exact scope or its legacy temporary-root relocation."""
    if scope == obligation.scope:
        return True
    legacy_acceptance = legacy_temp_evidence_text(obligation.acceptance)
    if legacy_acceptance == obligation.acceptance:
        return False
    legacy_values = {**obligation.__dict__, "acceptance": legacy_acceptance}
    return scope == canonical_digest(legacy_values)


def safe_file(root, name):
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or not path.parts:
        return None
    candidate = root / path
    if candidate.resolve().is_relative_to(root.resolve()) and candidate.is_file():
        return candidate
    return None


@dataclass(frozen=True)
class Obligation:
    task: str
    gate: str
    owner: str
    lane: str
    environment: str
    applicable: bool
    mandatory: bool
    matrix: str
    acceptance: str
    files: tuple

    @property
    def key(self):
        return f"{self.task}/{self.gate}"

    @property
    def required(self):
        return self.applicable and self.mandatory

    @property
    def scope(self):
        return canonical_digest(self.__dict__)

    def describe(self):
        return {**self.__dict__, "scope": self.scope}


@dataclass(frozen=True)
class Result:
    status: str
    receipt: str | None = None
    detail: str = ""


def definitions(cards):
    obligations = {}
    for key, card in cards.items():
        entries = [(g["id"], g, g["artifact_matrix_revision"]) for g in card.row["validation_gates"]]
        gates = {name for name, _, _ in entries}
        for condition in card.row["conditions"]:
            cid = condition["id"]
            if condition["stage"] != "implementation" and cid not in gates:
                entries.append((f"condition:{cid}", condition, condition["requirement"]))
        for name, planned, matrix in entries:
            contract = planned.get("obligation")
            require(isinstance(contract, dict), f"{key}/{name}: missing validation obligation")
            owner = contract.get("owner")
            lane = contract.get("lane")
            environment = contract.get("environment")
            require(owner in cards, f"{key}/{name}: missing qualification owner")
            require(cards[owner].schedule["position"] >= card.schedule["position"],
                    f"{key}/{name}: qualification owner is scheduled before its evidence subject")
            require(lane in LANES and environment in ENVIRONMENTS, f"{key}/{name}: invalid obligation scope")
            require((not name.startswith("G") or lane == "real_use") and
                    (not name.startswith("DG-") or lane == "distribution"),
                    f"{key}/{name}: incompatible gate lane")
            applicable = planned.get("applicable", True)
            mandatory = planned.get("mandatory", True)
            require(type(applicable) is bool and type(mandatory) is bool, f"{key}/{name}: ambiguous applicability")
            require(applicable or bool(planned.get("rationale")), f"{key}/{name}: N/A requires a rationale")
            files = contract.get("files", ())
            require(isinstance(files, (list, tuple)) and len(files) == len(set(files)), f"{key}/{name}: invalid evidence inputs")
            acceptance = contract.get("acceptance")
            require(isinstance(acceptance, str) and acceptance.strip(), f"{key}/{name}: missing acceptance scope")
            obligation = Obligation(key, name, owner, lane, environment, applicable, mandatory, matrix, acceptance, tuple(files))
            require(obligation.key not in obligations, f"{obligation.key}: duplicate validation obligation")
            obligations[obligation.key] = obligation
    return obligations


def _digest_status(root, inputs):
    require(isinstance(inputs, dict) and inputs, "Receipt has no artifact input digests")
    for name, expected in inputs.items():
        require(isinstance(expected, str) and SHA256.fullmatch(expected), f"Invalid SHA-256 for {name}")
        path = safe_file(root, name)
        if path is None or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            return f"Artifact or evidence changed at {name}"
    return ""


def _baseline_pass(root, cards, old, receipt, obligation, commits):
    prior = old.get(obligation.task)
    card = cards[obligation.task]
    delivery = next((o for o in card.row["delivery"] if o["stage"] == "implementation"), {})
    commit = (delivery.get("receipt") or {}).get("commit")
    matched = None if prior is None else next(
        (g for g in prior.row["validation_gates"] if g["id"] == obligation.gate), None
    )
    require(card.schedule["historical"] and matched and matched["status"] == "PASS"
            and matched["applicable"] and matched["mandatory"] and matched["evidence"]
            and receipt["revision"] == commit and receipt["result"] == "PASS"
            and receipt["record"] == card.locator and receipt["observation"] == matched["evidence"]
            and portable_evidence_text(receipt["method"]) == portable_evidence_text(matched["command_observation"]),
            f"{obligation.key}: baseline receipt does not match recorded passing evidence")
    for path, digest in receipt["sha256"].items():
        pointer = (commit, path)
        if pointer not in commits:
            data = subprocess.check_output(["git", "-C", str(root), "show", f"{commit}:{path}"],
                                           stderr=subprocess.PIPE)
            commits[pointer] = hashlib.sha256(data).hexdigest()
        require(digest == commits[pointer], f"{obligation.key}: tested commit digest differs at {path}")


def evaluate(root, cards, old, obligations, receipts, external_evidence_failures=None, toolchain_transition=None):
    """Return current obligation results. Only opted-in evidence dependencies propagate."""
    external_evidence_failures = external_evidence_failures or {}
    transition_floors = {}
    if toolchain_transition is not None:
        require(isinstance(toolchain_transition.get("authorization"), str) and toolchain_transition["authorization"],
                "Toolchain transition requires recorded authorization")
        pins = runpy.run_path(str(root / "scripts/tools.py"))["PINNED_TOOLCHAIN"]
        require(toolchain_transition.get("pin_sha256") == canonical_digest(pins),
                "Toolchain transition differs from the canonical pin")
        transition_floors = toolchain_transition.get("first_generation", {})
        require(isinstance(transition_floors, dict) and all(
            key in obligations and obligations[key].environment in {"host", "build", "app-hosted"}
            and type(generation) is int and generation >= 2 for key, generation in transition_floors.items()),
            "Invalid toolchain transition obligation or generation")
    contenders = defaultdict(dict)
    evidence, commits = {}, {}
    for rid, receipt in sorted(receipts.items()):
        require(isinstance(rid, str) and rid, "Unidentified validation receipt")
        producer = receipt.get("owner")
        require(producer in cards, f"{rid}: unknown receipt owner")
        result = receipt.get("result")
        require(result in {"PASS", "FAIL"} and REVISION.fullmatch(receipt.get("revision", "")),
                f"{rid}: invalid tested revision or result")
        require(receipt.get("kind") in {"execution", "baseline"}, f"{rid}: invalid receipt kind")
        require(receipt.get("method") and receipt.get("observation") and receipt.get("record"),
                f"{rid}: missing command, observation or evidence location")
        env = receipt.get("environment", {})
        require(env.get("kind") in ENVIRONMENTS and env.get("identity"), f"{rid}: missing actual environment identity")
        require(receipt.get("claims"), f"{rid}: no exact acceptance obligations covered")
        inputs = receipt.get("sha256")
        record = receipt["record"].split("#", 1)[0]
        # Execution receipts live inside their canonical task record. Hashing that
        # same catalog creates a self-referential digest that becomes stale as
        # soon as the receipt or derived task status is written. The locator is
        # still checked below; evidence integrity is bound to the tested source,
        # fixtures and other artifact inputs instead.
        digest_inputs = {
            path: digest for path, digest in inputs.items()
            if receipt.get("kind") != "execution" or path != record
        }
        stale = _digest_status(root, digest_inputs)
        evidence_id = receipt.get("evidence_id")
        if evidence_id in external_evidence_failures:
            stale = stale or external_evidence_failures[evidence_id]
        if receipt["kind"] == "execution":
            card = cards[producer]
            require(receipt["record"] == card.locator,
                    f"{rid}: execution evidence must point to its canonical owner task")
            evidence_id = receipt.get("evidence_id")
            records = card.row.get("implementation_and_validation_evidence", [])
            if toolchain_transition is not None and producer == "BST-CFG-0023":
                records = [*records, *card.row.get("toolchain_transition_evidence", [])]
            require(isinstance(evidence_id, str) and any(
                isinstance(item, dict) and item.get("evidence_id") == evidence_id for item in records
            ), f"{rid}: missing canonical task evidence identifier")
            artifacts = digest_inputs
            require(artifacts and receipt["revision"] == canonical_digest(artifacts),
                    f"{rid}: incompatible tested artifact revision")
            if cards[producer].row["implementation_status"] not in {"IMPLEMENTED", "IN_PROGRESS"}:
                stale = stale or "Qualification producer has no active executable scope"
        if not safe_file(root, record):
            stale = stale or f"Missing evidence at {record}"
        claimed = set()
        for claim in receipt["claims"]:
            key = claim["obligation"]
            require(key in obligations and key not in claimed, f"{rid}: unrecognized or repeated obligation {key}")
            claimed.add(key)
            obligation = obligations[key]
            require(producer == obligation.owner, f"{rid}: incompatible qualification owner for {key}")
            require(type(claim["generation"]) is int and claim["generation"] >= 1, f"{rid}: invalid claim generation")
            generation = claim["generation"]
            require(generation not in contenders[key], f"{key}: competing evidence for generation {generation}")
            require(isinstance(claim.get("scope"), str) and SHA256.fullmatch(claim["scope"]), f"{rid}: invalid claim scope")
            if receipt["kind"] == "baseline":
                require(producer == obligation.task and len(receipt["claims"]) == 1 and generation == 1,
                        f"{rid}: baseline evidence must cover exactly one original obligation")
                _baseline_pass(root, cards, old, receipt, obligation, commits)
            reason = stale
            if env["kind"] != obligation.environment or not scope_matches(claim["scope"], obligation):
                reason = "Evidence scope or environment differs from the current obligation"
            if not set(obligation.files) <= inputs.keys():
                reason = "Receipt no longer binds every required artifact input"
            if key in transition_floors and (generation < transition_floors[key] or
                    env.get("toolchain_sha256") != toolchain_transition["pin_sha256"]):
                reason = reason or "Qualification requires a new receipt under the authorized toolchain"
            needs = claim.get("requires", {})
            require(isinstance(needs, dict), f"{rid}: evidence dependencies must identify exact receipts")
            contenders[key][generation] = rid
            evidence[(rid, key)] = (result, reason, needs)

    current = {}
    for key, versions in contenders.items():
        require(set(versions) == set(range(1, max(versions) + 1)), f"{key}: missing evidence generation")
        current[key] = versions[max(versions)]

    # A requirement references the exact upstream event; a fixed dependency needs a new dependent receipt.
    for (rid, key), (_, _, needs) in evidence.items():
        for dependency, relied_on in needs.items():
            require(dependency in obligations and (relied_on, dependency) in evidence,
                    f"{rid}: unknown evidence dependency for {key}: {dependency}@{relied_on}")

    resolved = {}
    active = set()

    def resolve(key):
        if key in resolved:
            return resolved[key]
        require(key not in active, f"Circular active validation evidence at {key}")
        active.add(key)
        obligation = obligations[key]
        rid = current.get(key)
        if not obligation.applicable:
            outcome = Result("N/A")
        elif rid is None:
            outcome = Result("PENDING")
        else:
            status, stale, needs = evidence[(rid, key)]
            upstream = [dep for dep, event in needs.items() if current.get(dep) != event or resolve(dep).status != "PASS"]
            if stale or upstream:
                detail = stale or ("Missing current passing dependency " + ", ".join(sorted(upstream)))
                outcome = Result("STALE", rid, detail)
            else:
                outcome = Result(status, rid)
        active.remove(key)
        resolved[key] = outcome
        return outcome

    return {key: resolve(key) for key in obligations}
