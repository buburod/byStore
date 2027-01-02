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
No other ADR body was rewritten and no decision IDs were added or renumbered in Phase 1.6.
The BST-PST-0006 contract review added ADR-027. The BST-CFG-0003 boundary review adds ADR-028. The
BST-CFG-0006 identity, endpoint and persistence review adds ADR-029. The current register has
**33 ACCEPTED / 0 PROPOSED / 0 PENDING**. Each decision records its implementation and qualification boundary.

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
| [ADR-011 — Inherited platform branches](#adr-011) | SUPERSEDED | [ADR-034](#adr-034) |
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
| [ADR-027 — Owner-attested protected resource recovery](#adr-027)         | ACCEPTED | CON-M17 recovery extension and CON-M01 composition |
| [ADR-028 — Configuration and owner generation admission](#adr-028)       | ACCEPTED | CON-M01/M02/M03/M10/M17 writer and startup allocation |
| [ADR-029 — Typed Anisette provider registry identity](#adr-029)           | ACCEPTED | CON-M02/M04/M17 typed registry, consent and persistence |
| [ADR-030 — Protected identity key-copy handoff](#adr-030)              | ACCEPTED | M06-owned protected admission and one-use encrypted handoff; qualification separate |
| [ADR-031 — Certificate revocation observation and admission](#adr-031) | ACCEPTED | Exact certificate target, owner authorization and durable local handoff |
| [ADR-032 — Portal protocol evidence and operation availability](#adr-032) | ACCEPTED | Unversioned read evidence, conditional mutation policy and scoped qualification |
| [ADR-033 — Verified publication of pending account imports](#adr-033) | ACCEPTED | M03 authentication, M12 pending state and atomic M17 publication |
| [ADR-034 — iOS product boundary](#adr-034) | ACCEPTED | Supersedes ADR-011 at checkpoint 178 |

<a id="adr-001"></a>

## ADR-001 — Independent byStore project

**Status:** ACCEPTED. **Qualification:** Design constraint accepted; future implementation evidence still required.

**Context:** User-selected Option A requires an independent application, persistence model, architecture and UI.

**Options considered:** Rename a full SideStore clone; fork then delete; independent project with controlled reuse.

**Decision:** Create an independent project and incorporate cohesive validated units rather than clone-and-rename.

**Owner realignment, 2026-12-24 (accepted amendments below).** Maintain a free, independent SideStore alternative
for Personal Team installation and refresh outside the App Store. Start with the owner's apps and support other
users signing on their own devices where permitted. Full parity remains the goal. Gate each capability by its own
evidence. Optional developer tools, cellular, paid capabilities, companion availability in other regions and local
Anisette qualification cannot withhold an independently proven core path. Do not equate that path with full parity.
Prefer integrated owner workflows and compatible maintained code over new services, duplicated approvals or a fork.
The product excludes enterprise distribution, a commercial marketplace and App Store submission.

byServer will be a separate Flutter desktop bootstrap for macOS, Windows and Linux. Follow
[iLoader's functional role](https://github.com/nab138/iloader/tree/0e2586b298fb44c30017159033fb30fc037546cc).
Accept equivalent authorized installation tools. No resident server, desktop dependency for ongoing refresh, shared
credential service, new signing authority or iLoader code adoption follows.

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
evidence:** [EV-17](ARCHITECTURE.md#ev-17), [EV-19](ARCHITECTURE.md#ev-19), [EV-22](ARCHITECTURE.md#ev-22), [EV-23](ARCHITECTURE.md#ev-23), [EV-25](ARCHITECTURE.md#ev-25), [EV-28](ARCHITECTURE.md#ev-28), [EV-31](ARCHITECTURE.md#ev-31).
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

**2026-12-24 retrospective amendment.** The foreground Save or Restore action for SET-100 supplies the
user's intent for the reversible tint change. M02 still validates and compares the preview revision and M01
applies and reads back the result. A separate modal decision is unnecessary for that descriptor. Other
descriptor policies, device effects and system-owned icon confirmation use their existing authorities.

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

**Context:** Source app targets declare iOS 15 and mixed Swift5/6; availability-specific intents/widgets/debug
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

#### Owner-authorized toolchain transition for BST-IDN-0002

On 2026-12-16 the owner authorized the installed Xcode 27.3 (27C47), iOS and Simulator SDK 27.3
(24C60), iOS Simulator runtime 27.3 (24C64), macOS 27.2.1 (26B131) arm64 and Swift 6.4.4.
These replace Xcode 27.2 (27B52), SDK 27.2 (24B8118), runtime 27.2 (24B8117), macOS 27.2
(26B123) and Swift 6.4.2 for current qualification. The exact compiler build fields are checked in
[scripts/tools.py](../scripts/tools.py), the canonical pin authority. The installed 27.3 SDK and runtime
have different build identifiers. The iOS 15 deployment floor and dependency revisions remain unchanged.

This authorization replaces the environment after Xcode 27.2 was removed. It does not grant signing,
physical-device, distribution or real-use qualification. Historical receipts retain their original environment.
Current toolchain-dependent obligations require new, source-bound execution receipts with exact dependency
bindings. Source-only, authorization and external-use evidence is retained where its own inputs remain valid.
The recovery snapshot made before the transition preserves the previous definitions and worktree. A rollback
requires owner authorization and the corresponding installed toolchain, followed by the same verification and
requalification process. No production security or architecture policy changes are authorized by this transition.

#### Owner-authorized macOS transition for BST-APP-0039

On 2026-12-31 the owner authorized macOS 27.3.1 (26C91) arm64 to replace macOS 27.2.1 (26B131)
for current host, build and Simulator qualification. Xcode 27.3 (27C47), Swift 6.4.4, SDKs 27.3
(24C60), iOS Simulator runtime 27.3 (24C64), dependency revisions and the iOS 15 deployment floor
remain unchanged. Use the exact live pin check before any project build or test in each execution run.

Requalify affected current execution claims against the verified host and bind the resulting evidence to
the new pin. Retain the prior transition rule and its original receipts for historical integrity. Source,
authorization and external qualification continue to rely on their own exact scope and evidence.

<a id="adr-011"></a>

## ADR-011 — Inherited platform branches

**Status** SUPERSEDED by [ADR-034](#adr-034) on 2026-12-27. The prior decision allocated conditional
tvOS transfer and Top Shelf delivery. Its original scope and Q02 remain in Git at `dc64bf30ae23`.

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

**2026-12-24 amendment.** The [maintainer reports withdrawal](https://github.com/jkcoxson/LocalDevVPN/blob/7b4ebe74c42ec05a02f91b44c62c42b1cfd9240d/README.md).
Supersede the assumption that a new user can install LocalDevVPN. Keep installed and restorable copies and their
consented flow. Provide a first-install route using external WireGuard on Wi-Fi with explicit SET-024 and the
repaired M10 proxy. The original pinned proxy conflicts with cellular refresh. Keep that cell unavailable pending
separate evidence. Require live pairing, exact peer and service checks, interruption and reboot recovery for each
combination. No auto-enable, silent VPN replacement or paid tunnel entitlement. DEP-038 covers external use only.

**Guided WireGuard setup amendment.** Use the WireGuard app’s tunnel editor to generate the client
key pair. The user supplies its public key to the selected byStore installation. M10 supplies the
proxy public key, loopback endpoint and local IPv4 tunnel fields for the editor. Each app keeps its
own private key. This public exchange requires no encrypted private-key export, recipient registration
or bundled configuration. The user saves and activates the tunnel. Keep explicit SET-024, existing
LocalDevVPN support and independent Wi-Fi and cellular qualification. Existing protection requirements
continue to apply to sensitive data.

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

**Accepted local interpreter selection (Phase 2C, 2026-12-24).** The project owner approved unmodified
[DEP-053](ARCHITECTURE.md#dep-053) for M04 preparation and synthetic qualification. Use only its A64 interpreter
under the [isolated Rust 1.99.0 profile](../Dependencies/AnisetteNative/Build/RsemuSelection.json).
The [native contract](ARCHITECTURE.md#m04-local-execution) makes the whole attempt disposable because a failed
store can modify a prefix. Reject the inspected Unicorn product on both deployment and combination grounds.
No second engine, JIT, debugger or paid capability is a prerequisite. This selection settles the input to
BST-ANI-0004. Its implementation, physical execution, Apple service use and release remain separately gated.

**2026-12-24 amendment, DG-006.** Supersede blanket written-permission, delegated-attestation and independent
supplier-signature requirements. They are additional project rules. An applicable existing grant, documented
permission or qualified determination of a lawful basis may cover the exact actor, jurisdiction, product version,
channel and acts. Honor any actual form, signature, notice or transfer requirements. Require a delegation chain
only if relying on that delegation. The owner approves a bounded profile once. M04 checks its current applicability
at each access, including revocation, with fresh user authorization for provider selection and material changes.
No proprietary pair is admitted today.

Prefer separate user acquisition through the lawful original distribution or protected import from a lawful copy.
remoteODA means separate retrieval for local execution. It needs its own lawful channel. A reference ZIP, URL,
self-declared hash, file name or possession is insufficient. Neither hosting nor redistribution is selected.
Bind both images to a reviewed original release and prove compatibility technically. Use existing authenticated
package metadata where available, otherwise require an independently reproduced versioned origin and digest record
pinned by byStore outside the delivery channel. Retain all CON-M04 extraction, isolation and publication checks.
A fresh verified baseline can replace the need to recover the conflicting historical archive. Never relabel it.

**Approved implementation input for BST-ANI-0006.** The Phase 2D original arithmetic ELF pair, in paper then
pencil order, is authorized only for controlled local laboratory staging, loading, execution and disposal.
The SHA-256 identities are `041d76c8600c174f604be40818fcb9b00f8d69075cca9455705f7d83b0cdc973` and
`5c24e727799375c5856696860f2a91690ea67758579ba520c1dfc77b9b1db628`. Use the reviewed sources and recipe,
an original bounded loader and the selected unmodified DEP-053 engine. Verify the actual 131 ABI and limits,
248 protected fixture and scoped borrow before use. Verify the integrated binary after building it. The prior
requirement for an approved finished product before implementation was circular. This approval excludes Apple
exchange, live identities, real ADI and shipment. Recheck changes against the same controlled-input boundary.

**Rationale / evidence boundary:** Source remote provider and local ADI share Apple acquisition, but local
downloads/executes absent opaque libraries; provider trust cannot be inferred.

**Consequences:** No auto failover or cross-account blob reuse; fresh exchange OTP, immutable headers, generation
invalidation, scoped retention. Source default local=true deliberately overridden safely.

**APP-0017 contract clarification.** CON-M04 exposes an owner-validated preparation subset before live provider
integration. ADR-029's exact endpoint, registry revision and ProviderID mapping bind the typed disclosure carried
by the existing DecisionPort and scene broker. M04 checks it against the current saved settings and runtime state,
owns drain and final admission, and exposes a separate activation receipt. Server-list candidates and local
capability reports confer no authority. The native, rights, remote transport, durable owner and production
composition allocations and gates retain their accepted scope.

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

**Controlled legacy PKCS#12 import:** A bounded inspection of the exact input records its SHA-256 digest and every
detected protection risk before M17 candidate staging. For a nonempty risk set, M06 must disclose the exact set through
the import-risk `DecisionPort` prompt and require a one-use acknowledgement bound to the digest, operation/attempt,
candidate/revision, account/team scope, current generations and deadline. Missing MacData, plaintext keyBag, empty
password, SHA-1 protection, reduced protection, AES-128-CBC, 3DES protection and the exact allowlisted RC2-40 profile
are distinct risks. MAC and PBKDF2 iterations below 600,000 require reduced-protection acknowledgement. AES-128-CBC
is import-only and requires its own acknowledgement. AES-192-CBC and unlisted algorithms are rejected. The exact
RC2-40 PBE OID is `1.2.840.113549.1.12.1.6` and may be processed only through the isolated OpenSSL legacy-provider
context. A present but invalid MacData is terminal and never falls back to the missing-MAC path. These exceptions are
import-only: they do not weaken the authenticated export profile or permit plaintext export. M17 may hold only
protected, nonvisible candidate material; M06 revalidates and consumes the exact acknowledgement once before its
durable commit publishes or enables the identity. No stale, rejected, expired or changed binding may publish an
identity. This refines the earlier warned-legacy import rule without changing the existing export contract.

**Fingerprint uniqueness:** The owner approved rejection of duplicate or conflicting imports
under ENT-08. M17 enforces the public-key fingerprint within the exact vault owner scope in the
publication transaction, across generations and lifecycle states. Existing identity state and
material remain unchanged. A rejected candidate remains protected under its durable lifecycle.
Repair and replacement require a separate explicit M06-authorized operation.

**Protected callback handoffs (BST-IDN-0004 and BST-DEV-0010).** M06 admits identity destinations through
the existing protected-destination authority. M10 admits pairing recipients under its existing record/export
ownership. The platform or protected bridge must independently attest the exact recipient and protected delivery
capability. A callback scheme, template, returned URL or app label supplies neither recipient identity nor
consent. Bind the exact protected format, recipient/destination, scope, revision, generations, original operation
and attempt, one-use consent and callback nonce to the existing export lease and exact deadline. Use the existing
protected-file transfer. Callback data carries only a scoped correlation or redacted outcome. It carries no
protected bytes or lease authority. An unsupported recipient may still use the ordinary approved handoff
under its own consent and lease. Preserve the distinction between authenticated BSTX and authorized conventional
PKCS#12. There is no plaintext fallback.

The owner rechecks bindings and consumes the authorization at irreversible handoff. Cancellation, changed
recipient, revocation or expiry before dispatch releases only the owned staged resource after borrowers drain.
An uncertain dispatch retains its original attempt and protected hold in existing reconciliation until exact
owner and destination readback. A matching later callback can corroborate that attempt; it cannot authorize
another transfer. A replay has no mutation authority. ADR-030 remains the exact M06 key-copy policy.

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
The ADR-020 cellular companion belongs to the same P18 journal. M17 serializes M14 transitions without
taking over app operations or treating shortcut handoff as an M11 application effect.

**Database recreation allocation (BST-DIA-0008):** M17 retains the exclusive private writer and recovery authority.
An approved recreation binds the exact committed installation revision and SET-069 request to a verified recovery
image. During exclusive startup M17 records the replacement intent, preserves all committed owner rows and proves
the resulting image before recording completion. A failed or ambiguous replacement retains the original evidence
for reconciliation. Account, signing identity, pairing and unresolved operation data keep their original owners.
Record-specific deletion requires separate owner authorization. The separate encrypted database-image handoff uses
the existing protected transfer lease, while sanitized diagnostics retain their established admission policy.
See the [database recreation and protected image contract](ARCHITECTURE.md#database-recreation).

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

**Accepted amendment for BST-BGD-0005.** The volatile SideStore flag can disappear between a Shortcuts
handoff and its callback, and batch failure can skip cleanup. Keep budgets, callbacks and native handles in
P13. Store only M14's typed original-state intent, frozen preferences, exact scope and operation binding,
route generation, revision and progress in M17/P18. Reserve before off, fence each launch before handoff,
and separate acknowledgement from independent observation. Cancellation and thrown installs drain M11 work
and attempt bounded cleanup. On restart reacquire authority and reobserve. Never repeat an uncertain handoff.
Restore only an attributable change with current permission. Retain uncertainty for user intervention and
preserve every committed app outcome. M01 supplies supported iOS integration. M02 remains the settings writer.

**Rationale / evidence boundary:** Source older extended task is audio playback; PipelineRunner UIKit assertion and
newer services are distinct. No found BGTaskScheduler call, no indefinite budget promise.

**Consequences:** Expiry stops new effects, journals/cancels safely, finishes OS token once; native owner drains
independently. Independent implementation/validation statuses retained.

**Relevant source
evidence:** [EV-02](ARCHITECTURE.md#ev-02), [EV-18](ARCHITECTURE.md#ev-18), [EV-26](ARCHITECTURE.md#ev-26), [EV-29](ARCHITECTURE.md#ev-29).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q14; T08/T13/T14, G11/G12.

**Related modules:** M01,M02,M11,M14,M15,M16,M17. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and scoped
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

**2026-12-24 namespace decision.** Use the project's GitHub owner and repository spelling (`buburod/byStore`)
to derive the stable logical base `io.github.buburod.bystore`. M01 freezes that app ID, suffixes `.widgets` and
`.helper` for the nested extension and helper template, `.install` for the URL name and `bystore` for the existing
untrusted scheme. M17 owns only the effective app's private container and application-identifier Keychain group.
Reserve `group.io.github.buburod.bystore.widgets` for app plus widget and `group.io.github.buburod.bystore.transfer`
for explicit app plus replacement-helper transfers. No cross-membership. Preserve the target's effective ID for
the replacement helper. M08 binds any necessary coordinated mapping to actual team, original IDs, prefixes, signed
targets and issued grants. Refuse collisions or drift before first access. Keep the existing unsigned examples.
This is a product naming decision, with no claim on DNS, Apple registration, signing identities or capabilities.
A missing optional grant disables only the affected capability. Never fall back to a shared primary store.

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
unconsumed preferences, placeholders and unmatched legacy routes coexist.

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
evidence:** [EV-13](ARCHITECTURE.md#ev-13), [EV-19](ARCHITECTURE.md#ev-19), [EV-20](ARCHITECTURE.md#ev-20), [EV-21](ARCHITECTURE.md#ev-21), [EV-22](ARCHITECTURE.md#ev-22), [EV-31](ARCHITECTURE.md#ev-31), [EV-34](ARCHITECTURE.md#ev-34).
The accepted mission constraints additionally derive from the user instruction recorded in Architecture purpose/scope.

**Validation / resolution gate:** Q13/Q18; T01/T05/T10/T14, G01/G13/G14.

**Related modules:** M01,M02,M08,M09,M11,M12,M16. **Related roadmap requirements:** Contract/ENT/SET/WF coverage and
scoped implementation-vs-qualification dependencies; no tasks assigned in this phase.

<a id="adr-025"></a>

## ADR-025 — Dependency distribution, licenses and provenance

**2026-12-24 scope amendment.** Assess actual acts independently. Internal implementation, an authorized device
test, Apple account and Portal service access, a public source release, binary delivery, user re-signing and
installation of another developer's IPA require distinct evidence. Use the applicable SDK, account and service
terms for the exact actor. Personal provisioning for one's own development is insufficient proof for a third-party
client, soliciting credentials, other users' payloads, refresh, helper replacement or a public distribution route.
Review these questions before the corresponding live action or offer. Apply paid Program, App Store review or
alternative-channel terms only where applicable. No blanket individual dispensation is required when the actual
terms or another established basis suffice. Preserve the owner-approved AGPL-3.0-only source and GitHub delivery
plan, matching source, notices, build and installation materials and any component relinking obligations.
No publication is approved here. For ADI the amended ADR-015 controls. Require rights only for acts performed.

**Status:** ACCEPTED. **Qualification:** Policy DESIGN_ACCEPTED; component integration/redistribution states remain
APPROVED/CONDITIONAL/BLOCKED per DEP/CRATE/BIN; release compliance NOT_VERIFIED. ACCEPTED does not supply absent grants,
resolve legal disputes or approve every dependency.

**Context:** Phase 1.5 left the entire decision pending because source-disclosure intent, exact grants/native licenses,
opaque ADI provenance and binary correspondence were incomplete. Phase 1.6 investigated exact pinned license/readme/file
notices/manifests/lockfiles, all 14 audit licensing/provenance findings, official release metadata/workflow records,
five downloaded XCFrameworks, two public ODA ELF inputs and 62 tracked native/debug/test payload paths (60 OpenSSL, two
Unicorn fixtures). Existing references/pins and accepted backend/contracts remain unchanged.

**Owner instruction / distribution model (2026-11-19):** byStore is an independent iOS application in private
development. The owner approved AGPL-3.0-only for byStore-owned code within their authority, an eventual public release
free of charge with corresponding source and attribution, and GitHub Releases as the preferred future delivery
channel. The [target and source delivery policy](#bst-val-0050-release-policy) records the exact roles and terms.
DG-001 and DG-007 still apply to the actual release, selected grants, matching source and legal and signing
conditions. The approval does not authorize repository visibility changes or publication.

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
- M04 selected DEP-053 (CRATE-610–612, MIT) in place of DEP-011. Preserve each grant and Rust runtime
  notices. Prove actual selected source, features and target closure before inclusion. Exclusion of DEP-011
  requires evidence of absence, never an exception for linking it. The allowed ADI set is empty. BST-VAL-0006
  requires authenticated identity and an applicable basis for the selected acts under amended ADR-015.
- Initial remote provider path must actually factor AnisetteKit remote/models from all local engines and ADI. A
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

**Remaining external/legal evidence:** DG-001 exact approved terms matched to source delivery for the release;
DG-002 exact inherited/extra README
grant/notice scope (relevant copyright holders/maintainers and qualified reviewer); DG-003/005 producer
build/feature/header/slice/source chain or controlled documented build; DG-004 evidence of excluded Unicorn, the selected DEP-053
combination and the applicable LGPL relink plan; DG-006 ADI lawful origin/rights; DG-007 concrete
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

<a id="adr-027"></a>

## ADR-027 — Owner-attested protected resource recovery

**Status** ACCEPTED for BST-PST-0006 B02, 2026-11-15. Production implementation and runtime/release qualification
remain pending.

**Problem and prior behavior.** Under ADR-007/012/019/021 and CON-M01/M17, business owners retain reference policy and
M17 owns storage mechanics. `PrivateStore` can read known owner keys, `JournalCommand.read` reads one operation,
and `CommittedEventOutbox` tracks per-operation consumer cursors. The Vault/File lists are local, unattested metadata
and live leases are adapter-local. An ordinary `VaultScope` or `FileScope` lacks an owner inventory revision and
cannot safely authorize a recovery delete. A private implementation change to the scanner alone cannot supply
missing reference authority or coordinate state changes across actors.

**Alternatives considered.** Storage-wide sweeps, operation-scoped cleanup only, a second recovery store with its own
authority, and a scoped extension to the existing private journal backed by complete owner inventories. Sweeps can
delete live resources on partial input. Operation-only discovery misses retained and shared assets. A second store
would lose the current journal/owner CAS boundary. Select the scoped extension.

**Selected design.**

1. Capture a registered recovery view at the private store's installation revision. A complete result requires
   attestation by the actual owner or source and valid partition, inventory revision and pagination evidence.
   Exact per-resource links preserve both the original owner and scopes of any holders. Unknown ownership or
   incomplete coverage preserves affected resources.
2. Add read-only journal proposal/operation and outbox hold discovery filtered by resource partition, including
   cross-scope holds. Preserve ordinary journal CAS and replay/ack semantics. Consumer progress alone cannot
   resolve a resource hold.
3. Require an exact owner approval after M17 records a confirmed orphan. Issue one process-local, expiring
   proof bound to the specific resource, generation, revisions and cleanup attempt. Persist only its digest and
   binding. M17 validates and consumes it atomically while claiming the physical reservation.
4. Record write-ahead execution and durable completion evidence for the exact attempt in the existing ENT-20/P18
   journal. Reconcile ambiguity by observing the original target and evidence. A missing resource, stale generation,
   partial storage error or unavailable owner cannot authorize a new deletion.

#### Configuration import and retention allocation (BST-CFG-0003)

This is an implementation allocation under accepted ADR-027, not a new authority or a change to the accepted
ownership model. Configuration import must not treat an opaque `ArtifactRef`, a parsed candidate, or a read
acknowledgement as proof of ownership or retention. The selected boundary is an owner-issued, bounded protected-file
lease from M08, an independent revision-bound retention approval from that same original owner, and M17 persistence
of the resulting reference and recovery binding in the existing owner-mutation transaction. A transaction-time
generation fence supplied by M01 must serialize the external owner generations with the durable configuration write;
without that composition, the repository fails closed or reports an unknown outcome.

Two alternatives are rejected. Passing raw paths/bytes or an unverified `ArtifactRef` into M02 would bypass the
protected-file and original-owner boundaries. Making M17 the configuration artifact owner would contradict ADR-027's
rule that business owners retain policy and lifecycle authority. The selected seams are therefore narrow Domain
contracts (`ConfigurationArtifactReader`, `ConfigurationRetentionAuthority` and `ConfigurationGenerationFence`),
with an Infrastructure-private deterministic receipt codec and owner-bound lookup. The local injected fakes prove
the contract and restart path only. BST-ART-0001 supplies the reader and retention authority. BST-APP-0057 registers
them. BST-APP-0056 joins M02's retained metadata with that registration and the M03/M10 generation authorities.
BST-APP-0005 delivers the injection seam. Original owners retain approval and recovery authority.

**Ownership and public contract.** CON-M03/M04/M06/M07/M08/M10/M11/M12/M18 retain the policy mapped in
[CON-M17 resource recovery](ARCHITECTURE.md#con-m17-resource-recovery). M08/M11/M12/M13 own their operation holds.
M15/M16/M18 retain event obligations according to their consumer semantics. M17 implements the new inventory,
discovery and execution ports and persists exact bindings. Workflows coordinates them and CON-M01 composes the
private app startup. FEAT-167, WF-01, ENT-01/03/04/06–09/11/12/16–21 and the associated P families gain explicit
recovery semantics. Existing public business, persistence, file, vault and journal methods stay compatible.

**Compatibility and security.** Extend `ProtectedValueOwner` with separate file owners for M07, M08 and M11.
Existing raw values and Vault purpose/protection rules are retained. Exhaustive switches must handle the new cases.
Move the existing event-consumer IDs and recovery mode to Domain. Infrastructure re-exports the ID by typealias
and its persisted raw values and delivery semantics are unchanged. No live leases or proof bytes enter the new rows.
Existing unindexed records stay ineligible until owners prove their exact bindings and coverage. Protected metadata
stays in the private app. Migration/rollback must preserve cleanup evidence at the authoritative committed revision.

**Required implementation and tests.** Follow the [canonical ADR-027 production allocation](roadmap/dependency-graph.md#adr-027-production-sequence). BST-PST-0006 is the independent migration slice. Business-owner, startup and qualification outputs have separate canonical owners. Qualify bounded owner coverage, exact revision CAS,
cross-scope holds, replay-required gaps, active borrowers, duplicate and forged grants, concurrent admission/revocation,
interruption before and after deletion, restart and migration with outstanding reservations. T05/T07/T15/T16 and
app-private protected storage qualification remain required. ADR-008/025/026 continue to separate local implementation,
synthetic integration evidence, target entitlement/device evidence and release rights.

<a id="adr-028"></a>

## ADR-028 — Configuration and owner generation admission

**Status:** ACCEPTED as an additive allocation under CON-M01, CON-M02, CON-M03, CON-M10 and CON-M17.
The BST-CFG-0003 execution authorizes this adoption under [Structure change control](STRUCTURE.md#documentation-authority-and-contract-change-control).
Production activation and qualification remain pending.

**Problem.** `ConfigurationGenerationFenceCoordinator` serializes replacements on one actor instance.
`PrivateStore.commit` previously checked a CAS revision for the mutation's exact scope and generations.
Neither mechanism could detect a durable owner write in a different scope during configuration validation.
`AccountsPort` and `DeviceConnectivityPort` have Domain contracts and synthetic conformers. The checkout
has no production account or device repository, selection or restoration implementation, or startup composition.
Account, membership, session, pairing and device records and the multi-owner transfer batch share the private
writer. Existing same-key writes enforce the original scope and generation. Changing a generation in a
DTO is insufficient to retire its previous generation, move selection, or preserve protected and replay holds.

**Decision.** Use one installation-wide admission protocol at the existing M17 writer. M03 owns
account, team and session generation evidence. M10 owns target device and pairing generation evidence.
M02 owns configuration. M01 registers the real owners and restores their evidence on startup. M17 persists
admission and enforces it in the transaction. The Domain logout boundary carries the frozen owner context and
retention disclosure described below.

1. A configuration save uses a checkpoint containing the installation's committed store revision,
   then revalidates independent owner generations and the exact `SettingScope` and snapshot base. M17
   checks the checkpoint and the scoped CAS inside the same transaction as the append-only settings,
   exact request receipt and optional retention binding. An authoritative import may persist owner
   preparation before taking its final checkpoint. The original base and generations must still match.
2. Before publishing any generation change, the original M03 or M10 owner opens an exclusive durable intent
   through the same writer. The control record identifies installation and schema, its monotonically advancing
   admission revision, the registered owner and registration instance, exact previous and proposed scopes and
   generations, owner record revisions and the operation and attempt. The writer CASes the expected
   installation revision and denies new configuration saves while this record is pending. Use one
   installation-wide pending record. Overlapping account, team and device scopes make independent scope locks
   insufficient. Unrelated commits may conservatively invalidate a checkpoint.
3. Keep the control state in versioned M17 metadata in the same database. Use an internal writer entry
   for begin, an explicit admitted owner batch or dispatch phase, and exact completion/readback. Owner writes
   affecting admission must either be in the same Core Data transaction as their generation publication or
   follow this durable sequence. At the writer, reject a generation-affecting account, membership, session,
   device, pairing or transfer write that lacks matching admission. Existing owner and per-scope CAS,
   reservation checks and immutable journal/event history still apply. Direct owner effects and callbacks
   also require the owning lifecycle actor's admission.
4. Persist the owner's exact resulting record revision, commit/attempt identity and observation digest before
   reopening configuration admission. A process-local snapshot, acknowledgement, absent resource or successful
   asynchronous probe supplies insufficient evidence. Persist no credentials, paths, or live leases in the
   control record. The current configuration checkpoint, exact request digest and scope-preserving snapshot
   codec implement the M02 save side. They cannot prove a transition that never entered the shared writer.

**Independently versioned accounts (BST-ACC-0008).** An account selection freezes the current M03 selection
revision and exact source row, plus the destination's independent prior row or proven absence. It binds the
operation and attempt, fresh authentication, selected membership, and exact admitted writer batch. M17 validates both
row incarnations against the installation checkpoint. The destination account, session and team generations are
compared with that destination's own durable lineage. A suspended decision, authentication or drain cannot adopt a
different source or destination. M03 closes admission to new source work through the affected job owners before the
commit. New work and unresolved attempts keep their original account and team bindings.

The V13 writer records the destination update and exact selection witness in one owner save. An interrupted or
unknown reply leaves the existing admission closed until exact readback finalizes the selection or proves the write
unstarted. The source remains a retained account and its former session cannot admit work once the selection changes.
A confirmed replacement wins over cancellation of its observer. Reopening durable records does not establish a
live lease. The V12 to V13 writer-marker upgrade uses the existing exclusive migration and preservation path. V12
writers cannot open a V13 store. V12 receipts and the separately authorized ADR-033 pending import retain their
existing interpretations.

Selection preserves credentials, signing identities, provider state and installed ownership. An explicit inactive
authority retirement advances only that account's record revision and records a terminal receipt in ADR-028 while
preserving the current selected scope and live authority. Physical resource retirement, logout retention and
permanent removal remain separate owner operations. M03 does not convert an M02 retention preference into cleanup
authority for M04 or M06.

**Explicit local unselection and owner continuity (preventive consolidation).** V14 adds an M03 unselection
admission bound to the exact selected account row, active selection revision, account and applicable session
generations, operation and attempt, deadline and one-use foreground decision over all four retention choices.
The owner batch advances the signed-out record and retirement fences and stores the exact local CAS witness
together. The proposed selection is installation-only. Admission stays closed until readback settles that
same attempt, including after restart. A failed or unstarted decision leaves prior selection active. A
confirmed save survives cancellation of its observer, with protected cleanup still requiring each original
owner's proof. Credential cleanup is distinct from account deletion, remote revocation and release of
retained ADI or signing material.

Selection from durable unselected state requires fresh M03 authentication and exact destination proof.
Each retained account retains its independent account/session/team high water. V14 also checks ENT-04
natural-key uniqueness in the existing writer and allows the registered M10 owner to advance its exact same
device row from the prior admitted generations. Device and pairing counters stay distinct from account
counters. The prior writer cannot reopen a V14 marker. The existing migration and immutable receipt readings
remain authoritative for V13 and older state, and ADR-033 retains its distinct pending import admission.

**Independent device lineage (BST-DEV-0001).** V17 binds the installed M17 writer to the original M10
repository's scoped device and pairing mutations. Selection checks the current source selection and the
destination's independent row and generation history. Staging preserves unverified credentials as protected
references. Only current M10 verification can select a peer. An exact write receipt preserves private pairing
bindings, retirement or a device tombstone across restart. A restored selection is metadata until the live
peer is verified. The V16 to V17 marker transition uses the existing exclusive migration boundary and
preserves prior receipts. Active borrows, unclear evidence and unresolved writes retain their holds.

**Recovery and failure transitions.** Before dispatch, cancellation, expiry or stale CAS can abort an intent
only if durable evidence proves that publication and external effects did not begin. Persist the dispatch phase
before starting effects that might outlive the process. Cancellation and deadline expiry after that point detach
the caller and keep admission closed. Startup opens and migrates the store, restores the admission record, and checks
the exact registered owner records and any attempt-bound external receipts before admitting mutations. A readback
with the original known unstarted state can close an aborted attempt. Exact committed proof can finalize the matching
new generation. Unknown, partial, stale, corrupt or unavailable evidence keeps the marker in place. Neither a
missing record nor a timer reopens the writer. Restored registrations require evidence continuity across process
incarnations and cannot reuse an old live grant. An exact replay is read-only. Changed evidence or CAS losers
must use a new attempt or explicit reconciliation.

**Migration.** Legacy settings rows remain readable through the existing V1 to V2 route. Newly written rows store
only a versioned request's digest as retry evidence and use the provider-qualified M02 key when applicable.
Reading a legacy snapshot cannot establish an exact past request. V3 introduced the transition marker because a recovery V2 writer could ignore the admission record.
Later writers use the same protected, exclusive migration mechanism to preserve row identities, WAL state,
reservations and history. Actual previous-writer qualification verifies exclusion at the new marker.
Local writer qualification does not activate a production account or device authority.

**Rejected options.** Repeated reads and process-only scope locks leave an interleaving across owner stores or
actor suspensions. Comparing the configuration scope's CAS revision misses another scope. A second database
or process cache of authoritative generations creates a crash window and a competing owner. Wrapping an arbitrary
asynchronous effect in a database transaction cannot provide durable recovery. The selected writer checkpoint
and pending-intent state provide ordering without moving business authority.

**Delivery and proof.** BST-CFG-0003 supplies the M02 repository and local M17 admission boundary, including the
persisted gate and older-writer exclusion needed to qualify it independently of real owner composition.
BST-ACC-0001 and BST-DEV-0001 provide exact owner transition and restoration records. BST-ACC-0008
binds independent account lineages in the V13 selection receipt. Account login/challenge,
restore, switch, team selection, invalidation, logout and transfer promotion must route through M03. Device target
selection, pairing/import/removal, replacement, and backend/route-driven generation changes must route through
M10. APP-0037 installs the startup and writer admission infrastructure before owners register. APP-0049 and
APP-0050 compose their actual authorities. APP-0056 can enable the protected import chain only with both
registration outputs and the original M08 reader and retention authority from APP-0057. VAL-0053 qualifies
the composed evidence, and VAL-0046 owns deployed writer compatibility. APP-0005 and APP-0008 can deliver their
local injection and bootstrap behavior using typed unavailable scopes.

The mandatory fixtures interleave configuration with each owner entry point, including the transfer batch and
generation changes on different scopes. They verify cancellation and timeout around the intent, dispatch, save and
publication boundaries, incorrect revisions/attempts and any unfenced alternate write path. Restart fixtures must
exercise unstarted, committed, partial, unavailable and unknown readback. Include the real previous writer and the
physical reservation and replay protections. Synthetic fixtures qualify M02 and M17 primitives. Production owner
registration and restart verification have separate evidence in the later tasks.

<a id="adr-029"></a>

## ADR-029 — Typed Anisette provider registry identity

**Status:** ACCEPTED as the owner-authorized Architecture A after the UUID, normalization and M17 compatibility reviews
below. BST-CFG-0006 now has local M02/M17 implementation evidence, with host T01 and T15 passing. Its mandatory T14
Simulator execution remains open; M04 integration and production runtime qualification retain their separately assigned
owners.

**Problem.** SET-111–113 describe a bounded list of Anisette servers, but the accepted CFG-v1 `SettingValue` has no
structured row-list type. The upstream `AnisetteServerItem.id` is the raw address string, and the pinned SideSign
decoder accepts legacy aliases and permissive defaults. Reusing that string as a byStore `ProviderID`, putting rows in
a generic JSON/string map, or deriving a fresh random UUID during each migration would create unstable or ambiguous
provider identity. `Foundation.URL` canonicalization is not a cross-platform identity contract. The current M17
configuration codec has a strict CFG-v1 snapshot payload and the V3 writer admission record is coupled to the writer
marker; changing either without an explicit compatibility rule can lose configuration or reopen an uncertain owner
transition.

**Decision.** Adopt one immutable, first-class typed provider registry as the SET-111–113 aggregate in M02's
installation-global configuration family. The typed registry is not a fourth SettingID, a `SettingValue`, or a
compatibility-map entry. `ConfigDraft` carries an optional whole-registry candidate; the global `ConfigSnapshot`
returns a typed registry value (empty when no row has yet been written); `ChangePlan` retains the validated typed
candidate and a fully redacted diff. A non-global snapshot does not expose this aggregate. Scalar edits and a registry
edit share the existing global configuration revision, compare-and-swap and `ConfigurationPort.commit` transaction.
An accepted no-op still follows the existing revision rules. M02 is the only registry preference writer. No second
repository or independent provider-list revision is introduced.

The exact identity, normalization, import, M04 ownership and M17 persistence rules are normative in
[Architecture's provider registry contract](ARCHITECTURE.md#provider-registry-set-111-113). In particular:

* Legacy address identity is migrated to UUIDv5 using namespace UUID
  `8424e292-8276-52fe-9f12-d368d602b699` and UTF-8 name `v1:` plus the canonical endpoint. The independently
  calculated vector `https://provider.example/` → `e918e86e-fae6-5982-819f-aa26e1f31033` is verified against RFC
  9562 §5.5. UUID identity is not provider trust. A new user-created row receives one UUIDv4, retained across edits.
* Endpoint identity uses the exact ASCII-only normalizer v1 defined in Architecture and a dedicated immutable
  `ProviderRegistryEndpoint` whose canonical ASCII string, not M04’s Foundation-backed operational `ProviderEndpoint`,
  is authoritative for equality and UUID derivation. It rejects userinfo, fragments, controls, backslashes, unsupported
  host syntax and over-bound input; it preserves path and query semantics that may be server-defined. It never uses
  Foundation URL canonicalization for identity. Hosts matching one or more dot-separated `[0-9]+` or `0[xX][0-9A-Fa-f]+` components are accepted only as strict
  four-octet decimal IPv4; other such forms are rejected rather than exposed to platform-dependent numeric-host
  interpretation. Complete endpoints remain redacted in diagnostics. An endpoint must not embed credentials; the normalizer cannot prove arbitrary opaque path/query
  text is credential-free. Such URL-embedded authentication is unsupported; M04 consent must bind the exact endpoint
  digest and registry revision, and a service that needs credentials requires a separately approved protected
  credential contract.
* Registry import is all-or-nothing. The supported SideSign legacy `url` alias is accepted only when `address` is
  absent or normalizes identically. Duplicate JSON member names, malformed rows, conflicting aliases, conflicting
  duplicate endpoints, invalid identities or bounds reject the complete candidate. Identical duplicate rows may be
  coalesced deterministically and reported. Unknown fields are inert and are never copied into the registry. The
  original file remains an M08-owned retained artifact when its lifecycle requires preservation; `oda` remains in
  that opaque source artifact and is never activated or imported into a provider row. Without the original-owner
  reader/retention authority, that import path stays unavailable.
* The owner authorizes SideStore-compatible ordinary JSON registry transfer to user-selected Files and
  supported system sharing. The explicit export action and selected destination are sufficient consent.
  M04 classifies each row using the provider registry contract. A private endpoint makes the complete
  list eligible only for a separately admitted encrypted recipient and the existing M17 export lease.
  A list with recognizable embedded credentials is ineligible for either path. Ordinary and protected
  registry formats never copy account fields, headers, ADI or raw original files. The complete export
  keeps every row and preserves visibility in a compatible extension.
* M04 retains independent installation-scoped sync activity. The M17 V15 writer recognizes its bounded
  owner record. A retained import saves the selected M08 reference and display name in the same store
  transaction as M02's registry and SET-103. Exact replay requires the original operation and retention
  receipt. These writes do not acquire, activate or select a provider.

* M04 alone owns selected provider, explicit consent, activation, acquisition and account-scoped ADI state. Registry
  insertion, edits, import, hiding or deletion do not auto-select, switch, fall back, rekey ADI or erase retained
  material. Hiding/removing an active provider invalidates its usability and requires explicit reselection and
  consent. Existing provider IDs are reused only for an exact canonical endpoint mapping; an existing M04
  `ProviderID` collision fails closed. Owner-authorized migration of existing account/provider state remains an M04
  transition and cannot copy secrets across account or provider scope.
* M17 adds a strict private provider-registry owner record (record type 20, outer owner codec version 1, payload
  schema version 1), without changing the existing CFG-v1 snapshot payload or universal codec version. It commits the
  immutable registry row atomically with the global configuration snapshot and any accepted retention marker through
  the existing M02 transaction. A registry row carries no secret bytes, live leases or raw source artifact.
  Recovery/open validation must recognize its exact owner, key, scope, installation, revision, bounds and generation;
  corrupt, duplicate, unknown or unsupported rows fail closed.
* Writer protocol V4 is required before type 20 may be written: a V3 binary rejects a newer store marker and cannot
  safely interpret this row. Use the existing exclusive migration authority, protected snapshot/WAL recovery, exact
  revision readback and sequential V1→V2→V3→V4 compatibility path. Keep the existing V1 codec and CFG-v1 scalar
  records byte-compatible. Separate the V4 store-writer marker from the existing generation-admission record
  protocol: V3 state, receipts and a pending V3 intent must be validated and preserved byte-for-byte during the
  V3→V4 marker transition, never replaced by a fresh empty genesis state. The V3 pending intent remains fenced and
  is reconciled only by its exact registered M03/M10 authority after startup; new intents and state writes use the
  V4 writer while retaining the established admission protocol format. V3 processes are excluded by the held
  migration/writer authority and subsequently refuse the V4 marker before any mutation. Downgrade, unknown writer,
  malformed metadata or uncertain migration outcome fails closed.

**Alternatives rejected.** A generic `SettingValue.stringList` or arbitrary JSON/string map loses typed validation,
stable row identity and strict field ownership. Migrating with random UUIDs is not restart-idempotent. Deriving every
future edit's ID from its current address changes identity when a server address is edited. Foundation URL parsing and
IDNA tables can vary by OS release. Changing the existing snapshot payload to codec V2 is unnecessary for a new
strictly typed record and needlessly changes legacy scalar bytes. Writing type 20 while keeping V3 is unsafe because
older V3 writers do not have the row contract. Resetting configuration generation admission to genesis during V4
would erase a pending fence or its receipts and is prohibited.

**Evidence and qualification boundary.** Exact pinned behavioral references are SideStore
`cd260851ae99bf1fc946b123db24e89c8cd21dc6` and SideSign
`752d1ef602aa792a432ffa1e71646dc1ecf7363c`, including `AnisetteServersManager.swift` and
`AnisetteDataManager.swift`. UUID construction follows [RFC 9562 §5.5](https://www.rfc-editor.org/rfc/rfc9562.html#section-5.5);
normalization rules use [RFC 3986 §3.2.2](https://www.rfc-editor.org/rfc/rfc3986.html#section-3.2.2) and
[§6](https://www.rfc-editor.org/rfc/rfc3986.html#section-6), with IPv6 output following
[RFC 5952](https://www.rfc-editor.org/rfc/rfc5952.html). The numeric-host restriction is a deliberate byStore subset
of generic URI reg-name syntax. IDNA is deliberately unsupported in v1 per
[RFC 5890 §2.3.2.1](https://www.rfc-editor.org/rfc/rfc5890.html#section-2.3.2.1). Strict import rejects duplicate
object member names because [RFC 8259 §4](https://www.rfc-editor.org/rfc/rfc8259.html#section-4) warns that
duplicate-name behavior is unpredictable.
These references define identity and syntax; they do not establish server safety, trust, availability or licensing.

**Consequences and gates.** Architecture A remains accepted. BST-CFG-0006 delivers the typed registry and M17 type-20/V4
implementation for its local scope; T01 and T15 have current host evidence. T14 still requires an approved installed
Simulator runtime and execution, so local validation remains blocked and the task is not DONE. This does not qualify
M04 provider selection/consent, original M08 import authority, M01 composition, external server behavior or production
generation authority; those retain their existing owners and qualification stages. Architecture acceptance and local
implementation evidence do not close those downstream obligations.
This ADR does not modify task IDs, dependency edges, source pins or external authorization.

## Revisit and exception protocol

Retain ADR IDs. Explain changed evidence, affected contracts/entities/features/settings/workflows and why compatible
implementation cannot solve the problem; compare alternatives and update all four authorities/impacted future tasks.
Accepted architecture cannot be weakened by a local TODO or a new Markdown file. Runtime incompatibility may require a
repaired adapter or explicit bounded unavailable matrix, not deletion of parity. License clearance requires actual
evidence, not architectural opinion.

## Phase 2 planning allocation

All Phase 2 baseline ADR policies remain accepted. ADR-027 adds the scoped B02 recovery design above.
Contract, qualification and remaining-evidence implications are allocated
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
| ADR-034 — iOS product boundary | BST-APP-0038 defines the product inputs. BST-VAL-0052 integrates the signed app, widget and helper. BST-VAL-0040 qualifies their exact G14 scope. |


## BST-VAL-0001 — Owner-confirmed source/license and release profile

**Historical evidence snapshot:** 2026-11-12. The pending first-party terms in this snapshot were resolved for planning by the
[2026-11-19 owner decision](#bst-val-0050-release-policy). Third-party and artifact evidence still follows ADR-025.
This is a status/profile record under accepted [ADR-025](#adr-025), not a new license grant or an amendment to an accepted contract. Current project evidence was read from `ByStore.xcodeproj/project.pbxproj`, the checked-in app/helper/widget source members and four `Packages/*/Package.swift` manifests; third-party evidence is linked to the exact pins and existing audits below.

### Owner intent and unresolved legal choices

The owner confirms that byStore is intended to be independent, publicly available, free to users, open source, non-commercial as a project objective, and explicitly attributed to original projects and sources. The product objective is to improve SideStore’s maintenance and update experience while preserving the accepted full-parity scope. These are statements of intent. They do not select a license for byStore source, grant permission to any third-party code, establish that this checkout is already publicly published, or authorize a binary channel.

The owner has said that publishing source is acceptable and source availability is intended. The exact corresponding-source commitment, its delivery method and its covered build inputs have not been finalized. No root `LICENSE`, `NOTICE` or `COPYING` was found; no app/helper/widget SPDX grant has been selected. The exact public IPA/channel choice is also `OWNER_DECISION_PENDING`.

“Non-commercial” is recorded as the owner’s project objective, not as a restriction on recipients. If the intended license would prohibit commercial use by recipients, that restriction conflicts with Open Source Definition criterion 6, which disallows excluding a field of endeavor such as business use ([OSI Open Source Definition](https://opensource.org/osd)). The owner must clarify that distinction before selecting terms. This record does not choose a license or change the project’s open-source intent.

### Current target and dependency closure

| Target | Current product/source status | Package/link and distribution finding |
|---|---|---|
| `ByStore` | Xcode application target; one app shell in `Apps/ByStore/App/ByStoreApp.swift`. It embeds `ByStoreWidgets.appex`. | Links only local `ByStoreDomain`, `ByStoreWorkflows`, `ByStoreInfrastructure` and `ByStoreWidgetShared` products plus Apple system frameworks. The four local package manifests have no remote package dependency. First-party target license remains `OWNER_DECISION_PENDING`. |
| `ByStoreWidgets` | Xcode app-extension target; `Extensions/ByStoreWidgets/ByStoreWidgetBundle.swift`; embedded in the main app. | Links only local `ByStoreWidgetShared`; no third-party framework, native binary or resource is in its project build phases. The target needs its own explicit license/source coverage in the future release matrix. |
| `ByStoreBackupHelper` | Separate Xcode application target; `Apps/ByStoreBackupHelper/BackupHelperApp.swift`; currently not embedded by the main app. | Links only local `ByStoreWidgetShared`. A future separate helper distribution is a separate target/artifact qualification, not implied by the main app’s status. |
| `ByStoreIntegrationTests` | XCTest bundle under `Tests/Integration`; test-only, not a shipped product target. | Links the four local packages and Foundation. Its dependency is test coverage, not app redistribution. |

`ByStoreDomain` and `ByStoreWidgetShared` have no package dependencies. `ByStoreWorkflows` and `ByStoreInfrastructure` depend only on local `ByStoreDomain`; all four manifests declare Swift 6 and iOS 15. The Xcode project lists only these four local package references; it lists no remote Swift package, XCFramework, third-party static/dynamic library or third-party resource in the four target build phases. The current application and helper sources are shells, the widget has a bundle entry point, and the Xcode resource phases contain no bundled third-party assets. No IPA/release archive was found in the workspace.

The root repository separately tracks candidate source trees in `Dependencies/IDevice` and `Dependencies/RemotePairingKit`. They are part of a future public source-repository payload unless deliberately excluded under a reviewed source-distribution plan, but they are **not** in the current Xcode product link closure or any local Swift package manifest. Their source-tree licenses and later binary/link obligations are separate. `ref/SideStore` and `ref/sources` are inspection/reference trees, not current byStore target inputs. `LocalDevVPN` is an external companion app and is not bundled or redistributed by the current targets. No `SideBackup` implementation or IPA/archive library is currently linked; `ZIPFoundation`, `SemanticVersion`, `Nuke` and `MarkdownKit` are not in the current byStore package graph.

### Component/source evidence and present disposition

| Component/source | Exact evidence and license status | byStore source/target disposition and obligations |
|---|---|---|
| byStore-owned app, helper, widget and package code | No project-root license or target-specific SPDX terms selected. | Current first-party code; do not call it a licensed open-source release yet. Owner must select rights for each target/source unit and preserve contributor/copyright records. |
| SideStore | Pinned reference `cd260851ae99bf1fc946b123db24e89c8cd21dc6`; root [`LICENSE`](../ref/SideStore/LICENSE) states AGPL-3.0. Exact source trace is in [SRC-0001/SRC-0002](roadmap/source-catalog.md#src-0001), [SIDESTORE audit](ref/SIDESTORE.md) and [DEP-001](ARCHITECTURE.md#dep-001). | Behavioral reference only; no SideStore app source or assets are in current product targets. Any later copied/adapted covered code requires exact file-level notice/modification mapping and corresponding source/build materials. Root license is not an asset-wide grant. |
| SideSign | Pinned submodule `752d1ef602aa792a432ffa1e71646dc1ecf7363c`; pinned README declares GPL-3.0 and credits AltSign/PyDunk; no standalone package `LICENSE` was found. See [SIDESIGN audit](ref/SIDESIGN.md) and [SRC-0162](roadmap/source-catalog.md#src-0162). | Not in current byStore target closure. If selected/adapted, keep its declaration, attribution and any file-level notices; investigate the exact inherited expression/grant. GPLv3/AGPLv3 combination permission under GPLv3 §13 does not relicense either project’s portions. |
| Minimuxer | Pinned source `12be70dc2627307a16bfd2dc7a009080d5bec909`; its root [`LICENSE`](../ref/SideStore/Dependencies/minimuxer/LICENSE) provides AGPL-3.0 evidence. See [MINIMUXER audit](ref/MINIMUXER.md) and [SRC-0163](roadmap/source-catalog.md#src-0163). | Reference/candidate only; not linked by the current Xcode targets or local manifests. Future selected gateway source/binaries require retained per-file/vendor notices, corresponding source and exact target/feature closure; accepted gateway choice is not reopened here. |
| IDevice | Current candidate source tree has [`LICENSE.txt`](../Dependencies/IDevice/LICENSE.txt) with MIT text and Jackson Coxson copyright. BST-DEV-0032 records upstream source pin `3e55c8486b2057e40c1f74aaaa1155c82341cf76` plus its byStore patch/build receipts. | The tracked source tree is not linked by current Xcode or SwiftPM targets. Retain its MIT notice for public source distribution. A future compiled artifact still needs selected Cargo/transitive feature closure, generated-input/build provenance, native notices and artifact correspondence under the existing DEP/DG gates. |
| RemotePairingKit | The tracked candidate tree’s [`LICENSE`](../Dependencies/RemotePairingKit/LICENSE) contains GNU AGPL version 3. `docs/REF.md` identifies upstream candidate commit `e3f70d16c0c551540a533a39d540e78e5b0a60a8`; the local tree is not a linked target dependency. | Source-only repository candidate today. Preserve AGPL text/notices if the tracked tree is publicly conveyed. Exact local-to-upstream source correspondence, transitive OpenSSL/native closure and any future product linkage remain separately qualified. |
| CodeSignKit, AnisetteKit, GSACryptoKit, EMProxy and other candidate packages | Existing [ADR-025 DEP/CRATE/BIN register](ARCHITECTURE.md#dependency-licensing-and-redistribution-policy) records exact evidence, including AGPL-3.0 texts, extra README scope/channel restrictions and incomplete artifact closure. | Not present in current byStore Xcode target/package graph. Candidate/reference evidence is not current integration or release approval; rerun exact-version, target, notice and artifact checks if selected. |
| Unicorn | Existing [BST-ANI-0003](roadmap/tasks-039-079.md#bst-ani-0003) and [ADI audit](ref/ADI.md) record GPL-2-only bitmap source/object in the inspected candidate, conflict with the proposed AGPLv3 combination, and iOS minimum 26.5 against accepted iOS 15. | Not in current targets; excluded from current distribution pending a sufficient compatible grant or a reviewed compatible implementation/path. Rebuilding the same GPL-2-only code does not cure the license conflict. |
| rsemu | [DEP-053](ARCHITECTURE.md#dep-053) records the source-built interpreter selection under ADR-015. | Controlled laboratory preparation only. Require package and compiler-runtime attribution, exact linkage and matching release source. No right in ADI follows. |
| ADI libraries / ODA | The two opaque `.so` files are absent from the inspected source trees; no applicable license, rights holder, lawful source/build chain or redistribution grant is established. [BST-ANI-0005](roadmap/tasks-080-119.md#bst-ani-0005) records historical artifact identities and the conflicting advertised/observed ODA ZIP digest; [BST-VAL-0006](roadmap/tasks-274-313.md#bst-val-0006) now records per-mode source, integrity, rights and provider evidence gaps; no authorization was established. | Not in current targets. Acquisition, download, execution, caching, hosting, mirroring, bundling and redistribution remain blocked by DG-003/DG-006/DG-010/T16 until their exact requirements are met. Remote mode is not an implied grant or proof that local mode is unnecessary for full parity. |
| LocalDevVPN and public IPA sources | LocalDevVPN is a separately installed external companion; SideStore reference manifests/catalogs and IPA URLs are not byStore binary dependencies. | URI/service integration is not redistribution of the companion. Bundling, mirroring, caching or hosting its app/software or third-party IPAs requires a separate exact rights/channel review under DG-008/010. Metadata indexing alone is not equated with hosting the IPA. |

### Corresponding source, notices and delivery scenarios

The owner’s source-publication intent is recorded; there is no completed matching source archive or source-offer receipt for a released IPA because no IPA has been released. A future public source/binary package must map each shipped app, helper, extension and support artifact to exact source revisions and modifications, package/lock manifests, build scripts and generated-input declarations, required copyright/license/NOTICE texts, component exceptions, and available source-to-binary/SBOM evidence. For covered copyleft products, provide the exact corresponding source and any modification notices; include installation information or relinking material when the selected license and actual target/channel require it. Distinguish those legal requirements from additional recommended reproducibility records. The generic existence of this repository or a source manifest is not a matched offer/package receipt.

| Scenario/channel | Present status and consequence |
|---|---|
| Public open-source source repository | Intended, but actual public publication, a root/project license and exact target grants are not verified. Tracked IDevice/RPK source has its own license files; `ref/` is not an app input. |
| Public binary / direct IPA | No IPA exists in the workspace and no direct route is selected. Before a binary release, qualify the final target closure, corresponding-source delivery, notices, installation/relink information as applicable, signatures/entitlements and every DG/T16 requirement. |
| Source-hosted IPA or alternative application distribution | No channel selected. Hosting the IPA is object-code distribution; merely indexing metadata is a distinct act. Review the actual server, redirect/cache, recipient and source-offer behavior instead of presuming either blanket publisher liability or exemption. App Store compatibility restrictions in selected candidate READMEs remain material if such components are later selected. |
| User-side sideloading | A product capability and recipient installation path, not proof that byStore has distributed its own IPA. If byStore supplies or hosts the IPA, binary obligations still need a channel-specific review. |
| Proprietary/source-restricted | Not the owner’s stated direction. Retained only as a scenario: the chosen AGPL/GPL components/adaptations cannot be treated as proprietary-compatible without applicable permissions or reviewed replacements; no such package is currently selected in target closure. |
| Private development/testing | Original first-party implementation and synthetic tests can proceed. A private label, user possession or public URL does not create missing rights for copying, executing, integrating or conveying restricted third-party bytes. |

### Owner decisions and release gates still open

1. `OWNER_DECISION_PENDING`: exact byStore application, helper and widget license/SPDX selections and the owner/contributor rights basis for each target.
2. `OWNER_DECISION_PENDING`: whether “non-commercial” describes only byStore’s project objective or would restrict recipient commercial use. If the latter is intended, it is incompatible with the stated open-source designation under OSD §6; no choice is made here.
3. `OWNER_DECISION_PENDING`: exact corresponding-source commitment, covered targets/revisions/build inputs, source delivery/offer method, access duration and any applicable installation/relink materials.
4. `OWNER_DECISION_PENDING`: final public channel for source and IPA (direct, source-hosted, alternative distribution, user sideload flow or another selected route), including who hosts/releases each artifact.
5. `BLOCKED` until per-target final bytes and selected components satisfy applicable DG-001–010 and T16 requirements. This is a release/inclusion restriction; it does not block the completed documentation item or unrelated original engineering.

**Validation boundary:** This profile was made from the working-tree Xcode/package/source evidence and referenced pinned audits. It does not claim app build, device, live service, rightsholder-contact, grant, release-artifact, source-offer or legal-review evidence. Task-specific repository checker results are recorded in BST-VAL-0001.

<a id="bst-val-0050-release-policy"></a>

## BST-VAL-0050 — Owner-approved target licensing and source delivery

**Written owner decision, 2026-11-19.** The project owner approved **AGPL-3.0-only** for all byStore-owned
code they have authority to license. All applicable third-party licenses and notices remain in force. byStore is
private and under development. When the app is operational and ready for release, the planned public delivery is
free of charge with corresponding source and attribution. **GitHub Releases** is the owner's preferred future
binary delivery channel. The decision supplies a planning baseline for evaluation under DG-001 and DG-007.
Publication, making the private repository public, and releasing any artifact require separate owner authorization.
Free distribution describes the publisher's price. The AGPL grant places no noncommercial restriction on recipients.

### Exact target and delivery roles

| Subject | Owner-source terms | Planned published or signed role |
| --- | --- | --- |
| `ByStore` for iOS and iPadOS | AGPL-3.0-only for byStore-owned code | Owner-controlled GitHub Release is the preferred host for a qualified byStore IPA and its matching source. Exact signers, target identifiers, entitlements, profiles and permitted install or re-sign route are established by VAL-0007, VAL-0052 and VAL-0042. The current `com.example.bystore.local` identifiers are development fixtures. |
| `ByStoreWidgets` for iOS and iPadOS | Same grant for original extension and shared code | Extension deliverable within the main IPA. Include its source and resources and qualify its own signature, group permissions and nested identity with the app. There is no separately hosted widget binary planned. |
| `ByStoreBackupHelper` for iOS and iPadOS | Same grant for original helper and shared code | Separate byStore-built helper application. Pin and qualify its own source, signature and digest for the approved M12 distribution or embedding path. Only a qualified first-party helper may be supplied with the release. The stock reference helper and other projects' helper IPAs are excluded. |
| Support sources, build recipes and package inputs | Same grant for byStore-owned code | Publish the sources and build support required to reconstruct the approved targets. A separate executable, vendored library, resource or support download needs its own closure and matching terms. The `ByStoreIntegrationTests` target is test-only and is never a release binary. |

LocalDevVPN, SideJITServer, Apple services and a user-selected Anisette service are operated or delivered externally.
Record the actual external operator, license, signing or service terms where needed. A catalog may describe and link
an externally hosted IPA. Any byStore-hosted, mirrored, cached or redistributed bytes require review of the exact
act, origin and grant. Project-maintained release assets must be byStore's own authorized artifacts plus their
required release materials.

### Why AGPL-3.0-only

The app, helper, extension, and their four local Swift packages currently contain original byStore implementations.
The source repository also carries upstream IDevice under MIT and adapted RemotePairingKit under GNU AGPL v3,
with the source and modification evidence in [third-party notices](../THIRD_PARTY_NOTICES.md). Neither native source
tree is linked into the current product. An MIT release for wholly original source is possible in principle, but it
would not be the grant for adapted AGPL code or an AGPL-covered combination. AGPL-3.0-only matches the owner's
choice and the accepted path for AGPLv3 reference adaptations. GPLv3 is a different first-party choice. GPLv3 and
AGPLv3 §13 allow covered portions to be combined under the stated terms while retaining their respective licenses.
Account for source of both portions and applicable network-source obligations. A GPL-2.0-only portion does not
become compatible with AGPLv3 through this permission. Apply exact file and dependency terms and keep incomplete
grants excluded. See the [AGPL v3](https://opensource.org/license/agpl-3.0), [GPL v3](https://opensource.org/license/gpl-3.0)
and [SPDX version distinction](https://spdx.org/licenses/AGPL-3.0-only.html).

### Source and notices for each release

1. Produce a reviewed public source export or repository revision for the exact candidate. Make the matching source
   and notices available without a fee or login with each downloadable covered binary. Link from the same release
   location to the exact revision and to the freely accessible corresponding-source archive if it is separate. Keep
   the source accessible while offering the matching binary and for any longer period required by the delivery terms
   used. A moving branch or a generic link to byStore does not identify the corresponding source.
2. Include the preferred form for modifying all shipped covered code, applicable vendor code and exact patches,
   copyright and modification notices, full license texts, manifests and lockfiles, asset source and build
   configuration, and scripts and instructions for controlling generation, compilation and installation. Pin tools,
   versions, features and build options. Include covered code needed to build or install, reproduce generated
   headers/resources or attach them with their required inputs, and account for applicable system-library exclusions.
3. Provide any required AGPL source offer for remote interaction with a modified covered program and any applicable
   GPL/AGPL §6 installation information or LGPL modified-library relinking/replacement material. Verify recipients
   can use the allowed build/install path for the shipped variant. Instructions use eligible recipient or release
   authority. Keep private signing identities and provisioning secrets, account and device material, private user
   data, reference checkouts, proprietary SDK binaries and unqualified artifacts out of the public export.
4. Deliver [LICENSE](../LICENSE) and [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) with the source and provide
   applicable notices and source access with the binary distribution. The release record binds the tag/commit,
   published source and notice files, target and feature closure, signature/entitlement evidence, and exact artifact
   digests. The recipe, SBOM, inspection and checksums support reproducibility and verification. They do not replace
   the legal requirements for corresponding source, notices or downstream rights.
5. Release engineering reviews the public export and what GitHub will expose for the selected tag, including history
   when republishing a repository. Only the owner can authorize publication. Original artwork, app acknowledgements
   or later support bundles must be tied to actual delivered resources and reviewed under DG-008/010 and their
   assigned tasks. The current project has no acknowledgement surface beyond its shell.

### Channel qualification still required

| Route | Policy and evidence required |
| --- | --- |
| Public source | Approved direction once ready. Verify authority over the exported source and files, include applicable licenses and modifications, and review the exact export for nonredistributable inputs and protected material. |
| Owner-hosted first-party IPA on GitHub Releases | Preferred future channel. GitHub attaches assets to a tag and can present the matching source. Hosting confers neither Apple authorization nor installability. Review the actual Developer Program agreement, installation information, distribution terms and the recipient path before publishing any IPA, including a proposed unsigned or re-signed route. [GitHub Releases documentation](https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases) · [Apple Developer Program agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/) |
| App Store, Custom App Distribution, TestFlight and registered-device testing | Each has separate eligibility, terms and scope. App Review 2.5.1 and 2.5.2 affect the intended APIs and installation of other apps. The standard EULA limits transfer and modification, with a limited open-source carve-out in its modification clause. Review any proposed EULA, platform terms, signing restrictions and additional upstream README restrictions against actual GPL/AGPL recipient rights. App Store compatibility has not been established for byStore. TestFlight and Ad Hoc are limited testing/distribution routes. [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) · [Apple standard EULA](https://www.apple.com/legal/internet-services/itunes/dev/stdeula/) · [Apple program agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/) |
| Apple-authorized alternative distribution | Marketplace and web distribution have platform, region, entitlement, notarization and eligibility requirements. A generic GitHub download is distinct from Apple's Web Distribution program. Reassess the exact channel and recipient conditions if selected. [Alternative marketplaces](https://developer.apple.com/support/alternative-app-marketplace-in-the-eu/) · [EU Web Distribution](https://developer.apple.com/support/web-distribution-eu/) |
| Independent development and local tests | May proceed within the already authorized scope using original source, synthetic inputs and verified local dependency candidates. The public release date, selected signing route and legal review do not gate these checks. Unknown rights still block the affected third-party actions. |

AC1–AC3 at position 050 cover the written plan. VAL-0007 qualifies the actual channel, VAL-0010 qualifies the
pre-sign closure and grants, VAL-0052 assembles exact signed candidates, and VAL-0041 and VAL-0042 inspect their
closure and installation. No DG-002–010 component or artifact permission is conferred by the first-party grant.
The owner retains the applicable legal and administrative decisions. Keep the SideSign inherited source spans,
kit README terms, selected native closure, incompatible Unicorn portions, opaque ADI bytes and third-party asset,
companion, operator and IPA rights gated as recorded by ADR-025.

<a id="adr-030"></a>

## ADR-030 — Protected identity key-copy handoff

**Status:** ACCEPTED. **Qualification:** Runtime and protected-store qualification remain separate implementation gates.

**Context:** BST-APP-0018 needs distinct user-facing protected export and protected key-copy semantics. The existing
M06/M17 path already provides encrypted PKCS#12 output and one-use `ExportLease` protection. ADR-017 prohibits
plaintext private-key export and plaintext clipboard fallback.

**Options considered:**

1. Keep key-copy permanently unavailable and expose only protected export.
2. Define a distinct M06-authorized protected key-copy handoff over the existing protected export infrastructure.
3. Copy private-key bytes or a reversible unencrypted payload to the clipboard.

**Decision:** Reject option 3. Protected export creates a user-directed encrypted PKCS#12 artifact through the existing
export flow. Protected key-copy is a separately named, operation-specific delivery of the same encrypted identity
container to one exact M06-admitted protected recipient. Its purpose, consent, destination binding, and completion
receipt are distinct; its codec, encryption, staging, lease, protected-file output and cleanup machinery are shared
with protected export. It is not a clipboard write. No raw private-key bytes, plaintext P12, private-key text,
reversible secret, or bearer capability is placed on the general clipboard, in logs, previews, diagnostics, or
presentation snapshots. Do not introduce a second key store, authority registry, cryptographic format, codec, or
export mechanism.

**Authoritative destination admission:** M06 alone decides whether the exact proposed destination/recipient is eligible
for this operation. It may admit only a destination that its current owner policy and the existing M17 protected-file
adapter can serve as an encrypted PKCS#12 handoff with an exact recipient-bound, expiring, one-use `ExportLease`.
Unsupported, unavailable, changed, or unbound destinations fail closed. A destination enum, picker result, caller
assertion, URL/path, or recipient identifier is input to that policy and never evidence that a destination is safe.
Presentation cannot make or cache a safety classification. Admission does not assert that the recipient is trusted;
it only permits the exact protected transfer to that recipient under the lease. The general clipboard is never
admissible. M06 uses its existing owner policy and M17 adapter; no second admission authority or registry is created.

**Authorization and handoff boundary:** Consent is explicit, operation-specific and bound to the exact identity and
identity/inventory revisions, installation/account/team scope, current generations, operation/attempt, admitted
destination/recipient, encrypted format and deadline. M06 verifies the answer against its live pending
`DecisionPort` request and consumes it exactly once; a Boolean flag or caller-created approval value is insufficient.
Immediately before the first irreversible output handoff, after any suspension and while serialized against identity
mutation, M06 revalidates the current identity and inventory revisions, exact scope and generations, current owner
operation, destination admission and recipient, consumed consent state, deadline, and the exact `ExportLease` authority
including owner, purpose, recipient, destination, format, operation, scope, generations, expiry and unspent/unrevoked
state. M17 atomically claims the matching lease immediately at protected output access. No bytes are handed off if a
binding changed or the lease cannot be claimed. A stale record, scope/generation/destination change, cancellation,
expiry, revocation or replay fails closed. Reconciliation of an unknown outcome is exact and cannot issue a second
output.

**Lifecycle and security:** The existing encrypted container and system protection primitives are reused. The lease is
short-lived and operation-owned. Expiry, cancellation or revocation blocks new borrows; an active borrow drains before
cleanup. Cleanup failure retains protected recovery evidence and never downgrades to plaintext. M06 remains the sole
identity/key owner and serializes transfer with key mutation. A receipt contains no key or file bytes. A prior
authorization never creates another output.

**Consequences:** CON-M06 and its public Domain contract expose owner-mediated destination admission and protected
handoff while retaining the shared M17 `ExportLease` boundary. BST-APP-0018 acceptance criteria and roadmap dependencies
must require the owner policy, exact binding, revalidation, replay rejection and production evidence. Tests cover
identity/scope/revision/generation/operation/destination binding, operation-specific consent, single-use and replay,
cancellation, expiry/revocation, borrow draining, cleanup failure, unknown outcomes and redaction. T04/T15 and
app-hosted runtime qualification remain separate gates. This architectural acceptance does not claim that a production
M06 adapter or handoff is already implemented or qualified.

**Approval condition:** The architectural direction is accepted with the destination policy, shared-infrastructure
distinction and immediate pre-handoff revalidation requirements above. No additional security exception or authority is
created.

**P12 export policy clarification:** M06 alone establishes the persisted, per-key owner policy as unestablished,
non-exportable or exportable. Imported and generated keys start unestablished. Only the verified account/team owner
may authorize a separate policy change, with fresh explicit consent bound to the exact key, protected reference,
scope, identity and policy revisions, and generations. M17 persists the M06 decision with revision-checked atomic
writes and cannot establish policy. A non-exportable owner policy may change only through this operation when the
underlying key and protected-storage mechanism permit export. Hardware-backed, platform-restricted and otherwise
intrinsically non-exportable keys remain non-exportable regardless of owner consent. Legacy records without policy
remain readable and ineligible until explicitly authorized. Reads, imports, lifecycle transitions, recovery and
operation-specific consent cannot grant or transfer exportability.

An export additionally requires fresh, single-use consent for that exact operation, active or retained-local-only
lifecycle, verified key/certificate correspondence, an admitted protected destination and recipient, canonical P12
protection and an exact single-use ExportLease. M06 and M17 revalidate the current policy and identity at handoff.
Separate authorities are revalidated at their respective boundaries. No key-copy, plaintext or automatic export
authority is created.


<a id="adr-031"></a>

## ADR-031 — Certificate revocation observation and admission

**Status** ACCEPTED. The owner approved residual remote concurrency risk for certificate revocation under this contract.
Local execution and external qualification require their own evidence. ADR-032 governs other Portal operations.

The pinned SideSign certificate list binds a resource ID to certificate content. The paid route exposes a status field.
The free route inspected here lacks authoritative status evidence. The logical DELETE becomes a method-overridden
wire POST in the pinned transport. The wrapper's serial-number fallback, empty responses and tolerant deletion decoder
are insufficient for byStore admission or outcome attribution. No server revision or conditional delete is established.

**2026-12-24 amendment.** A mandatory status field excluded the pinned Personal Team representation. Accept the
bounded race between a second complete authenticated list and a single DELETE for the owner's exact local binding.
Both lists must uniquely match the exact M06 DER SHA-256 and server ID on the M03-selected route. Paid requires
recognized active status. Only the free developerServices2 schema may omit the field. Omission stays unknown for
display and signing. Explicit null, unexpected free status, ambiguity, partial pages, route change or missing
authorization refuse dispatch. No serial fallback. Require consent and protected leaf under the current M17 writer,
including for capacity recovery. Explain dependent profile impact before consent. Never select another certificate,
infer success from disappearance or retry an uncertain handoff. If ownership or impact cannot be bounded, offer
protected import of an eligible identity or explicit management by the account owner. No automatic quota cleanup.

`PortalCertificateObservationDigest` uses SHA-256 over length-prefixed fields. Each length is eight unsigned
big-endian bytes. Text is UTF-8 without normalization, UUIDs are lowercase hyphenated ASCII, integers are eight
unsigned big-endian bytes and leaf DER SHA-256 is its 32 raw bytes. Version 1 orders fields as follows.

1. Domain tag `byStore.portal.certificate.observation.v1`, leaf DER SHA-256, resource kind, exact resource ID.
2. Installation UUID, account UUID, exact Apple team ID, observed status and listing route.
3. Session UUID, Portal lease UUID and the literal `portalMutation`.
4. M06 intent operation UUID, attempt UUID and effect UUID, then M05 operation UUID, attempt UUID and effect UUID.
5. Identity UUID, identity revision, inventory revision, configuration revision, account, session and team generations.

Distinct request IDs and monotonic read intervals bind the original and refresh separately from the digest. The exact
lease and operation deadline are checked independently. The digest confirms matching facts and frozen bindings.
Authority comes from the current M03 session and M06 intent, consent and identity, plus M17's durable admission.

M03 validates distinct `.signingIdentity` and `.portalMutation` purposes. M06 owns the identity intent and current
protected binding. M05 owns the separately identified Portal effect, authenticated listing and transport. M17 joins
these in its existing private writer. Generic reducer admission and BST-PST-0018 cleanup dispatch retain their existing
closed scopes. Irreversible dispatch is limited by the following ordering.

1. M06 binds operation-specific consent to its exact intent, identity, revisions, generations, target and deadline.
   M05 prepares the correlated effect and an immutable request. M17 reserves the intent under a unique natural key
   scoped by installation and originating M06 operation. Reserving again returns the original state or a conflict.
2. M05 refreshes the authoritative observation. A candidate may proceed only with the same digest, exact scope and
   independent current identity and configuration evidence.
3. M03 fences current lease authority through synchronous transport handoff. Under that fence, the M17 writer compares
   current configuration and account/session/team generations, identity and inventory revisions, consent/intent identity,
   exact reservation and fresh observation. It commits the single-use claim and keeps cooperating local writers fenced
   until the prepared request is synchronously accepted by the transport or definitively refused. Fence acquisition
   order is M03 then M17. Callbacks and response waiting occur after release. Cancellation, deadline, uncertain commit
   and stale authority before submission suppress dispatch. An async precheck followed by an unfenced send is invalid.
4. Only the winning in-process claim may hand off the request. An unresolved claimed row after termination is
   possibly dispatched. A response bound to that exact effect may record confirmed success or rejection only under
   an established response profile. Partial or unknown results retain the correlation and applicable holds, including
   after a post-dispatch save failure. Outcome recording may preserve independently verified evidence under the
   original binding even after current authorization has changed.
5. Recovery reads the same reservation and may observe the exact resource. Later absence is an observed state.
   It cannot establish that the specific effect executed. An unresolved claim grants no retry or replacement
   authorization. M06 interprets verified outcomes and owns any subsequent lifecycle transition. Key deletion needs
   a separate authorized operation.

The schema for the future journal extension must add only a narrowly owned, versioned record and unique key to the
existing M17 store. Preserve existing journal/outbox rows and reducer semantics. Bind durable intent and effect IDs,
scope, revisions, generations, consent identity, observation digest, claim identity and typed outcome. Persist no
lease bearer, raw request, certificate material or process-monotonic authorization. A restart invalidates transient
authority and leaves a claimed effect protected. Local persistence and the external service have separate
transaction boundaries. Remote state may change after the final observation and the protocol proves no remote
exactly-once guarantee.

BST-POR-0009 delivers value and cache foundations. BST-POR-0008 owns controlled transport and this narrow journal
and handoff path. BST-IDN-0008 owns the M06 workflow and lifecycle interpretation. BST-ACC-0001 provides the actual
M03 authority fence for production composition. Synthetic fault injection, restart/readback, native protected-store
and app-hosted checks qualify the local path. Exact selected-route requests and responses require separately
authorized service qualification. Free-team status stays unknown. Qualify its distinct listing and outcome decoder before live use.

**Accepted lifecycle amendment for BST-IDN-0008.** The owner authorized new revocation only for current
`active` and `retainedLocalOnly` identities. M06 requires an authoritative protected leaf binding, exact
certificate/resource association, frozen revisions, current M03 authority and one-use consent. This local
condition is independent of M05 remote eligibility. Missing, unusable or nonexportable private-key bytes
do not disqualify the operation. M06 never borrows the signing key for revocation.

The new-operation allowlist is separate from historical readback and settlement. Under current independent
M03 signing-identity authority, M06 can settle a verified success for the original identity revision and
exact protected references. It rechecks current scoped inventory and configuration in the M17 writer. A
different account/team generation or replaced identity leaves the original confirmation recoverable.
Reconciliation issues no Portal request and confers no new consent.

The existing M17 V11 writer commits the exact revoked identity and correlated owner settlement on the same
certificate-journal row in one transaction. M17 publishes the replacement admission snapshot before the
writer barrier opens. It removes the temporary reservation only when the exact transition and claim commit.
The settled identity's signing key remains nonborrowable through the same admission gate, including at the
point an earlier lease attempts to access bytes. A callback already inside the borrowing boundary drains
under the existing rule. Release of a process-local borrow remains available. Uncertain local saves close
admission until exact readback. The durable marker restores admission after reopening. Earlier writer
versions cannot open the V11 format. The existing journal remains the only outcome store.

Verified rejection and proven non-dispatch close only their original reservations. An unclaimed reservation
can record non-dispatch by exact CAS. A concurrent winning claim defeats that CAS. Possible dispatch, partial
outcomes and unknown outcomes retain their holds. An independent owner operation is required to remove
protected material. The free route requires the exact M05 listing and eligibility evidence specified above.
Selected live route and device qualification remain under G04.

<a id="adr-032"></a>

## ADR-032 — Portal protocol evidence and operation availability

**Status** ACCEPTED. The 2026-12-24 owner directive supersedes the earlier reservation of four operation decisions.
ADR-031 remains exclusive to certificate revocation.

CON-M05 previously required a server-issued token even for purely observational resource metadata. In the pinned
SideSign device, App ID, group, certificate and profile paths, stable IDs and payloads establish identity or a state
observation. They do not establish server-conditional processing, idempotency, status lookup or atomic read/write
behavior. Server support outside the inspected transport remains unknown.

Keep `PortalResourceRevision` as the opaque server-issued CAS token. A read descriptor uses
`PortalResourceVersion.server` or `.unversioned`. Local P06 revisions belong to the cache stream and record writer.
The conditional preflight type distinguishes exact presence, observed absence and unknown state. Use genuine server conditions or effective
uniqueness where established. No downgrade after a conflict. For the unversioned reference operations below,
the owner accepts a residual race with outside writers, including a duplicate, quota consumption or lost edit.
These four decisions replace universal CAS as an implementation prerequisite.

- **PORTAL-CREATE-POLICY.** Observe exact natural-key absence twice for device UDID, bundle ID, group identifier,
  CSR public key or manual profile specification. Check tier, eligible type, quota and existing candidates before
  one create. Resolve an already present match separately by ID and content. Never infer creation from it, assume
  a numeric quota from list length or revoke to make room. Require issued leaf/key correspondence for CSR.
- **PORTAL-EDIT-POLICY.** Rename, change capabilities, disable, update or remove only the exact existing device,
  App ID, group or profile for which the route supports the verb. Bind original ID, full affected fields, desired
  delta and known dependents. Require separate destructive consent for disable or removal. Preserve unrelated
  data. Refuse hidden cascades, changed ownership, unknown impact or replacement disguised as an edit. Leave the
  object intact and offer targeted owner management where dependent impact cannot be bounded.
- **PORTAL-RELATIONSHIP-POLICY.** Bind App ID, exact group, complete current set and proposed set. Re-read all
  members and both endpoints, preserve every unrelated member and submit only the authorized addition or removal
  in the full set. Reconcile against the complete resulting set. Refuse partial lists and unrelated deltas.
- **PORTAL-PROFILE-GENERATION-POLICY.** Treat App-ID-based retrieval as possible generation or regeneration,
  never a retryable read. Freeze team, app, ID, devices, certificates, groups, entitlements and existing profile
  or exact absence. Require scoped issuance authority and disclose potential replacement. Verify the signed
  profile, membership, expiry, grants and correspondence before use. Prefer exact existing-profile download by ID
  when eligible. Preserve last-good on ambiguous issuance or invalid output.

M05 checks fresh complete authenticated observations before intent and immediately before handoff, including the
same lease, route, authority, configuration, generations, exact effect, deadline, relevant quota and impact. Freeze
the whole relevant set in the prior digest, including absence. Require explicit scoped intent and disclose the
residual risk. M17 serializes overlapping targets under the existing journal through a single handoff. No local
digest or lock provides remote atomicity. Revalidate exact response identity, bounded content and authoritative
readback where available. Empty, ambiguous, partial or lost replies retain original attribution and require
reconciliation without replay. A list can establish current state but cannot prove who performed an operation.
No acceptance of an unbounded risk or unqualified route. BST-POR-0010 owns the wire implementation and
BST-APP-0039 the composition proof. G02/G04 remain independent.

Existing token-bearing P06 payloads retain their original revision field and read as server-versioned metadata. New
unversioned entries encode an explicit marker. Ambiguous or missing evidence fails closed. A cached token never proves
fresh authority. No schema migration reinterprets a prior digest or cache revision.

BST-POR-0009 corrects contracts and P06 decoding and tests immutable observation binding. BST-POR-0008 delivers bounded
team and resource reads, and separately the ADR-031 certificate effect. BST-POR-0010 retains the remaining Portal mutation
adaptations including certificate issuance and profile generation. Production account composition depends on M03's owner
authority. The application may present scoped fixture-based paths before the real-use gates. Requalification is bound
to actual current source and contract evidence. Distribution and licensing requirements remain with their exact scopes.


**Accepted BST-IDN-0006 acquisition extension (2026-12-30).** CON-M06, ENT-07/08/09, P04 and WF-08
required durable custody before CSR submission. The prior P04 lifecycle had no acquisition state and could not
atomically publish completion for a newly issued identity. The bounded M05 listing exposed metadata without a
receipt-bound material read. M06 now uses a distinct acquisition in the existing M17 owner lane. Its protected key
reference and exact CSR survive interruption. M05 keeps the existing ADR-032 claim and receipt as the authority for
remote effects. An exact M05 receipt admits a bounded authenticated read of the issued certificate for M06.
M06 checks its certificate, team, issuer, validity and protected-key correspondence before the atomic P04 publication.
Keep the original operation and protected key through partial or uncertain issuance. A conclusive no-dispatch record
allows local refusal or cancellation. A generic certificate listing supplies no operation attribution. Quota exhaustion
requires user-directed handling and does not authorize revocation or substitution. Writer V28 admits the new lifecycle
payload. Older payload formats retain their original encoding. T04, T06 and T15 cover the local boundaries. G04 remains
the separate real-use qualification.


<a id="adr-033"></a>

## ADR-033 — Verified publication of pending account imports

**Status:** ACCEPTED by the project owner for BST-ACC-0001. Real authentication, provider, device, delivery and
compatibility qualification retain their existing gates.

The legacy SideStore envelope can omit the Apple password and supplies neither a verified realm/DSID nor an authenticated
session. SideStore restores the locator, ADI and certificate before a separate sign-in. byStore preserves both input modes
and allows authentication with explicitly scoped candidate inputs. An included password is an input to M03 only.

M12 validates the exact artifact and obtains operation-bound approval before storing protected pending material. M03
authenticates the live attempt and verifies the exact Apple realm/DSID. For an existing destination, the verified identity
must agree with the committed account. A legacy locator without trusted origin may proceed only with explicit approval of
the verified destination identity. M04 verifies the applicable provider and ADI association and M06 independently approves
the signing identity and key association. A candidate, password, cached token, file checksum, email or certificate serial
cannot grant account, Portal or key-use authority.

M17 records pending and terminal evidence through the existing private recovery journal and enforces the shared ADR-028
registration, preconditions and scoped CAS in the publication transaction. Publication includes the original pending
candidate, the approved destination and the approved owner records. Only their committed evidence may suppress a repeat
bootstrap. The previous account and owner records remain active until publication. Core Data publication and its receipt
are one transaction. Vault, files and external services retain separate receipt and reconciliation boundaries.

The protected pending state survives restart under the original operation, artifact, scope, provider revision and hold.
Resume verifies the current candidate and owner state and requires fresh attempt authority. A proven-unstarted publication
may use a fresh, consent-bound writer attempt under the same retained transfer. Challenges, codes, input leases and
live session grants remain transient. Retention uses the M12 owner's finite expiry, which limits use without itself
deleting protected material. Cancellation and an uncertain result preserve exact evidence for owner cleanup or readback.
V12 keeps the old records readable for history. A legacy unverified account row is quarantined from current account work,
without activation, reassignment, deletion or credential retirement.

This supersedes only the login-after-publication account-import sequence in ADR-017 and CON-M12. CON-M03, P02, ENT-01,
WF-35 and SET-003 follow this ordering. Existing independent M06 import decisions and protected export rules still apply.

<a id="adr-034"></a>

## ADR-034 — iOS product boundary

**Status** ACCEPTED by the project owner on 2026-12-27 at checkpoint 178. Supersedes ADR-011.

**Decision** byStore delivers the iOS app for iPhone and iPad, its embedded widget extension and its
separately qualified backup helper. Preserve the iOS 15 floor and the three test-only targets. The owner
withdrew tvOS and Top Shelf from product, feature, build and qualification scope. Retire FEAT-168, FEAT-169,
WF-40 and Q02 and reserve the [four former positions](roadmap/task-index.md#reserved-positions).
The pinned SideStore source, upstream availability declarations and historical evidence remain traceable.
Platform recognition in untrusted archives and negative compatibility tests continues to guard iOS admission.

**Consequences** M08, M10 and M12 retain the existing iOS acquisition, pairing and backup authorities.
M16 remains a projection consumer. No listener or additional route is authorized. Apply G01, G12, G14
and ADR-025 to the retained products and preserve device, rights and release gates. This scope decision
grants no distribution rights or publication authority.
