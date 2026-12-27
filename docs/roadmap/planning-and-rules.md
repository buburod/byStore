[Roadmap index](../ROADMAP.md) · [Next](task-index.md) · [Execution batches](execution.md#recommended-implementation-batches)

# byStore implementation roadmap

The Phase 2 baseline dates to 2026-11-06 and the [Phase 2.5 execution audit](execution.md#phase-25-execution-readiness)
to 2026-11-07. The [current index](task-index.md#canonical-execution-sequence) shows the actual recorded statuses and
derived completion. A plan does not authorize restricted operations.

The accepted 2026-12-24 product revisions in ADR-001/014/015/021/025/031/032 apply to current and future
work. Prefer the shortest integrated Personal Team path. A named implementation dependency needs its verified
output. Test the actual selected product before use. Do not require production rights, a final binary, a
specific desktop installer or advanced optional capabilities for independent implementation. Keep the seven
review checkpoints and require all applicable parity evidence before claiming parity. Historical decisions and
failed samples attest only their original subjects.

## Purpose and full-parity requirement

This roadmap translates the complete
functional/setting/workflow/module/security/persistence/dependency/compatibility/test requirements into
implementation-ready tasks and dependencies. It must preserve **all SideStore functional capabilities**, including
optional/disabled/hidden/experimental/legacy/broken/external/native/background/device/OS-specific features. Runtime
uncertainty becomes an investigation/remediation/validation requirement, not a reason to delete a feature. This is not
an MVP roadmap.

Authoritative inputs:

| Document                                                                             | Authority when planning tasks                                                                                                                                                |
|--------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| [ARCHITECTURE.md](../ARCHITECTURE.md)                                                | FEAT inventory, SET registry, WF sequences, M contracts, P state lifecycle, EV source/audit/dependency map, T test families, G runtime gates and Q open questions.           |
| [STRUCTURE.md](../STRUCTURE.md)                                                      | Source organization, allowed dependencies, mandatory coding/concurrency/native/security rules, reuse workflow, review gates and Definition of Done.                          |
| [DECISIONS.md](../DECISIONS.md)                                                      | Accepted design/dependency policies with component-specific integration/redistribution gates and separately retained runtime/external validation obligations.                |
| [REF.md](../REF.md) and [14 immutable audits](../ARCHITECTURE.md#reference-baseline) | Exact pinned source/dependency references, execution details, known limitations/security/license/native findings; old minimal-release omissions do not override full parity. |

Phase 2 must inspect the original source for each planned feature; these documents are a map, not permission to invent
implementation behavior. Findings that require refinement must update the same four documents and stable identifiers,
with new documentation only if explicitly authorized.

## Identification convention

Task ID shape: `BST-<DOMAIN>-<NNNN>` with stable domain code and zero-padded monotonically assigned number within the
domain. Codes reflect architectural responsibility (APP, CFG, ACC, ANI, POR, IDN, PRV, ART, CAT, DEV, OPS, BAK, JIT,
BGD, NTF, WGT, PST, DIA, VAL), with one primary owner per task. The populated catalog below uses these conventions.
Cross-module
tasks list participating modules explicitly and keep one accountable contract owner. Never recycle or renumber task IDs;
superseded tasks retain the replacement link.

FEAT/SET/WF/M/CON-M/ENT/P/EV/T/G/Q/ADR IDs retain the meanings in the authoritative documents. An “investigation” or
“validation”
task may have no code diff, but still needs explicit inputs, evidence, acceptance and dependency consequences. Avoid a
single vague “implement all settings/native/testing” task.

## Production readiness and evidence

The canonical records live in the task catalogs. File ranges are navigation labels. Every card carries its active
position, original position when available, group, exact output contracts, verified consumer requirements and its
implementation/validation evidence. Keep the task card as the single narrative source for its own scope and results.
[plan-governance.json](plan-governance.json) records task enrollment, required requirement ownership, the protected
historical prefix and live qualification owners for earlier open results. It belongs to the roadmap.

| Lane | Admission evidence |
| --- | --- |
| Implementation | The exact named predecessor outputs are VERIFIED with scoped evidence. Accepted decisions and any exact implementation conditions are satisfied. Scope, expected files and positive/negative acceptance have been reviewed. |
| Local validation | The scoped code or inventory is available and its host/synthetic checks can execute. Record the inputs, command, output, test artifact revision and executed negative cases. |
| Integration qualification | The exact assembled owner/repository/adapter implementation and the production-composed fixture or target are available. Record actual integration results and independently observed outcomes. |
| Real use | The exact approved signed device, OS, protection, account/team, operator, capability and test scope required by that cell are available. Authorization and execution are distinct facts. |
| Distribution | The final selected artifact digest, license and notice/source commitments, entitlements, channel and signed acceptance are verified for each target. |

Declare separate outputs when a producer owns multiple boundaries. An edge names a task, its declared output ID
and the exact part the consumer needs. A receipt identifies scope, observed evidence, reproducible method, recorded
result and SHA-256 of the evidence inputs. A historical implementation receipt records its exact delivery commit
and owned files. It establishes only what that delivery produced. Candidates, partial inventories, reports of
missing rights, synthetic tests and build-for-testing each retain their actual evidence class.

Implementation and local validation can proceed independently of unrelated device, provider and distribution
conditions. A later qualification can satisfy a specific pending obligation on the original issue. The original
issue's current status then changes. Committed IDs, positions and scope remain protected. Git preserves prior
observations and status changes.

### Current obligations and qualification evidence

Canonical task cards declare obligations in `validation_gates[].obligation` and in non-implementation conditions.
Each obligation names the exact owner task, applicable evidence lane and environment, the expected artifact inputs,
and the acceptance observation. A gate is identified by `<task>/<gate>`. A condition uses
`<task>/condition:<id>` unless the corresponding gate already defines the obligation. The task card's scope and matrix
are part of the obligation fingerprint. Applicability and the rationale are explicit. N/A remains N/A.

`plan-governance.json` contains only the structured qualification receipts used for lifecycle calculation. To record a
result, get the current obligation key and scope with `python3 scripts/check_task_index.py --obligations BST-<ID>`.
Add a concise `implementation_and_validation_evidence` entry to the owning canonical task with a stable
`evidence_id`, exact command or inspection method, observed result, applicable device/service/distribution cell,
redacted environment identity, limitations and any external artifact IDs, relative paths and hashes. Keep raw output
bundles outside Git under a locally configured `BYSTORE_EVIDENCE_ROOT`; never record that root itself.

Add one governance receipt with:

- `owner` equal to the obligation's qualification task, `kind` equal to `execution`, and `result` equal to PASS or FAIL.
- `evidence_id` matching the owning task's inline evidence entry. `record` points to that canonical task anchor.
- `sha256` with the required artifact/input paths, the actual tested candidate or its exact evidence manifest when
  required, and the canonical task catalog containing the record. `revision` is the canonical SHA-256 of the artifact
  input digest map excluding the task catalog itself. Keep source/protection/schema and approved environment
  constraints specific to the case.
- `method`, `observation`, and `environment` with matching `kind` and an `identity` describing the observed configuration.
- `claims` identifying the exact `obligation`, its `scope` fingerprint, and the next positive `generation` for that
  obligation. `requires` maps only the required upstream obligation keys to their exact passing receipt IDs.

A single result can cover multiple explicitly identified obligations. A later issue's DONE status contributes no
receipt by itself. A matching FAIL reopens only the claimed case. A changed artifact digest, obligation matrix or
canonical task record makes existing evidence stale. Qualifications which relied on the exact invalidated or replaced
receipt need fresh evidence. For receipts that identify inline external artifacts, run
`python3 scripts/check_task_index.py --check-external-evidence` with the task's configured root environment; missing or
changed artifact bytes make that receipt stale and reopen only its claimed obligations. Apply `--write` with the same
flag to materialize that recalculation. Other cases and implementation-only dependencies keep their verified state. Baseline
imports are limited to the original committed PASS observations and their tested commit inputs.

Run `python3 scripts/check_task_index.py --write` to recalculate current gates, validation, DONE and readiness and
regenerate the planning views from the same facts. Use `python3 scripts/check_task_index.py` to reject contradictory
materialized states. New implementation completion needs an exact implementation-acceptance digest and scoped
proof in addition to its verified delivery. PASS requires current evidence for every applicable mandatory gate
and staged acceptance input. A missing receipt remains BLOCKED for a delivered issue. A recorded matching failure
reports FAIL. Terminal acceptance requires every enrolled mandatory issue to be DONE and its own exact signed,
integration, use and distribution evidence. The split acceptance registry carries the original criteria to the
current implementation, integration and qualification owners.

## Status model

Track exactly two independent dimensions. Neither contract/ADR acceptance nor runtime operation state is a task status.

| implementation_status | Meaning / transition                                                                                                                                                                          |
|-----------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| DRAFT                 | Source/contracts/inputs/files/acceptance not ready; refine before implementation.                                                                                                             |
| READY                 | Required architectural choices resolved, exact scope/files/CON/ENT inputs and outputs/acceptance defined, implementation prerequisites met. Unrelated external qualification can remain open. |
| IN_PROGRESS           | Authorized scoped implementation or investigation active.                                                                                                                                     |
| IMPLEMENTED           | Required code/configuration/investigation result delivered. This alone says nothing about remaining validation.                                                                               |
| BLOCKED               | Named implementation prerequisite prevents this work; include exact missing evidence/output, owner/action and independent work allowed.                                                       |

| validation_status | Meaning / transition                                                                                                                |
|-------------------|-------------------------------------------------------------------------------------------------------------------------------------|
| NOT_RUN           | No applicable validation executed yet, with required gates listed.                                                                  |
| IN_PROGRESS       | At least one required check active; retain previous results.                                                                        |
| PASS              | Every applicable mandatory check has current passing evidence for declared artifact/matrix.                                         |
| FAIL              | At least one executed required check failed; record reproducer/effect and repair requirements.                                      |
| BLOCKED           | No active required check can progress because environment/device/grant/artifact evidence is missing; passed checks remain recorded. |

Each validation gate records applicability and rationale. An inapplicable gate displays N/A. A skipped applicable check remains open. Aggregate FAIL takes precedence; otherwise IN_PROGRESS for active checks;
BLOCKED for unmet external prerequisites; NOT_RUN if none executed/no block; PASS only when all mandatory applicable
checks pass. A mixture of passed local checks and unexecuted device checks cannot aggregate PASS. Implementation may
remain IMPLEMENTED while validation is BLOCKED/NOT_RUN/FAIL; repair work moves implementation back IN_PROGRESS as
needed.

`DONE = implementation_status == IMPLEMENTED && validation_status == PASS && all mandatory applicable acceptance/gates have current evidence && traceability/review/documentation pass && no unresolved blocker for the task scope`.
DONE is derived from current scope and evidence. Cancellation/supersession is separate disposition with explicit
authorization/replacement and retained parity allocation, not extra implementation/validation states. Runtime
Created/Running/RecoveryRequired and contract ACCEPTED do not appear in these fields.

A task may finish local work while its required device gate remains NOT_RUN/BLOCKED; it is not DONE. Record
partial/unknown device effects in operation evidence, never rewrite acceptance to make a pass. All T/G execution in
Phase 1.5 is NOT_RUN; documentation checks have their own actual evidence.

## Dependency model

Every task-to-task edge uses the active implementation, qualification, real_use or distribution lane. The following accepted dependency responsibilities still apply:

- **Implementation prerequisite:** required contract/model/service/output exists and appropriate checks pass.
- **Decision prerequisite:** deployment/backend/provider/group/transfer/signing/licensing choice is settled or an
  investigation explicitly bounded.
- **Validation prerequisite:** selected native/artifact/Apple/device acceptance evidence is required before dependent
  qualification or distribution.
- **Data/configuration prerequisite:** signed profile/grants/identifiers/fixtures/secure bootstrap or schema version is
  available.
- **Capability prerequisite:** particular protocol/service/OS/team/target combination is qualified; a generic ready Bool
  is insufficient.

Dependencies form a directed acyclic graph. No circular “install needs backup needs install” task coupling: separate
helper installation contract from backup coordinator and original reinstall acceptance. Portal adapters accept session
context rather than depend on account UI. Foundation contract tasks cannot depend on later UI acceptance. Distinguish
code-readiness from operational-readiness edges so independent local work can proceed without falsely closing runtime
gates. Critical security/trust findings block real credential/device/distribution use at the appropriate point; they are
not a final cosmetic checklist.

The generated task index is the authority for pending named outputs. A task note about ordinary production work
points to that live lane. An exact constraint, qualification gate or owner decision retains its own record.
Compare the producer's output and stage. A concrete adapter needed to compose a production root belongs in
implementation even when the adapter's live qualification is separate. A placeholder with no side effect uses
the local assertions for its unavailable path. The corresponding active feature retains its own physical gates.


## Mandatory task fields and template

The following template records the original execution schema. Active cards also require the structured scheduling, delivery, condition and local validation fields described above. All expected file
paths must be concrete when Phase 2 creates an
actual task. “TBD”, “etc.” and generic “implement service/test it” are not implementation-ready substitutes for a known
contract. If a decision is genuinely unresolved, the task is DRAFT/BLOCKED or is itself an explicit investigation with
concrete resolution evidence.

```yaml
task_id: <BST-DOMAIN-NNNN>
title: <concrete behavior or investigation result>
functional_domain: <one primary domain>
related_feature_ids: [ <FEAT IDs> ]
related_setting_ids: [ <SET IDs or justified none> ]
related_workflow_ids: [ <WF IDs> ]
related_contract_ids: [ <CON-M IDs and contract revision> ]
related_entity_ids: [ <ENT/P IDs and identity/storage invariants> ]
related_adr_ids: [ <ADR IDs and required decision/qualification> ]
related_dependency_ids: [ <DEP/CRATE/BIN IDs, exact version/product/target and approved use> ]
related_dependency_gates: [ <DG IDs, blocks-stage, owner, required primary evidence and deadline> ]
priority: <risk/user-value/dependency priority with rationale>
dependencies:
  implementation: [ <IDs and required output> ]
  decisions: [ <ADR/Q IDs and required status/evidence; implementation vs use vs distribution gate> ]
  validation: [ <T/G IDs and required matrix/evidence> ]
  data_configuration_capability: [ <typed requirement and owner> ]
objective: <observable outcome>
sidestore_behavior: <verified behavior; limitations/optional branches explicit>
source_references: [ <pinned repository, revision, absolute/local path, symbol/line> ]
audit_references: [ <unchanged audit and relevant finding/section> ]
architectural_references: [ <M/P/EV IDs, contracts and ADRs> ]
modules_involved:
  primary_owner: <M ID>
  participating: [ <M IDs and dependency direction> ]
expected_files:
  create: [ <exact paths> ]
  modify: [ <exact paths> ]
  reference_read_only: [ <exact pinned files> ]
reuse_strategy:
  classification: <direct/adapted/reimplementation/external/wrapper/behavioral>
  units: [ <specific implementation/API/artifact and pin> ]
  adaptations: [ <necessary behavior/security/ownership changes> ]
  licensing_provenance: <primary grant/file notices, exact hash/source/build/feature closure, DEP/DG disposition>
  linkage_and_distribution: <app/helper/widget/support target, static/dynamic/source/external/build-only, scenario/channel>
  source_and_notice_deliverables: <license texts, retained notices/modifications, matching source/build/relink/install outputs as applicable>
  integration_approval: <approved/conditional/blocked for exact use>
  redistribution_approval: <approved/conditional/blocked for selected scenario; separate from implementation>
  release_compliance: <NOT_RUN/IN_PROGRESS/PASS/FAIL/BLOCKED with exact evidence>
implementation_requirements:
  behavior: [ <all user choices, compatibility and advanced branches> ]
  contracts: [ <public inputs/outputs/ownership/error/cancel/concurrency> ]
  configuration: [ <type/default/allowed values/change/restart/migration> ]
  integration: [ <selected services/native/OS/external apps> ]
inputs: [ <typed inputs, validation and prerequisites> ]
outputs: [ <typed artifacts/results, ownership and meaning> ]
state_changes:
  persistence: [ <P owner/store/scope/lifecycle/migration> ]
  operations: [ <legal state transitions, phase, effect receipt, readback, outcome and cleanup> ]
error_handling:
  categories: [ <domain/phase/code/user action> ]
  cancellation: <safe stop and exactly-once completion>
  partial_unknown_outcome: <readback/reconciliation and retained artifacts>
  retry_cleanup: <bounded eligible retries and scoped lifetime>
security_considerations:
  trust_identity: <account/team/device/key/profile/provider binding>
  untrusted_input: <path/size/time/parser/redirect constraints>
  secrets: <vault/protection/redaction/export/backup policy>
  ffi: <owned/borrowed handles, allocators, callbacks, executor, teardown>
tests:
  automated: [ <concrete positive/negative/fault fixtures and expected assertions> ]
  integration: [ <selected real adapter + controlled service requirements> ]
  physical_device: [ <OS/build/hardware/team/backend/protocol/route/app matrix> ]
  regression: [ <affected FEAT/SET/WF and expected result> ]
expected_result: <observable successful and failure behavior>
acceptance_criteria: [ <individually verifiable conditions; no compile-only parity claim> ]
validation_evidence:
  source_reviewed: <NOT_RUN/IN_PROGRESS/PASS/FAIL/BLOCKED + applicability + source evidence>
  compiled: <status + exact command/toolchain/targets/config/result>
  automated: <status + command/suite/fixtures/result>
  integration: <status + selected artifacts/services/result>
  device: <status + named matrix/observation; authorization/environment limits>
  regression: <status + affected flows/result>
  security_provenance: <status + findings/artifact/license disposition>
  documentation: <status + link/anchor/traceability/consistency checks>
implementation_status: <DRAFT/READY/IN_PROGRESS/IMPLEMENTED/BLOCKED>
validation_status: <NOT_RUN/IN_PROGRESS/PASS/FAIL/BLOCKED>
validation_gates: [ <gate ID, applicable, mandatory, status, artifact/matrix/revision, command/observation, evidence, missing prerequisite> ]
blockers: [ <exact issue, owner, affected work/use/release, resolution evidence, gate deadline, independent work allowed> ]
derived_done: <computed condition; never manually selected>
disposition: <active or explicitly authorized superseded/cancelled with replacement>
open_questions: [ <Q/ADR IDs, owner and impact> ]
```

## Testing, validation and traceability requirements

Every task must allocate all applicable positive, negative, malformed-input, cancellation, retry, partial-effect,
unknown-outcome, persistence/migration, lifecycle, security and physical-device requirements. Use Architecture T
families and G gates as trace dimensions, then spell out concrete assertions/fixtures. Appropriate local
source/build/tests are mandatory when authorized/available; external/device tests need actual environment/authorization
and recorded observed result. Read-only/source-only work must not run builds/tests under the Phase 1 prohibition.

Required bidirectional crosswalks, populated below:

1. Every FEAT is allocated to implementation **and** equivalent validation/recovery requirements, including unresolved
   branches.
2. Every SET entry/family is allocated to UI/internal owner,
   type/default/validation/storage/migration/read/write/change/restart/consumer tests or explicit documented
   inert/deprecated compatibility handling.
3. Every WF transition/prerequisite/failure/cleanup is allocated to modules and acceptance, including helper
   replacement, self-update and profile-only refresh.
4. Every CON-M contract/ENT entity/P state family has construction, repository/schema/vault/file/group,
   lifecycle/error/cancel/security
   and tests covered.
5. Every dependency/native boundary has exact integration/reuse/license/provenance/ABI/ownership/cancellation
   qualification requirements; runtime-unselected artifacts still need link/distribution disposition.
6. Every T/G/Q and material ADR/audit finding has an explicit task owner/dependency, not an unresolved footnote outside
   planning.
7. Every app/helper/widget/availability/build variant/intent/external app path has
   target/configuration/behavior/validation coverage, including explicit negative reachability evidence.

Counts must be derived from real task/registry entries, never estimated. Crosswalk checks must detect orphan
features/settings/questions/gates, missing acceptance, duplicate IDs, dependency cycles and required pending decisions
treated as accepted. An unavailable feature still needs a retained compatibility/replacement requirement, not a deleted
row.

## Definition of Done

Use [Structure's Definition of Done](../STRUCTURE.md#definition-of-done)
and [Architecture's equivalence model](../ARCHITECTURE.md#testing-and-functional-equivalence). A task is DONE only when
its
specified scope/contracts/security/cancellation/recovery/state/config migrations and all applicable
local/integration/device/regression/documentation acceptance conditions have evidence. Implementation can finish before
runtime qualification; record the separate state. Unexecuted tests, uninspected release bytes, unaudited license grants
and unsatisfied Apple/device prerequisites remain explicit gates.

No claim that the whole app has parity until every retained FEAT/SET/WF and supported matrix is qualified or an
explicitly authorized equivalent compatibility decision is accepted. Phase 1 planning completion is unrelated to app
implementation completion.

## Phase 2 generation and maintenance requirements

Applied to this roadmap and mandatory for later refinements:

1. Review all four documents and the pinned sources/audits; reconcile missing evidence and refine stable inventory
   entries before planning dependent code. Recheck temporal platform/service/artifact assumptions when consequential.
2. Keep accepted full-parity/independent-project constraints. Settle or explicitly gate required pending decisions
   before exact implementation assumptions become READY; create concrete investigation outcomes where required.
3. Decompose actual capabilities, module contracts, entity/setting/configuration, target/build/extension/external
   integration, native remediation and acceptance requirements. Use tasks small enough to implement/review/test
   coherently, with explicit dependencies and expected files. Do not create arbitrary task counts or generic placeholder
   scaffolding.
4. Allocate every inventory row and security/license/provenance/runtime gate; preserve
   optional/experimental/legacy/broken paths and explain compatibility handling. An initial default backend/provider
   does not eliminate alternate modes from final scope.
5. Include bootstrap/secure identity transfer, provider state, exact profile plans, artifact safety, device service
   readiness, install/refresh separation, helper continuity, JIT/DDI, self-update, background budget, widget/intent
   routing, diagnostics, schema migration and failure recovery.
6. Establish source/reuse/regression baselines before refactoring specialized units; include independent signing
   verification/native ABI/sanitizers and physical-device evidence as distinct requirements. No compile-only completion
   criteria.
7. Validate task DAG, crosswalk coverage, statuses, evidence fields, document links/anchors and repository integrity.
   Report unresolved information that still prevents tasks from being implementation-ready.

Phase 2 populates planning only. Stop before implementation; no source/reference/dependency change,
resolver/build/application test, device/Apple operation, commit or push is authorized by this planning phase.

## Contract prerequisites and bounded blockers

All 18 CON-M contracts and all 26 ADR policies are accepted. ADR-025 accepts the dependency/distribution policy while
DEP/CRATE/BIN dispositions and DG-001–010 explicitly gate selected integration/redistribution/release work. Public free
distribution is intended, final source/license/channel terms remain DG-001, and unknown-rights or incompatible artifacts
remain blocked. Source/ABI/security qualification still precedes real credential/device use. Group
identifiers/profile grants, actual Apple/provider acceptance, native readback/trust/cancel repairs,
helper/private-launch/image/JIT and platform matrix qualification are explicit gates, not architecture questions to
rediscover. Exact deployment namespace/toolchain/hardware credentials are implementation/environment inputs under
accepted constraints. Their absence blocks only the task/capability needing them.

Every edge must declare `blocks: implementation | real_use | qualification | distribution`, required output/evidence and
owner. Architecture decision prerequisites cannot be bypassed; an isolated fixture/domain/UI/store implementation can be
READY when it depends only on accepted contracts and synthetic inputs even if the real adapter’s device/license
qualification is blocked. No project-wide dependency on passing every G gate before independent tasks start. No unsafe
native use is permitted merely because the task itself has code ready.

Phase 2 traceability additionally covers each ENT key/migration/deletion/recovery path; every CON public
operation/error/cancel/resource lifetime; every SET byStore allocation/family/default override; all operation state
transitions/effect boundaries; all gateway capability/readiness cells; each blocked/external finding and exact
resolution gate. Source-only questions Q01–Q24 now contain accepted architectural answers plus remaining qualification
requirements. Build the complete task crosswalk then check for orphan FEAT/SET/WF/CON/ENT/ADR/T/G/Q, duplicate IDs and
task DAG cycles. Do not infer coverage from a task title alone. Counts derive from the populated task catalog and
crosswalks below.

Accepted-contract changes
use [Structure change control](../STRUCTURE.md#documentation-authority-and-contract-change-control), updating affected
tasks and validation impact in this same file. No new API/contract/test/migration/integration/design/investigation
Markdown files or planning directories unless user explicitly authorizes them. Ordinary source doc comments remain
allowed. This file now contains the populated roadmap under the preserved schema and planning policy; implementation
requires a separately scoped request.

## Dependency qualification in Phase 2 planning

ADR-025 policy is ACCEPTED; it cannot be used as a shortcut around component gates. Every applicable task names exact
DEP/CRATE/BIN records and DG-001–010 requirements, source revision/byte hash, target/product/features, distribution
scenario/channel and linking method. Distinguish implementation, real use, qualification and distribution edges. Gate
source/notice/relink deliverables and actual final binary closure separately from behavioral tests. A task that creates
original models/UI/fakes may proceed while a native release artifact is blocked; a task that inserts an unknown-rights
binary into a release may not. Retain all optional/local/alternate features as remediation/permission/qualification
coverage, never silently remove them.

Planning must allocate target-compatible IDevice rebuild/qualification under existing backend/floor, actual
remote/native and selected/unselected product factoring, DEP-053 closure and DEP-011 exclusion, opaque ADI
rights/integrity prerequisites, corresponding-source/notices, LGPL relink materials, MPL/data/compiler runtime coverage,
source content/companion boundaries and per-release compliance. These are required planning dimensions, not populated
implementation tasks. No new broad licensing policy needs invention: exact remaining external evidence/owner/deadline is
already in DG gates. Any genuinely new component/grant/channel uses accepted Structure dependency-change control and
updates the same four authorities.

## Source-to-architecture reconciliation

The Phase 2 baseline is main `dev` at `4e626912a455c837349c4b59a300d8a3f4549441`, initially clean, with only
`.gitignore` and documentation tracked outside references; no application/package/project files exist. SideStore remains
`cd260851ae99bf1fc946b123db24e89c8cd21dc6`. All 24 inspected main/reference/source/submodule HEADs and statuses were
captured; AltSideStore was checked for integrity only and is absent from implementation evidence. Pre-existing `.build`
caches were excluded from reference enumeration; a broken alternate-object path in an inherited AltSideStore cache was
observed, not repaired or used. No resolver/indexer/native binary was executed.

The four authorities were inspected with their full registries parsed. All 14 audit
behavior/security/adoption/validation sources inform the crosswalk below. Exact EV entry files plus focused dependency
source units were reopened; paths, owning revision, symbol/line and file SHA256 are in the source catalog. Focused body
inspection reconfirmed separate refresh/sign/upload paths, stored-token restoration, profile fallback, unprotected P12
builder, unsafe archive/provider boundaries, native verifier/Finished gaps and helper copy/promotion. This is not an
independent line-by-line re-audit of every native engine or every UI helper. Each task retains its own full source
review requirement before reuse.

No inventory discrepancy required deleting, renumbering or reopening an accepted contract. The original planning inventory recorded 179
FEAT,187 SET,42 WF,18 M/CON-M,26 ENT,20 P,36 EV,26 ADR,16 T,14 G,24 Q,10 DG,51 DEP,609 CRATE and10 BIN records. Material
source/design differences become explicit work: byStore source defaults differ only by accepted overrides;
local/unselected static links need factoring; iOS17 IDevice/iOS26.5 Unicorn bytes are incompatible with floor15; backend
readback needs actual ABI support; old
placeholders/inert/legacy/exploit flags are not working product behavior. No future OS/service availability is inferred
from a pinned conditional.

[ADR-034](../DECISIONS.md#adr-034) retires four unimplemented positions. The governance registry keeps
their identity and last pre-decision revision. The checker counts each reserved slot once, outside the active
graph, readiness, acceptance transfers and validation obligations. Later positions and checkpoints keep
their numbers. Historical inventory counts describe the dates of their assessments.

Source confirmation is distinguished from accepted byStore behavior and future runtime evidence. Unsafe original
behavior is a negative regression, never a mandatory vulnerability or golden success fixture. All
optional/hidden/disabled/experimental/legacy/platform/helper/native capabilities remain allocated. A full-parity release
cannot substitute a smaller remote-only or single-backend feature set without the accepted explicit
equivalent-compatibility procedure.

### Historical receipts and written release policy

An implemented task may have passing local execution while retaining required later qualification. For positions
001–042, an unchanged original local gate can use refreshed evidence for the exact named inputs. When the original
gate belongs to a future integration, device or release owner, a separate `LOCAL-SCOPED` obligation records only
the task's executable host, build or source-inspection slice. Retain the earlier receipts and every applicable
integration, real-use and distribution obligation. (The local-test column is N/A when there is no applicable local
obligation.)

[BST-VAL-0050](tasks-314-351.md#bst-val-0050) verifies the written project-owner policy within the DG-001 distribution
lane. The policy is an input to channel qualification and release assembly. It has no signed artifact or release
authority. Historical DG-001 cells that asked only for the written policy may consume its matching authorization
receipt. Keep any cell requiring actual target, grant and corresponding-source evidence with the final artifact
qualification owner. DG-002–010, channel, pre-sign closure, signing and independent install checks stay with their
original task boundaries. Release-only evidence cannot satisfy or revoke an unrelated implementation output.

## Execution strategy and graph semantics

Task specifications own the dependency edges, their required outputs, evidence, owners and `blocks` stages. The
[canonical index](task-index.md#canonical-execution-sequence) derives its order from those edges. The execution batch
table supplies stable membership and tie preferences. Order batches and their members topologically, using the
previous listed order and then the stable ID to break ties among available nodes. Batch IDs, milestone numbers and
task-file ranges do not encode execution positions.

The `redistribution_release` list identifies distribution inputs. The graph schedules all declared task handoffs so
later validation and release receipts have a place in the plan. The `implementation` stage alone controls task-output
readiness for starting implementation. Capability and external data predicates still require their own scoped evidence.

A task consumes the named predecessor artifacts and scoped checks. The index counts undelivered implementation
producers using the recorded status, which is a planning signal. READY also requires review of the actual output,
contract scope and applicable prerequisites. DRAFT can remain after the graph inputs are delivered if the exact scope
or evidence needs review. BLOCKED names the missing implementation input or external decision. Runtime gate rows refer
to exact target and mode cells. Remote Anisette acceptance remains separate from the aggregate local and remote G03
gate.

Existing `Unimplemented producer outputs` blocker strings and `No current application files exist` path notes record
their planning snapshot. Use the typed stages and current index for live producer readiness. Preserve those recorded
blockers and all separately named external or validation gates when updating a task. Integration tests use the
workspace's ByStoreIntegrationTests target. Each task that creates an app-hosted XCTest needs the workspace target
as an implementation prerequisite, directly or through an earlier implementation edge. Name any concrete interface,
fixture or runner compiled by the suite. Record Xcode target membership in the task paths. Device suites use the
separate opt-in [physical-device validation contract](execution-contract-and-validation.md#physical-device-validation).
Actual signing, service, grant and hardware evidence stays at the required validation or distribution stage.

Interpret the existing edge categories by the output consumed.

| Review classification | Existing representation                                        | Execution rule                                                                                                                |
|-----------------------|----------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------|
| HARD                  | implementation                                                 | Consume the exact compiled contract, code, fixture or adapter output and its local checks.                                    |
| CONTRACT              | decisions and implementation when a typed interface must exist | Use the accepted decision or named port and scope. Synthetic fakes suffice where the task has no real effect.                 |
| VALIDATION            | validation and data_configuration_capability                   | Require the scoped prior evidence at qualification or real use. A device, grant or service cell does not gate unrelated code. |
| RELEASE               | redistribution_release and named distribution decisions/data   | Require exact artifact, rights, channel, materials and parity evidence before release.                                        |
| ORDERING              | batches and milestone presentation                             | Use for coordination. No organizational-only prerequisite is added to the DAG.                                                |

Task records can consume different stages. The adjacency table lists the stages represented in each row. Each record
maps an individual edge to its exact stage. A predecessor can supply reviewed code and scoped passing local checks
while downstream integration/device/release validation stays open. A downstream qualification task must verify its
own prerequisites and evidence. Required checks still govern DONE. Inherited module-wide test, persistence and
external-use language applies only to the concrete task boundary, as specified by its scope and acceptance.
An implementation edge to APP-0004 consumes the reusable fixture/clock/fault seam and the scoped local checks.
The simulator execution receipt is needed for APP-0004 DONE and for tasks that actually consume simulator evidence.
For example, a pure DTO/transition or source inventory has no real effect, storage or FFI to exercise. It does
not claim those later checks have passed. Crosswalk validation owners may consume separate implementation and
qualification evidence.

No feature→its-own-validation-task back edge is introduced: the feature implements a port using synthetic inputs, and a
later qualification task consumes that implementation. Mandatory use restrictions remain in validation_gates/capability
predicates; they are not fictitious code prerequisites. Final parity audits every task output, mandatory evidence and
gate qualification. Its direct release edges are a
scheduling frontier over the other 351 tasks. All raw task edges are acyclic, as are the stage-specific handoffs.

Use the computed chain in the canonical graph. Independent work includes typed ports and pure configuration,
native source and toolchain evidence, fake-driven UI, and bounded catalog policies. Selected native repairs,
real operations, helper continuity and per-target/channel evidence converge before release.
