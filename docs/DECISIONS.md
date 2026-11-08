# byStore architecture decision register

Phase 2 • 2026-11-06. Architecture decisions, not implementation/runtime evidence. [ARCHITECTURE](ARCHITECTURE.md)
owns contracts, [STRUCTURE](STRUCTURE.md) implementation rules, [ROADMAP](ROADMAP.md) planning/status. No implementation
tasks are executed by this documentation phase; planned tasks are in ROADMAP.md.

## Status and change policy

ACCEPTED means a justified byStore choice has been established. PROPOSED is a candidate not yet adopted; PENDING means
essential decision evidence missing; REJECTED and SUPERSEDED preserve history and replacement pointers. Runtime/external
qualification is separate and may remain RUNTIME_PENDING/EXTERNAL_PENDING on an ACCEPTED decision. Contract statuses
(ACCEPTED/PROPOSED/VALIDATION_PENDING/SUPERSEDED) are in Architecture. The seven evidence labels there govern
source/design claims here.

Phase 1 counts were 10 ACCEPTED / 11 PROPOSED / 5 PENDING; Phase 1.5 reached 25 ACCEPTED / 0 PROPOSED / 1 PENDING. Phase
1.6 accepts ADR-025 as enforceable policy: **26 ACCEPTED / 0 PROPOSED / 0 PENDING**. Individual component
integration/redistribution can remain conditional or blocked; no license grant or release PASS is created by this count.
No other ADR body was rewritten and no decision IDs were added/renumbered.

