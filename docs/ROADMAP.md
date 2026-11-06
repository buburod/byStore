# byStore roadmap contract

Phase 1.6 • 2026-11-06 • **the exhaustive roadmap has not been generated**. There are **zero implementation tasks,
milestones or execution-order commitments** in this document. Phase 2 is a separately requested future task; the
template below is schema, not a placeholder task or authorization to implement.

## Purpose and full-parity requirement

Phase 2 will translate the complete
functional/setting/workflow/module/security/persistence/dependency/compatibility/test requirements into
implementation-ready tasks and dependencies. It must preserve **all SideStore functional capabilities**, including
optional/disabled/hidden/experimental/legacy/broken/external/native/background/device/OS-specific features. Runtime
uncertainty becomes an investigation/remediation/validation requirement, not a reason to delete a feature. This is not
an MVP roadmap.

Authoritative inputs:

| Document                                                                       | Authority when planning tasks                                                                                                                                                |
|--------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| [ARCHITECTURE.md](ARCHITECTURE.md)                                             | FEAT inventory, SET registry, WF sequences, M contracts, P state lifecycle, EV source/audit/dependency map, T test families, G runtime gates and Q open questions.           |
| [STRUCTURE.md](STRUCTURE.md)                                                   | Source organization, allowed dependencies, mandatory coding/concurrency/native/security rules, reuse workflow, review gates and Definition of Done.                          |
| [DECISIONS.md](DECISIONS.md)                                                   | Accepted design/dependency policies with component-specific integration/redistribution gates and separately retained runtime/external validation obligations.                |
| [REF.md](REF.md) and [14 immutable audits](ARCHITECTURE.md#reference-baseline) | Exact pinned source/dependency references, execution details, known limitations/security/license/native findings; old minimal-release omissions do not override full parity. |

Phase 2 must inspect the original source for each planned feature; these documents are a map, not permission to invent
implementation behavior. Findings that require refinement must update the same four documents and stable identifiers,
with new documentation only if explicitly authorized.

## Identification convention

Task ID shape: `BST-<DOMAIN>-<NNNN>` with stable domain code and zero-padded monotonically assigned number within the
domain. Codes reflect architectural responsibility (APP, CFG, ACC, ANI, POR, IDN, PRV, ART, CAT, DEV, OPS, BAK, JIT,
BGD, NTF, WGT, PST, DIA, VAL), with one primary owner per task. They are conventions, not populated tasks. Cross-module
tasks list participating modules explicitly and keep one accountable contract owner. Never recycle or renumber task IDs;
superseded tasks retain the replacement link.

FEAT/SET/WF/M/CON-M/ENT/P/EV/T/G/Q/ADR IDs retain the meanings in the authoritative documents. An “investigation” or
“validation”
task may have no code diff, but still needs explicit inputs, evidence, acceptance and dependency consequences. Avoid a
single vague “implement all settings/native/testing” task.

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

Each validation gate separately uses those statuses plus `applicable: true/false` and rationale; inapplicable is not a
substitute for a skipped required check. Aggregate FAIL takes precedence; otherwise IN_PROGRESS for active checks;
BLOCKED for unmet external prerequisites; NOT_RUN if none executed/no block; PASS only when all mandatory applicable
checks pass. A mixture of passed local checks and unexecuted device checks cannot aggregate PASS. Implementation may
remain IMPLEMENTED while validation is BLOCKED/NOT_RUN/FAIL; repair work moves implementation back IN_PROGRESS as
needed.

`DONE = implementation_status == IMPLEMENTED && validation_status == PASS && all mandatory applicable acceptance/gates have current evidence && traceability/review/documentation pass && no unresolved blocker for the task scope`.
DONE is derived, never a manually selectable status. Cancellation/supersession is separate disposition with explicit
authorization/replacement and retained parity allocation, not extra implementation/validation states. Runtime
Created/Running/RecoveryRequired and contract ACCEPTED do not appear in these fields.

A task may finish local work while its required device gate remains NOT_RUN/BLOCKED; it is not DONE. Record
partial/unknown device effects in operation evidence, never rewrite acceptance to make a pass. All T/G execution in
Phase 1.5 is NOT_RUN; documentation checks have their own actual evidence.

## Dependency model

Each dependency must name a stable task/decision/validation requirement and classify why it is needed:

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

## Mandatory task fields and template

The following template is intentionally unpopulated. All expected file paths must be concrete when Phase 2 creates an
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

Required bidirectional crosswalks in the eventual roadmap:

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

Use [Structure's Definition of Done](STRUCTURE.md#definition-of-done)
and [Architecture's equivalence model](ARCHITECTURE.md#testing-and-functional-equivalence). A task is DONE only when its
specified scope/contracts/security/cancellation/recovery/state/config migrations and all applicable
local/integration/device/regression/documentation acceptance conditions have evidence. Implementation can finish before
runtime qualification; record the separate state. Unexecuted tests, uninspected release bytes, unaudited license grants
and unsatisfied Apple/device prerequisites remain explicit gates.

No claim that the whole app has parity until every retained FEAT/SET/WF and supported matrix is qualified or an
explicitly authorized equivalent compatibility decision is accepted. Phase 1 planning completion is unrelated to app
implementation completion.

## Phase 2 generation requirements

When separately requested:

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

Stop after Phase 1.5 now. Do not populate this template, invent tasks, begin implementation, change reference
audits/source/dependencies, run builds/application tests or create commits under this request.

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
task DAG cycles. Do not infer coverage from a task title alone. Counts derive from populated tasks only; there are zero
now.

Accepted-contract changes
use [Structure change control](STRUCTURE.md#documentation-authority-and-contract-change-control), updating affected
tasks and validation impact in this same file. No new API/contract/test/migration/integration/design/investigation
Markdown files or planning directories unless user explicitly authorizes them. Ordinary source doc comments remain
allowed. This file remains an unpopulated schema and planning policy, ready for separately requested exhaustive roadmap
generation.

## Dependency qualification in Phase 2 planning

ADR-025 policy is ACCEPTED; it cannot be used as a shortcut around component gates. Every applicable task names exact
DEP/CRATE/BIN records and DG-001–010 requirements, source revision/byte hash, target/product/features, distribution
scenario/channel and linking method. Distinguish implementation, real use, qualification and distribution edges. Gate
source/notice/relink deliverables and actual final binary closure separately from behavioral tests. A task that creates
original models/UI/fakes may proceed while a native release artifact is blocked; a task that inserts an unknown-rights
binary into a release may not. Retain all optional/local/alternate features as remediation/permission/qualification
coverage, never silently remove them.

Planning must allocate target-compatible IDevice rebuild/qualification under existing backend/floor, actual
remote/native and selected/unselected product factoring, Unicorn GPLv2 combination resolution, opaque ADI
rights/integrity prerequisites, corresponding-source/notices, LGPL relink materials, MPL/data/compiler runtime coverage,
source content/companion boundaries and per-release compliance. These are required planning dimensions, not populated
implementation tasks. No new broad licensing policy needs invention: exact remaining external evidence/owner/deadline is
already in DG gates. Any genuinely new component/grant/channel uses accepted Structure dependency-change control and
updates the same four authorities.