Every accepted-contract change
follows [Structure change control](STRUCTURE.md#documentation-authority-and-contract-change-control); do not silently
replace it or add a separate contract document. User’s Phase 1.5 instruction authorizes this consolidation; future
implementation-specific choices compatible with the contracts do not require new ADRs.

## Register index

| ID / title                                                               | Status   | Contract impact                                   |
|--------------------------------------------------------------------------|----------|---------------------------------------------------|
| [ADR-001 — Independent byStore project](#adr-001)                        | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-002 — Pinned SideStore is primary behavioral reference](#adr-002)   | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-003 — Complete functional parity](#adr-003)                         | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-004 — Independent UI and navigation](#adr-004)                      | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-005 — Progressive validated development](#adr-005)                  | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-006 — Reuse before unnecessary specialized rewrite](#adr-006)       | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-007 — Modular ownership and explicit contracts](#adr-007)           | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-008 — Separate implementation from runtime qualification](#adr-008) | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-009 — Four-document architecture and planning authority](#adr-009)  | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-010 — Swift, UI, packages and deployment floor](#adr-010)           | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-011 — tvOS and inherited platform branches](#adr-011)               | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-012 — Independent persistence model](#adr-012)                      | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-013 — Device backend and trust/readiness](#adr-013)                 | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-014 — External LocalDevVPN boundary](#adr-014)                      | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-015 — Anisette provider and ADI policy](#adr-015)                   | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-016 — Signing and provisioning adapters](#adr-016)                  | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-017 — Identity and account transfer protection](#adr-017)           | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-018 — Archive engine and immutable input protections](#adr-018)     | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-019 — Operation journal, identities and recovery](#adr-019)         | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-020 — Background budgets and keepalive parity](#adr-020)            | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-021 — App Groups, Keychain and widget projections](#adr-021)        | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-022 — Backup and restoration architecture](#adr-022)                | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-023 — JIT and developer integration](#adr-023)                      | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-024 — Catalog, legacy and dormant surfaces](#adr-024)               | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |
| [ADR-025 — Dependency distribution, licenses and provenance](#adr-025)   | ACCEPTED | Policy accepted; component/release gates retained |
| [ADR-026 — Testing, FFI and completion evidence](#adr-026)               | ACCEPTED | DESIGN_ACCEPTED; qualification separate           |

<a id="adr-001"></a>

## ADR-001 — Independent byStore project

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** User-selected Option A requires an independent application, persistence model, architecture and UI.

**Options considered:** Rename a full SideStore clone; fork then delete; independent project with controlled reuse.

**Decision:** Create an independent project and incorporate cohesive validated units rather than clone-and-rename.

**Rationale / evidence boundary:** Directly established by the Phase 1 instruction; preserves control of boundaries and
product identity.

**Consequences:** Existing reference checkouts remain read-only. Bootstrap/source reuse still carries integration and
license obligations.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-17](ARCHITECTURE.md#ev-17), [EV-32](ARCHITECTURE.md#ev-32). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Review source organization and diff; no byStore implementation exists to validate yet.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-002"></a>

## ADR-002 — Pinned SideStore is primary behavioral reference

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** User specifies official SideStore commit; older fork is not intended foundation.

**Options considered:** Official pinned source; mutable upstream; AltSideStore; historical AltStore only.

**Decision:** Use cd260851ae99bf1fc946b123db24e89c8cd21dc6 and audited exact dependency revisions. Exclude AltSideStore
implementation reference.

**Rationale / evidence boundary:** Exact source baseline makes evidence reviewable; inherited functionality may be
understood via historical audit then verified in official current tree.

**Consequences:** Future pin changes require explicit diff/behavior/dependency review; current platform behavior can
drift and needs runtime evidence.

**Relevant source evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-36](ARCHITECTURE.md#ev-36). The accepted mission
constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** HEAD/lockfile consistency and per-task original-source inspection.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-003"></a>

## ADR-003 — Complete functional parity

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** Objective is all SideStore capabilities, not MVP or minimal signer.

**Options considered:** Core install/refresh only; drop complex/legacy settings; full capability inventory and
equivalent replacements.

**Decision:** Preserve every FEAT/SET/WF requirement, including optional/disabled/hidden/experimental/broken/legacy
surfaces.

**Rationale / evidence boundary:** Explicit product requirement; complexity or an older audit minimal-release suggestion
cannot remove functionality.

**Consequences:** Unavailable behavior is recorded with evidence and compatibility/replacement decision; no claim of
runtime parity now. Granularity can be refined without losing IDs.

**Relevant source
evidence:** [EV-17](ARCHITECTURE.md#ev-17), [EV-19](ARCHITECTURE.md#ev-19), [EV-22](ARCHITECTURE.md#ev-22), [EV-23](ARCHITECTURE.md#ev-23), [EV-25](ARCHITECTURE.md#ev-25), [EV-28](ARCHITECTURE.md#ev-28), [EV-31](ARCHITECTURE.md#ev-31), [EV-35](ARCHITECTURE.md#ev-35).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Bidirectional inventory/settings/target/workflow closure and eventual full acceptance
matrix.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-004"></a>

## ADR-004 — Independent UI and navigation

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** Functional equivalence does not require SideStore storyboard/controller/view hierarchy.

**Options considered:** Copy UI/navigation; independently design UI around user workflows.

**Decision:** Use independent presentation, preserving inputs/choices/results/settings/errors and all capabilities.

**Rationale / evidence boundary:** Explicit task strategy; avoids historical managed-object/global-manager coupling in
views.

**Consequences:** UI technology and minimum OS are accepted in ADR-010, with G01 qualification separate;
accessibility/editor/intent parity needs tests.

**Relevant source
evidence:** [EV-03](ARCHITECTURE.md#ev-03), [EV-19](ARCHITECTURE.md#ev-19), [EV-22](ARCHITECTURE.md#ev-22), [EV-31](ARCHITECTURE.md#ev-31).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** User-visible workflow/setting coverage and UI/accessibility acceptance, not screenshot
identity.

**Related modules:** M01,M02,M09,M11,M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-005"></a>

## ADR-005 — Progressive validated development

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** Specialized functionality and physical-device constraints make a large untested rewrite unreliable.

**Options considered:** Single broad implementation; reduced MVP; progressive evidence-backed full-parity slices.

**Decision:** Implement bounded authorized slices with appropriate baseline/negative/regression/device evidence;
preserve complete final scope.

**Rationale / evidence boundary:** Explicit user direction; sequencing is not a license to omit advanced capabilities.

**Consequences:** Local implementation and operational qualification remain separately tracked; no detailed sequencing
is generated in Phase 1.

**Relevant source evidence:** [EV-17](ARCHITECTURE.md#ev-17), [EV-36](ARCHITECTURE.md#ev-36). The accepted mission
constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Per-slice Definition of Done and cross-flow regressions in later implementation.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-006"></a>

## ADR-006 — Reuse before unnecessary specialized rewrite

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** Auth/provision/signing/device/archive logic is complex and audit-rich.

**Options considered:** Blind copy; wholesale rewrite; controlled direct/adapted reuse with explicit
compatibility/security gates.

**Decision:** Prefer validated specialized reuse; reimplement orchestration/UI/state where independence improves
ownership.

**Rationale / evidence boundary:** Explicit reuse principle and actual dependency boundaries.

**Consequences:** Known defects are not resolved by a wrapper; repair/replacement/verification and license/provenance
remain mandatory.

**Relevant source
evidence:** [EV-07](ARCHITECTURE.md#ev-07), [EV-10](ARCHITECTURE.md#ev-10), [EV-12](ARCHITECTURE.md#ev-12), [EV-14](ARCHITECTURE.md#ev-14), [EV-36](ARCHITECTURE.md#ev-36).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Baseline fixtures, independent output/device equivalence and exact reuse
classification for each incorporated unit.

**Related modules:** M03–M13,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-007"></a>

## ADR-007 — Modular ownership and explicit contracts

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** User requires business/UI separation, cohesive modules, no cycles, no uncontrolled globals/hidden
dependencies.

**Options considered:** Historical managers everywhere; package per type; explicit responsibility modules with small
physical package count.

**Decision:** Accept CON-M01–CON-M18 and ENT-01–26; 18 logical owners in four packages, not one package per
responsibility. Explicit acyclic port dependencies, business-owner writes, M17 mechanics, minimal shared DTOs and three
typed workflow owners.

**Rationale / evidence boundary:** Source globals/reentrancy/managed-object coupling justify independent boundaries;
actual consumers justify ports, not every implementation type.

**Consequences:** Domain values/contracts first; M12→M11 and M03→M05, never reverse; composition fans out committed
events.

**Relevant source
evidence:** [EV-06](ARCHITECTURE.md#ev-06), [EV-17](ARCHITECTURE.md#ev-17), [EV-32](ARCHITECTURE.md#ev-32). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** G01/G08/G13; T01/T07/T15/T16.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-008"></a>

## ADR-008 — Separate implementation from runtime qualification

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** No source audit, wrapper or compile result proves Apple/device acceptance.

**Options considered:** Single Done checkbox; multiple evidence levels with explicit unmet gates.

**Decision:** Use SOURCE_VERIFIED/DOCUMENTED/INFERRED/DESIGN_ACCEPTED/DESIGN_PROPOSED/RUNTIME_PENDING/EXTERNAL_PENDING;
contract acceptance, implementation state and validation state are separate. DONE is derived only after mandatory gates
pass.

**Rationale / evidence boundary:** Static audit cannot establish runtime compatibility; this consolidation chooses
interfaces without pretending to execute them.

**Consequences:** No pending runtime gate forces an already justified architecture back to PROPOSED.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-17](ARCHITECTURE.md#ev-17), [EV-36](ARCHITECTURE.md#ev-36). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** All T/G evidence; ROADMAP independent status schema.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-009"></a>

## ADR-009 — Four-document architecture and planning authority

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** User authorizes exactly four files and forbids source/reference/audit changes, builds/tests/commits and
full roadmap now.

**Options considered:** Extra inventory/report/diagram files; implementation; four coherent documents only.

**Decision:** Maintain exactly ARCHITECTURE.md, STRUCTURE.md, DECISIONS.md and ROADMAP.md for architecture/planning,
directly under docs. Existing REF/audits are reference material. No additional
contract/design/investigation/test/migration/planning Markdown or directories without explicit user authorization.

**Rationale / evidence boundary:** Permanent documentation authority prevents parallel/competing specs; user expressly
permits ordinary code API comments.

**Consequences:** Accepted-contract change protocol and four-document placement are mandatory in Structure; no full
roadmap tasks in Phase 1.5.

**Relevant source evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-31](ARCHITECTURE.md#ev-31). The accepted mission
constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Link/ID/DAG/coverage/integrity documentation checks; no source/build changes.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-010"></a>

## ADR-010 — Swift, UI, packages and deployment floor

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Source app targets declare iOS/tvOS15 and mixed Swift5/6; availability-specific intents/widgets/debug
features and newer toolchain annotations exist.

**Options considered:** UIKit-only copied architecture; SwiftUI-first with bridges; raise minimum OS; retain iOS15 with
guarded features.

**Decision:** Select Swift6 language/strict concurrency, SwiftUI with UIKit bridges, iOS15 deployment floor with guarded
newer API paths, four physical packages and app/widget/replacement-helper targets. Qualify exact installed
Xcode/toolchain and binary slices at implementation G01.

**Rationale / evidence boundary:** iOS15 retains reference behavior; raising floor without need discards compatibility;
Domain/Workflows/Infrastructure/shared DTO products keep reuse bounded.

**Consequences:** Availability factoring may be required; failure at G01 is explicit remediation or an authorized ADR
change, not silent floor drift. No build was run.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-22](ARCHITECTURE.md#ev-22), [EV-29](ARCHITECTURE.md#ev-29), [EV-31](ARCHITECTURE.md#ev-31), [EV-36](ARCHITECTURE.md#ev-36).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q01; T01/T14/T16, G01.

**Related modules:** M01,M02,M08,M10,M16. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-011"></a>

## ADR-011 — tvOS and inherited platform branches

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Main/helper advertise tvOS and source has web transfer/Top Shelf; product goal is iOS and no separate Top
Shelf target/apps route exists.

**Options considered:** Promise all tvOS source works; silently omit; retain explicit compatibility requirements and
decide platform product scope.

**Decision:** Keep iOS as primary application delivery; preserve tvOS web transfer/Top Shelf requirements in
availability-specific acquisition/projection adapters and eventual platform target qualification. Top Shelf requires a
separate target before it can be reported implemented; unmatched apps route is diagnosed, not false success.

**Rationale / evidence boundary:** Inspected project has three products, conditional tvOS branches and no Top Shelf
product; source presence does not justify a current compatibility claim.

**Consequences:** No new platform target now; Phase 2 allocates all branches and platform-specific tests. iOS contracts
do not wait on tvOS hardware.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-35](ARCHITECTURE.md#ev-35), [EV-30](ARCHITECTURE.md#ev-30). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q02; G14 target/availability/listener/route/device evidence.

**Related modules:** M01,M10,M16. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-012"></a>

## ADR-012 — Independent persistence model

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Reference uses relational Core Data/catalog/installed state plus several secret/file stores and 19-entity
v17_7 heritage.

**Options considered:** Copy schema/migrations; JSON-only; SwiftData; raw SQLite; fresh Core Data + protected
files/vault.

**Decision:** Accept fresh Core Data model with SQLite store, private Application Support, typed owner repositories and
journal/outbox/lock transactions; system Security vault; protected files; versioned JSON config/widget/helper/export
DTOs. No automatic SideStore database import.

**Rationale / evidence boundary:** Relational source catalog/installed/journal needs and retained floor justify Core
Data over JSON-only, SwiftData or custom SQLite.

**Consequences:** ENT identity constraints and P families are normative. Migrate exclusively, preserve last-good store,
stage vault/files then atomically promote refs; no distributed atomicity claim.

**Relevant source
evidence:** [EV-19](ARCHITECTURE.md#ev-19), [EV-20](ARCHITECTURE.md#ev-20), [EV-32](ARCHITECTURE.md#ev-32). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q24; T15/T16, G08/G13; migration/disk-full/vault-loss tests.

**Related modules:** M17 plus domain owners. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-013"></a>

## ADR-013 — Device backend and trust/readiness

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Runtime default is IDevice; Minimuxer static product also links C/RPK/EMProxy. IDevice has trust/ABI flaws;
C RP path is blocked and not a proven fallback.

**Options considered:** IDevice only; C only; both with auto fallback; capability boundary with one qualified selection.

**Decision:** Select repaired IDevice through adapted/factored Minimuxer as first backend. Stable capability gateway
supports explicit alternate selection only when separately qualified; no automatic fallback. Seven independent readiness
facts and expected cryptographic peer binding precede service-specific mutations.

**Rationale / evidence boundary:** Source default IDevice is real; C RP facade and cachedUDID guards block ordinary
bootstrap; TLS/RP defects require native changes, not wrappers.

**Consequences:** Capabilities carry backend/artifact/OS/protocol/route/service qualification; native query adapter must
provide installed/profile readback. Package factoring is later source work, not claimed done.

**Relevant source
evidence:** [EV-04](ARCHITECTURE.md#ev-04), [EV-05](ARCHITECTURE.md#ev-05), [EV-25](ARCHITECTURE.md#ev-25), [EV-36](ARCHITECTURE.md#ev-36).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q03/Q05/Q06/Q17/Q23; T07–T09, G05/G06/G08/G13.

**Related modules:** M10,M11,M13,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-014"></a>

## ADR-014 — External LocalDevVPN boundary

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** User explicitly directs external application treatment; source confirms separate app/provider and URI
contract.

**Options considered:** Embed/copy Network Extension; external LocalDevVPN app; other external compatible route.

**Decision:** LocalDevVPN is a separately installed external app with consented enable/disable URI and return
navigation; reobserve route/authenticated protocol/service after return. No embedded Network Extension selected. EMProxy
is a distinct optional default-off WireGuard reflection adapter.

**Rationale / evidence boundary:** LocalDevVPN provider reflects IPv4 packets; its callback delay and utun/TCP
heuristics do not prove authenticated device service readiness.

**Consequences:** External configuration/connection may be unknown to byStore; operation predicates require actual
route/service facts. Existing VPN replacement is explicit.

**Relevant source
evidence:** [EV-03](ARCHITECTURE.md#ev-03), [EV-05](ARCHITECTURE.md#ev-05), [EV-36](ARCHITECTURE.md#ev-36). The accepted
mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q04; G05/G06/G14 and optional EMProxy key/bind/stop validation.

**Related modules:** M01,M10. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-015"></a>

## ADR-015 — Anisette provider and ADI policy

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** SideStore offers local/on-device and remote modes; local obtains native libraries/Apple provisioning;
remote exposes identifier/blob/provisioning to operator.

**Options considered:** Remote-only default; local default; explicit provider interface supporting both with separately
qualified adapters.

**Decision:** Choose explicit user-consented remote HTTPS/WSS provider mode initially; no built-in operator is silently
trusted. Local/remoteODA mode retained but disabled until artifact/hash/provenance/rights/bounds/runtime gates pass. ADI
isolated by installation+account/attempt+provider revision, not team.

**Rationale / evidence boundary:** Source remote provider and local ADI share Apple acquisition, but local
downloads/executes absent opaque libraries; provider trust cannot be inferred.

**Consequences:** No auto failover or cross-account blob reuse; fresh exchange OTP, immutable headers, generation
invalidation, scoped retention. Source default local=true deliberately overridden safely.

**Relevant source evidence:** [EV-08](ARCHITECTURE.md#ev-08), [EV-07](ARCHITECTURE.md#ev-07). The accepted mission
constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q10/Q19/Q20/Q23; T02/T03/T07, G02/G03/G13/G14.

**Related modules:** M03,M04,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-016"></a>

## ADR-016 — Signing and provisioning adapters

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** SideSign already supplies auth/portal/models/signer over CodeSignKit; exact profile/key/entitlement and
verification findings prevent blind adoption.

**Options considered:** Reuse everywhere; direct CodeSignKit; rewrite crypto; separated adapters with repaired policy
and independent verification.

**Decision:** Adapt SideSign auth/Portal and CodeSignKit signer behind independent contracts; exact per-bundle
profile/entitlement map, key correspondence, native signing repairs and independent full verification. Profile-only
renewal never invokes signer/AFC.

**Rationale / evidence boundary:** Signer first-profile fallback, P12 defects and incomplete verifier output are direct
findings/audit-backed blockers to blind reuse.

**Consequences:** Provisioning policy owns IDs/groups/extensions; signing owns bytes; M11 commits observed device
results. Current raw engines not qualified.

**Relevant source
evidence:** [EV-07](ARCHITECTURE.md#ev-07), [EV-10](ARCHITECTURE.md#ev-10), [EV-12](ARCHITECTURE.md#ev-12), [EV-14](ARCHITECTURE.md#ev-14), [EV-17](ARCHITECTURE.md#ev-17), [EV-18](ARCHITECTURE.md#ev-18).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q11/Q12/Q16/Q21; T04/T06/T09, G02/G04/G07/G08/G13.

**Related modules:** M03,M05,M06,M07,M08,M11. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-017"></a>

## ADR-017 — Identity and account transfer protection

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Current P12 password export is ineffective, importer omits MAC/key match, app embeds identity; sideconf
outer PBKDF2/AES-GCM is a distinct actual envelope.

**Options considered:** Keep unsafe P12 names; reviewed standard P12 implementation; versioned authenticated encrypted
transfer; eliminate user export (rejected by parity).

**Decision:** Accept authenticated BSTX v1 account/identity envelope, safe conventional encrypted+MACed P12 export and
constrained legacy .sideconf/P12 import as specified in Architecture. Candidate validation and owner-approved atomic
visibility precede account switch; no key-bearing P12 in normal installed apps.

**Rationale / evidence boundary:** PKCS12Builder password unused/no MacData is SOURCE_VERIFIED; outer .sideconf GCM does
not secure standalone P12. Safe private-store continuity plus explicit protected reimport replaces key embedding.

**Consequences:** Use system cryptographic primitives, bounded KDF/parser parameters and independent format
interoperability tests; no plaintext export fallback. Vault/files staged before DB promotion; failed import leaves
active account unchanged.

**Relevant source
evidence:** [EV-10](ARCHITECTURE.md#ev-10), [EV-16](ARCHITECTURE.md#ev-16), [EV-24](ARCHITECTURE.md#ev-24), [EV-30](ARCHITECTURE.md#ev-30), [EV-32](ARCHITECTURE.md#ev-32).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q09; T04/T15, G04/G08/G13.

**Related modules:** M06,M12,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-018"></a>

## ADR-018 — Archive engine and immutable input protections

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** SideSign custom ZIP32 lacks containment/quotas and safe finalization; ZIPFoundation offers streaming/ZIP64
but lexical path checks alone are insufficient.

**Options considered:** Reuse unsafe facade; custom native ZIP engine; one ZIPFoundation base with strict
policy/no-follow writer; duplicate stacks per feature.

**Decision:** Select pinned ZIPFoundation container engine with bounded streaming root-confined descriptor writer, safe
link graph and explicit ZIP32/ZIP64/CRC/size/path policy for all archive consumers. Preserve immutable input;
transactional stage/promote and post-package verification.

**Rationale / evidence boundary:** SideSign unsafe append-path extraction and unbounded ZIP32 facade are not acceptable;
raw libdeflate is not a container engine.

**Consequences:** Default quotas and permitted symlink semantics fixed in CON-M08; corpus tuning changes resource
policy, never disables confinement. Transitive libdeflate stays until reviewed factoring.

**Relevant source
evidence:** [EV-13](ARCHITECTURE.md#ev-13), [EV-15](ARCHITECTURE.md#ev-15), [EV-23](ARCHITECTURE.md#ev-23), [EV-24](ARCHITECTURE.md#ev-24), [EV-25](ARCHITECTURE.md#ev-25), [EV-36](ARCHITECTURE.md#ev-36).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q12/Q22; T05/T06/T15, G04/G13.

**Related modules:** M08,M12,M13,M04. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-019"></a>

## ADR-019 — Operation journal, identities and recovery

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Original concurrency/state spans files/portal/device/Core Data; save failure can follow device success;
self-update stages shared metadata; cancellation is not native rollback.

**Options considered:** Transient pipelines only; one global ready Bool; immutable scoped command + durable phase/effect
ledger.

**Decision:** Accept unified
Created/Queued/WaitingPrerequisites/Running/Cancelling/Cancelled/Failed/Succeeded/Interrupted/RecoveryRequired reducer,
owner-specific plans, M17 journal/outbox/locks, per-effect receipts and frozen generations. Installed uniqueness is
(DeviceID,effective main bundle ID); account/team/source/signer are bindings/history.

**Rationale / evidence boundary:** External effects span Apple/device/DB and can succeed before local save or
cancellation. Source lacks durable universal recovery/readback.

**Consequences:** Dedup RequestID+plan; explicit conflict keys/parent lock token; reconcile unknown effects before
replay, no silent mutation rollback. Terminal retry creates linked new operation; self-update reconciles next launch.

**Relevant source
evidence:** [EV-02](ARCHITECTURE.md#ev-02), [EV-05](ARCHITECTURE.md#ev-05), [EV-16](ARCHITECTURE.md#ev-16), [EV-17](ARCHITECTURE.md#ev-17), [EV-18](ARCHITECTURE.md#ev-18), [EV-32](ARCHITECTURE.md#ev-32).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q08/Q15/Q16/Q17; T01/T08/T09/T11/T15, G07/G08/G09.

**Related modules:** M03,M10,M11,M12,M14,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-020"></a>

## ADR-020 — Background budgets and keepalive parity

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Source uses fetch/assertions/audio/location/Shortcuts/intents and cooperative app-running notifications;
plist processing alone does not establish BGTaskScheduler integration.

**Options considered:** Guarantee always-on; omit keepalive features; shared job service with bounded OS trigger
adapters.

**Decision:** M14 owns budgets/triggers/exactly-once OS callbacks; submits common M11 profile refresh, supports
foreground continuation and optional qualified audio/location/cellular modes with explicit restoration.

**Rationale / evidence boundary:** Source older extended task is audio playback; PipelineRunner UIKit assertion and
newer services are distinct. No found BGTaskScheduler call, no indefinite budget promise.

**Consequences:** Expiry stops new effects, journals/cancels safely, finishes OS token once; native owner drains
independently. Independent implementation/validation statuses retained.

**Relevant source
evidence:** [EV-02](ARCHITECTURE.md#ev-02), [EV-18](ARCHITECTURE.md#ev-18), [EV-26](ARCHITECTURE.md#ev-26), [EV-29](ARCHITECTURE.md#ev-29).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q14; T08/T13/T14, G11/G12.

**Related modules:** M11,M14,M15,M16. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-021"></a>

## ADR-021 — App Groups, Keychain and widget projections

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Original shares DB/cache/backups and uses synchronizing fixed Keychain slots; widgets already consume
minimal Codable snapshot and OS configuration.

**Options considered:** Shared full DB/vault; private DB/vault with minimal widget DTO; separate helper transfer group
when authorized.

**Decision:** Accept private DB/vault, non-synchronizable afterFirstUnlockThisDeviceOnly Keychain and protected files;
separate minimal widget group and nonce-scoped helper transfer group, no secret/shared DB. ProductIdentity manifest
freezes exact deploy identifiers before first data release.

**Rationale / evidence boundary:** Original shared DB/global sync vault exposes more than widgets need; folders inside
one group do not isolate members.

**Consequences:** Group topology is decided; actual Apple-issued grants/team/profile continuity remain qualification.
Refused grants return unsupported capability for that cell, not fallback exposure.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-23](ARCHITECTURE.md#ev-23), [EV-28](ARCHITECTURE.md#ev-28), [EV-29](ARCHITECTURE.md#ev-29), [EV-32](ARCHITECTURE.md#ev-32).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q08/Q15/Q19; T14/T15, G04/G08/G09/G12/G13/G14.

**Related modules:** M03,M06,M10,M12,M16,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-022"></a>

## ADR-022 — Backup and restoration architecture

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Nonlegacy backup/deactivate/activate/restore install SideBackup under target identity; helper copies
Documents/Library/groups with skip/retry behavior; source has callback/private launcher weaknesses.

**Options considered:** Treat backup as optional; direct House Arrest/native substitute; adapted helper replacement with
durable manifest/recovery.

**Decision:** Select separate replacement-helper application target for backup/restore/deactivate/activate, scoped
manifest v1 with per-entry hash/completeness, one-use nonce callback, pinned original payload and last-good
preservation.

**Rationale / evidence boundary:** BackupEngine copies target Documents/Library/authorized groups only after helper
replacement; an extension cannot preserve equivalent arbitrary target access. Unexpected skips currently can pass
callback.

**Consequences:** Incomplete manifest never authorizes automatic removal/deactivation. Restore partials require
recovery; private launcher isolated and unqualified until demonstrated. Account transfer remains separate.

**Relevant source
evidence:** [EV-17](ARCHITECTURE.md#ev-17), [EV-23](ARCHITECTURE.md#ev-23), [EV-24](ARCHITECTURE.md#ev-24), [EV-30](ARCHITECTURE.md#ev-30).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q08/Q09; T05/T11/T15, G04/G09/G13/G14.

**Related modules:** M11,M12,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-023"></a>

## ADR-023 — JIT and developer integration

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Source offers direct debug attach/detach plus iOS17+ SideJITServer; pre17 and personalized DDI paths exist,
with actual compatibility unproven.

**Options considered:** Assume all iOS17+ JIT broken; remove JIT; generic device engine; explicit capability-gated
developer adapter supporting required routes.

**Decision:** Select direct capability-gated JIT/image path first; external SideJITServer is explicit selected legacy
integration, not automatic fallback. Freeze OS/build/protocol/process identity, Developer Mode/unlock/image/service
prerequisites and evidence level.

**Rationale / evidence boundary:** Direct three-attempt/debug path and server string acknowledgement are
SOURCE_VERIFIED; actual dynamic-code execution and personalized image acceptance require device.

**Consequences:** Per-process ephemeral grant; legacy HTTP per-server consent, no HTTPS downgrade; legacy/personalized
image inputs distinct. Unsupported cells remain allocated remediation/validation.

**Relevant source evidence:** [EV-25](ARCHITECTURE.md#ev-25), [EV-36](ARCHITECTURE.md#ev-36). The accepted mission
constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q07; T07/T12, G05/G06/G10/G13.

**Related modules:** M08,M10,M13,M15. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-024"></a>

## ADR-024 — Catalog, legacy and dormant surfaces

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Rich source schemas, tracks/screenshots/permissions/news, special app IDs, pledge defaults false,
unconsumed preferences, placeholders and tvOS unmatched route coexist.

**Options considered:** Copy inherited schema/UI; delete dormant features; independent model retaining observed
capability/schema and explicit unavailable decisions.

**Decision:** Independent source/catalog/releases/update model with SourceURLIdentity v1, SourceID scoped app IDs,
immutable releases and current installed slot separation. Explicit deterministic version/channel policy, atomic
last-good merge/removal and cache invalidation. Retain legacy/inert/pledge/marketplace/platform fields without inventing
auth consumers.

**Rationale / evidence boundary:** Source uses normalized URL identity, declared groupID metadata, version/build
sentinel and forced-off pledge requirement; duplicate bundle IDs do not prove same source or installed identity.

**Consequences:** Preserve every existing FEAT/SET/WF and compatibility state. Registry has unique
writer/scope/migration/effect for all 187 settings, safety default overrides explicit.

**Relevant source
evidence:** [EV-13](ARCHITECTURE.md#ev-13), [EV-19](ARCHITECTURE.md#ev-19), [EV-20](ARCHITECTURE.md#ev-20), [EV-21](ARCHITECTURE.md#ev-21), [EV-22](ARCHITECTURE.md#ev-22), [EV-31](ARCHITECTURE.md#ev-31), [EV-34](ARCHITECTURE.md#ev-34), [EV-35](ARCHITECTURE.md#ev-35).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q13/Q18; T01/T05/T10/T14, G01/G13/G14.

**Related modules:** M01,M02,M08,M09,M11,M12,M16. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and
scoped implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-025"></a>

## ADR-025 — Dependency distribution, licenses and provenance

**Status:** ACCEPTED. **Qualification:** Policy DESIGN_ACCEPTED; component integration/redistribution states remain
APPROVED/CONDITIONAL/BLOCKED per DEP/CRATE/BIN; release compliance NOT_VERIFIED. ACCEPTED does not supply absent grants,
resolve legal disputes or approve every dependency.

**Context:** Phase 1.5 left the entire decision pending because source-disclosure intent, exact grants/native licenses,
opaque ADI provenance and binary correspondence were incomplete. Phase 1.6 investigated exact pinned license/readme/file
notices/manifests/lockfiles, all 14 audit licensing/provenance findings, official release metadata/workflow records,
five downloaded XCFrameworks, two public ODA ELF inputs and 62 tracked native/debug/test payload paths (60 OpenSSL, two
Unicorn fixtures). Existing references/pins and accepted backend/contracts remain unchanged.

**Owner instruction / distribution model (updated 2026-11-08):** byStore is intended to be an independent, free,
publicly available, open-source iOS application. This resolves the project-level direction away from source-restricted
distribution. The project still has no LICENSE or selected per-target SPDX grant for the app, helper and widget; exact
license terms, source-delivery method and public IPA/channel route remain open under DG-001/007. The owner’s direction
does not license third-party code/assets, qualify copyleft combinations or itself provide corresponding source/build
materials for a release. This ADR does not silently choose owner copyright terms.

**Alternatives considered:** Treat public distribution/checksum/root license as blanket clearance (rejected); keep all
development blocked until every release artifact qualified (rejected); assume dynamic/process/external boundaries remove
copyleft (rejected); accept an enforceable component/target/scenario policy with exact blocking gates (selected); change
accepted backend solely for apparent licensing ease (rejected). Private experiments or user-supplied/native downloads
cannot manufacture missing rights.

**Decision:**
Adopt [Architecture dependency licensing and redistribution policy](ARCHITECTURE.md#dependency-licensing-and-redistribution-policy),
including stable DEP component dispositions, CRATE exact-version inventory, BIN artifact evidence and DG-001–010 gates.
Track policy acceptance, component integration, component redistribution and per-release qualification independently.
Preserve licenses/notices/modification/patent conditions, corresponding source/relink/install materials where
applicable; inspect actual app/helper/widget/static/dynamic/native/resource closure, not just runtime settings.
Unknown-rights/unqualified binaries cannot silently enter release. Required legal/product notices/source/SBOM artifacts
in later authorized work are distinct from extra architecture/planning Markdown; exactly four planning authorities
remain.

**Specific findings and dispositions:**

- SideStore/Minimuxer and selected CodeSignKit/GSACryptoKit/AnisetteKit/RPK/EMProxy have AGPLv3 evidence; exact README
  extra scope/store prohibitions and individual copyright/vendor files are retained, not overridden by the root.
  SideSign pinned README explicitly declares GPL-3.0 and credits AltSign/PyDunk; no standalone license file does not
  equal no grant. Adopt only exact mapped units with retained notices; GPLv3/AGPLv3 combination is specifically
  permitted by §13, with distinct portion licenses preserved. Public free is not a source-disclosure exemption.
- IDevice root/core MIT and selected backend retained. Five official ZIP SHA256 values match manifests/published asset
  digests; release/workflow/source declarations and iOS binary metadata provide partial provenance, not a full build
  SBOM. IDevice includes AWS-LC0.39.0 native symbols and records iOS min17.0; target-compatible controlled
  build/ABI/source closure is required under DG-003/005 and existing G01/G06/G13. No build occurred.
- Unicorn is blocked from the AGPL-linked release as presently supplied: pinned qemu/util/bitmap.c explicitly specifies
  GPLv2 and bitmap.c.o/_slow_bitmap_empty occur in inspected archive; LGPL header does not relicense it. Its iOS min26.5
  also conflicts with accepted iOS15. Obtain sufficient compatible rightsholder grants or a reviewed compatible
  implementation/path; rebuilding unchanged GPLv2-only code is not the license remedy. No automatic
  dynamic/user-input/process workaround.
- ADI .so inputs remain blocked: public ODA metadata supplied both AArch64 ELF files without rights/source/provenance
  material, and advertised versus decoded ZIP SHA256 conflict. Static inspection does not establish Apple origin or
  legal redistribution. DG-006 requires rights holder/authorized-distributor evidence, not a host checksum. No native
  code was run or Apple authentication/provisioning performed.
- Initial remote provider path must actually factor AnisetteKit remote/models from native Unicorn/ADI target closure; a
  runtime flag is insufficient. Preserve local/ODA parity requirements behind explicit gates. Minimuxer factoring must
  likewise keep unselected C/RPK/EMProxy out of initial link closure until selected/qualified. Device gateway
  API/backend choice is preserved.
- Optional C libraries are LGPL2.1-or-later at library-file level, while GPL tools are separately scoped. Provide
  covered source, notices, modifications and practical relink/replacement/terms for actual linkage. OpenSSL3.6.2 is a
  separately observed dynamic Apache2 framework; BIN-009 records its 60 checked-in runtime/intermediate/static/debug
  paths with exact hashes and partial provenance, including 20 exact official-ZIP member matches. BIN-010 excludes two
  unqualified regression executables from distributed runtime/support inputs; root historical GPL COPYING is not a
  blanket license for all C library bytes.
- Source/helper/widget copies retain their own obligations. The reference SideBackup.ipa is an absent-target symlink,
  not a verified helper binary. LocalDevVPN remains external with no code/binary redistribution; active custom StosVPN
  terms cannot be replaced casually by LICENSE-old MIT. SideJITServer is an external protocol integration, not a shipped
  server. Independent branding/resources and content-hosting rights remain separately reviewed.
- All 609 Cargo package versions were fetched/checksummed against four locks; 401 are main IDevice/EMProxy candidate
  versions, 208 auxiliary-only. Actual target/feature SBOM determines inclusion. Conjunctive AWS-LC/ring, MPL
  colored/webpki-roots, cbindgen, Unicode/data and Rust runtime notices are explicit, not inherited from parent MIT.
  Missing packaged notices have bounded recovery gates.

**Remaining external/legal evidence:** DG-001 owner final release/source terms; DG-002 exact inherited/extra README
grant/notice scope (relevant copyright holders/maintainers and qualified reviewer); DG-003/005 producer
build/feature/header/slice/source chain or controlled documented build; DG-004 sufficient Unicorn-compatible
grants/implementation and LGPL relink plan; DG-006 ADI lawful origin/rights; DG-007 concrete
channel/EULA/install-information interpretation. Deadlines and permitted independent work are in each gate. No external
person was contacted and no legal clearance asserted. These are individual inclusion/release qualifications, not an
unanswered architectural policy.

**Consequences:** Original domain/UI/store/fakes and legally permitted adapted source work proceed under accepted
contracts. No public release until its mandatory DG and runtime/security gates pass. Public corresponding-source route
is conditionally viable, source-restricted selected AGPL combination blocked without permissions/replacements; unknown
opaque code and incompatible native combination remain excluded from current distribution while full functional scope
stays allocated. No source/dependency update, rebuild, device operation, commit or Phase2 task was made here.

**Primary evidence:** [DEP/BIN/CRATE/DG register](ARCHITECTURE.md#dependency-licensing-and-redistribution-policy), exact
primary links
there; [SideSign pinned license declaration](../ref/SideStore/Dependencies/SideSign/README.md#L156); [Unicorn GPLv2 bitmap file](../ref/sources/unicorn/qemu/util/bitmap.c#L1); [AnisetteKit unconditional native manifest](../ref/sources/AnisetteKit/Package.swift#L12); [C LGPL library header](../ref/sources/libimobiledevice-xcframework/src/idevice.c#L1).
Public official release/workflow URLs and all artifact hashes are recorded in Architecture. Immutable audits retain
their original scope; this phase’s direct evidence supersedes their no-artifact-inspection limit only for the identified
files.

**Validation / related modules:** DG-001–010 plus unchanged G01/G03/G04/G05/G06/G09/G10/G13/G14;
M01/M03–M10/M12/M13/M16/M17 and release owner. Policy/document consistency checks only; no release or
application/runtime validation PASS implied. Future tasks include DEP/CRATE/BIN references, gate stage/evidence/owner,
exact linkage/source/notice outputs and separate implementation/validation state. No tasks populated.

<a id="adr-026"></a>

## ADR-026 — Testing, FFI and completion evidence

**Status:** ACCEPTED. **Qualification:** RUNTIME_PENDING for affected implementation gates; EXTERNAL_PENDING where
issued grants/artifacts/services are required.

**Context:** Only three native products declared, limited source tests and broad unexecuted native/runtime gates;
actors/Swift wrappers do not prove cancellation/memory safety.

**Options considered:** Compilation-only Done; mocks as hardware proof; layered executable tests and independent runtime
gates.

**Decision:** Use XCTest unit/integration/UI, Swift Testing only where selected toolchain supports it; deterministic
domain/adapter/fault fixtures, controlled native peers/sanitizers, independent signing verification and physical-device
gates. Statuses independent; DONE derived only when mandatory evidence passes.

**Rationale / evidence boundary:** Three upstream product targets/no connected app test target and known unsafe test
vectors cannot substitute for executed trustworthy coverage.

**Consequences:** FFI ownership matrix and bounded blocking executor precede native use; no interface-per-type/generic
repository/plugin framework. Tests exercise contract failures, not mirror implementation.

**Relevant source
evidence:** [EV-01](ARCHITECTURE.md#ev-01), [EV-17](ARCHITECTURE.md#ev-17), [EV-29](ARCHITECTURE.md#ev-29), [EV-32](ARCHITECTURE.md#ev-32), [EV-36](ARCHITECTURE.md#ev-36).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q21/Q22/Q23/Q24; T01–T16/G01–G14; all NOT_RUN here.

**Related modules:** M01–M18. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
implementation-vs-qualification dependencies; no tasks assigned in this phase.

## Revisit and exception protocol

Retain ADR IDs. Explain changed evidence, affected contracts/entities/features/settings/workflows and why compatible
implementation cannot solve the problem; compare alternatives and update all four authorities/impacted future tasks.
Accepted architecture cannot be weakened by a local TODO or a new Markdown file. Runtime incompatibility may require a
repaired adapter or explicit bounded unavailable matrix, not deletion of parity. License clearance requires actual
evidence, not architectural opinion.

## Phase 2 planning allocation

All 26 ADR policies and their individual bodies remain accepted. Their contract,
qualification and remaining-evidence implications are allocated
in [Roadmap decision/gate crosswalks](roadmap/crosswalks-workflows-contracts-decisions.md#decisions-tests-runtime-gates-and-questions);
historical references to unpopulated tasks describe the earlier phases. DG-001 owner source/channel commitment, exact
grants, native/security/artifact/device and redistribution qualifications remain separate from architectural acceptance.
No decision was reopened, no grant invented and no release cleared.

### Stabilization allocations

These allocations refine the accepted policies under the existing change control. Their acceptance is architectural.
Implementation and runtime evidence remain in the individual roadmap tasks.

| Accepted policy                                | Allocation and reason                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
|------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| ADR-007/010 — public Domain boundaries         | [BST-APP-0031](roadmap/tasks-001-038.md#bst-app-0031) publishes one DecisionPort over the delivered request and answer. M01 presents the prompt and the requesting owner validates and consumes it. The app maps SwiftUI scene phases to Domain. M03 owns the account transfer candidate consumed by M12.                                                                                                                                                                                                    |
| ADR-007/019 — operation lifecycle              | [BST-ART-0022](roadmap/tasks-120-157.md#bst-art-0022) publishes the common observation and recovery values for M08/M11/M12/M13. The M11 plan depends on M08 artifact values, so placing the common contract in the complete M11 port would make those port tasks depend on each other. BST-OPS-0001 stays the reducer and evidence producer. One committed event envelope gives replay its CAS cursor and terminal snapshot. M17 owns journal mechanics, and each owner chooses and authorizes its recovery. |
| ADR-012/017/021 — protected inputs and exports | [BST-PST-0010](roadmap/tasks-274-313.md#bst-pst-0010) publishes protected values ahead of the full M17 port. The business port producers need those values before they can publish the approval DTOs required by BST-PST-0009. The separate Domain slice avoids that cycle. Owner authorization, scoped borrow/expiry, secret redaction, vault and protected file isolation remain mandatory. Widget and helper wire schemas stay independent.                                                               |
| ADR-008/010/026 — device evidence              | [BST-APP-0014](roadmap/tasks-001-038.md#bst-app-0014) owns the opt-in app-hosted iOS device XCTest target and plan. All fourteen suites consume this runner. Signed authorized device execution and independent OS observations remain separate from generic SDK builds, deterministic fixtures and the local simulator plan.                                                                                                                                                                                |
| ADR-011 — tvOS boundary                        | [BST-DEV-0027](roadmap/tasks-158-196.md#bst-dev-0027) owns the scoped listener transport under FEAT-168. The M08/M10/M12 payload owners retain their own validation and authorization. [BST-WGT-0009](roadmap/tasks-274-313.md#bst-wgt-0009) wires the platform app routes and keeps Top Shelf projection-only. Q02/G14 still require the exact platform and delivery evidence.                                                                                                                              |
