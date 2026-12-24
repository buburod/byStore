# byStore structure and development standards

Phase 2 • 2026-11-06 • **mandatory contract for future implementation**. The tree below is the accepted destination;
no
source folders, targets, packages or tests were created by this documentation task.

## Purpose and authority

[ARCHITECTURE.md](ARCHITECTURE.md) owns features/settings, modules/contracts, workflow behavior, persistence and
validation gates. [DECISIONS.md](DECISIONS.md) owns accepted choices and scoped dependency integration/redistribution
qualifications. [ROADMAP.md](ROADMAP.md) owns
task planning and status. This document owns code organization and enforceable implementation rules. **MUST / MUST NOT**
are mandatory; **SHOULD** is a recommendation with a recorded reason when another approach is better. User-authorized
scope takes precedence over default workflow preferences; a local exception cannot silently remove a parity requirement
or declare an untested native path safe.

The independent application must support the complete inventory, including currently disabled, external, experimental
and legacy features. A module adapter is a boundary, not proof that audited defects are resolved. No code is complete on
compilation alone. Do not convert the older dependency audits' minimal-release recommendations into byStore omissions.

## Architectural principles

1. **One business owner per state.** UI displays immutable snapshots and sends commands. The responsible workflow owns
   transitions; repository adapters own serialization, not policy. Separate expected selected device, Apple
   account/team, signer, profile, source release and app original/effective IDs.
2. **Explicit dependencies.** Construction happens in the application composition root. Pass narrow
   capability/repository/clock/configuration/decision ports to consumers; do not discover services by global lookup.
3. **Native reuse with validated boundaries.** Reuse specialized protocol/crypto/signing code where compatible, with
   source/pin/license review, baseline fixtures, repaired unsafe behavior and independent validation. Avoid speculative
   rewrites.
4. **Durable effects, bounded work.** A job freezes identity/config, records mutation intent and observations, and
   distinguishes confirmed, partial and unknown outcomes. Structured concurrency owns Swift tasks; a bounded executor
   owns blocking native work.
5. **No duplicated engines.** Install and profile-only refresh are different plans over shared contracts.
   Widget/background/shortcut triggers call the same job service. Backup helper and JIT have specific contracts, not
   parallel copies of account/install logic.
6. **Small physical package count.** M01–M18 are responsibility modules; do not create a package per noun or per type.
   Split packages for measurable ownership/link/test/target constraints. Dependencies flow through domain contracts.

## Concrete project structure

This is the intended source layout relative to the repository root when implementation is later authorized.
Specific names can change only with consistent ownership updates; this phase creates none of it.

```text
byStore/
├── Apps/
│   ├── ByStore/
│   │   ├── App/                         # M01 lifecycle and construction only
│   │   │   ├── ByStoreApp.swift
│   │   │   ├── ApplicationDelegate.swift
│   │   │   ├── AppComposition.swift
│   │   │   ├── SceneRouter.swift
│   │   │   └── LaunchCoordinator.swift
│   │   ├── Features/
│   │   │   ├── Onboarding/              # pages + readiness presentation, M01/M10
│   │   │   ├── Account/                 # login/2FA/team/retention/import decisions
│   │   │   ├── Browse/                  # search/categories/featured/source details
│   │   │   ├── Sources/                 # add/remove/refresh/trust and news
│   │   │   ├── InstalledApps/           # install/update/refresh/activation/progress
│   │   │   ├── AppCustomization/        # plist/entitlement/icon/AppID/profile editors
│   │   │   ├── PortalTools/             # cert/device/AppID/group/profile administrative UI
│   │   │   ├── Backups/                 # app data vs account transfer distinctly presented
│   │   │   ├── DeveloperTools/          # JIT, DDI, SideJIT diagnostics
│   │   │   ├── Settings/                # typed settings screens, no effect policy in views
│   │   │   └── Diagnostics/             # health, logs, resource browser, scoped maintenance
│   │   ├── UIComponents/               # cohesive controls/layout/accessibility; no portal code
│   │   ├── PlatformUI/                 # UIKit file/share/QuickLook/editor/lifecycle bridges
│   │   ├── Intents/                    # InstallIPA, RefreshAll, legacy compatibility, routing
│   │   ├── Resources/                  # icons, localization, licenses, approved helper artifact
│   │   └── Configuration/              # target plist/entitlements, product identifiers
│   └── ByStoreBackupHelper/
│       ├── BackupHelperApp.swift        # minimal entry/UI with explicit transfer contract
│       ├── HelperRequestRouter.swift    # validated operation-bound command/callback
│       ├── ContainerCopyEngine.swift    # M12 file copy/report/promotion implementation
│       └── Resources/                  # helper plist, entitlements, local strings/icons
├── ByStore.xcodeproj/                    # app/helper/widget + executable test targets/plans
├── Configuration/
│   ├── Base.xcconfig                   # product IDs, deployment/toolchain, audited endpoint refs
│   ├── Targets/                        # coordinated app/widget/helper identity/grants
│   └── Variants/                       # Debug/Release/alpha/beta/nightly selection policy
├── Dependencies/                       # only approved pinned sources/binary artifacts/notices
├── docs/                               # exactly the four planning docs + unchanged references
├── Extensions/
│   └── ByStoreWidgets/
│       ├── ByStoreWidgetBundle.swift
│       ├── Widgets/                    # AppDetail, ActiveApps, lock icon/text kinds
│       ├── Providers/                  # timeline and stale-state policy
│       ├── Intents/                    # app selection, ID/pagination, app-routed refresh
│       └── Resources/                  # widget plist/entitlements/icons
├── Packages/
│   ├── ByStoreDomain/
│   │   ├── Sources/
│   │   │   ├── Accounts/               # session/challenge/provider ports
│   │   │   ├── Apps/                   # installed snapshots, commands, updates/renewal plans
│   │   │   ├── Artifacts/              # manifests, policies, stage/artifact lifetime contracts
│   │   │   ├── Backups/                # helper identity/copy/result/backup schema
│   │   │   ├── Catalog/                # feed/version/track/news/permission value models
│   │   │   ├── DeveloperTools/         # JIT/DDI prerequisites and observed result contracts
│   │   │   ├── Device/                 # pairing/route/capability/service-lease contracts
│   │   │   ├── Identity/               # typed account/team/device/app/source/generation IDs
│   │   │   ├── Operations/             # reducer, evidence, decision and observation contracts
│   │   │   ├── Provisioning/           # key/profile/bundle plan, entitlement authorization
│   │   │   ├── Repositories/           # shared protected values and storage capabilities
│   │   │   └── Settings/               # typed key schema, defaults and change plans
│   │   ├── Tests/                      # pure domain/state/policy tests and synthetic fixtures
│   │   └── Package.swift
│   ├── ByStoreInfrastructure/
│   │   ├── Sources/
│   │   │   ├── AnisetteAdapters/       # remote + reviewed local provider, separate state
│   │   │   ├── AppleServices/          # M03 auth/GSA adapter + M05 Portal adapter; separate ports
│   │   │   ├── Archives/               # ZIPFoundation + bounded no-follow filesystem writer
│   │   │   ├── BackupBridge/           # scoped manager-to-helper launcher; private ObjC only if qualified
│   │   │   ├── Downloads/              # URLSession, secure redirect/response/temp ownership
│   │   │   ├── DeviceBackends/
│   │   │   │   ├── MinimuxerAdapter.swift
│   │   │   │   ├── IDeviceBackend.swift
│   │   │   │   ├── NativeHandleOwners.swift
│   │   │   │   └── NativeBlockingExecutor.swift
│   │   │   ├── Diagnostics/            # bounded redacted sinks/export plumbing
│   │   │   ├── Discovery/              # route/network/Bonjour observations and port discovery
│   │   │   ├── ExternalRoutes/         # LocalDevVPN activation/return, optional WG adapter
│   │   │   ├── Files/                  # protected roots, leases, promotion and cleanup
│   │   │   ├── Persistence/
│   │   │   │   ├── Model/              # independent Core Data model/versioning
│   │   │   │   ├── Repositories/       # DTO mapping, qualified queries/transactions
│   │   │   │   ├── Migrations/         # only byStore schema fixtures/policies
│   │   │   │   └── OperationJournalStore.swift
│   │   │   ├── Security/               # Keychain vault, protection/encrypted transfers/redaction
│   │   │   ├── Signing/                # SideSign/CodeSignKit adapter, verifier/key boundary
│   │   │   └── SystemServices/         # notifications/budgets/audio/location/Shortcuts/clock
│   │   ├── Tests/                      # adapter fixtures/native harness contracts
│   │   └── Package.swift
│   ├── ByStoreWidgetShared/
│   │   ├── Package.swift
│   │   ├── Tests/                      # previous/current snapshot compatibility
│   │   └── Sources/                    # Widgets and HelperTransfer DTO namespaces/codecs; no DB/native/vault imports
│   └── ByStoreWorkflows/
│       ├── Package.swift
│       ├── Sources/
│       │   ├── Accounts/               # M03 sign-in/session/team/switch/logout
│       │   ├── Anisette/               # M04 mode/trust/state coordination
│       │   ├── Apps/
│       │   │   ├── AppOperationService.swift
│       │   │   ├── InstallCoordinator.swift
│       │   │   ├── InstalledAppReconciler.swift
│       │   │   ├── ProfileRefreshCoordinator.swift
│       │   │   └── SelfUpdateCoordinator.swift
│       │   ├── Artifacts/              # M08 acquire/inspect/customize/sign/package orchestration
│       │   ├── Background/             # M14 budget/trigger/eligible/cellular orchestration
│       │   ├── Backups/                # M12 helper replacement and recovery workflow
│       │   ├── Catalog/                # M09 source/update/search/news policy
│       │   ├── Configuration/          # M02 schema change effects
│       │   ├── Device/                 # M10 selected device lifecycle/readiness state owner
│       │   ├── DeveloperTools/         # M13 JIT/DDI/server coordination
│       │   ├── Diagnostics/            # M18 redacted health/maintenance use cases
│       │   ├── Identities/             # M06 usable signer/import/export/revocation policy
│       │   ├── Notifications/          # M15 committed-event scheduling/dedup policy
│       │   ├── PersistenceRecovery/    # CON-M17 coordination through Domain ports
│       │   ├── Provisioning/           # M07 exact profile/entitlement/identifier plans
│       │   └── WidgetProjection/       # M16 read-only shared status projection
│       └── Tests/                      # fakes, cancellation/fault/reconciliation tests
├── scripts/                            # reviewed build/package/check tooling, no secret fixtures
└── Tests/
    ├── Integration/                    # real adapter + local synthetic service tests
    ├── DeviceAcceptance/               # opt-in ByStoreDeviceAcceptanceTests target
    ├── Fixtures/
    │   ├── Archives/                   # small legal hostile-path/ZIP fixtures
    │   ├── Backups/                    # synthetic container trees and helper manifests
    │   ├── Catalogs/                   # schema/track/permission/news compatibility
    │   ├── Migrations/                 # independent byStore store/DTO revisions
    │   ├── PairingProtocols/           # synthetic/masked field shapes and protocol peers
    │   └── Signing/                    # synthetic keys, profile/binary vectors; never real identity
    ├── UI/                             # onboarding/settings/progress/editor/intent presentation
    └── TestPlans/                      # ByStoreLocal and separate ByStoreDeviceAcceptance plans
```

A second native backend, tvOS app/Top Shelf target, packet tunnel or new package is not pre-created. Add one only when
its accepted platform/capability contract requires it and integration/qualification costs are explicit. This does not
remove
alternate-backend/tvOS/optional transport requirements from the inventory. Existing `ref/` remains immutable reference
material; it is never an application source target or automatically modified/patched during feature work.


## Application interface parity and deferred redesign

This is the binding implementation policy for application UI work during the current roadmap. The pinned SideStore
reference at `ref/SideStore` revision `cd260851ae99bf1fc946b123db24e89c8cd21dc6` is the initial visual, structural and
functional reference. byStore uses its own official branding and approved palette, and independently implements the
maximum applicable SideStore parity within accepted byStore architecture, security and licensing constraints. This
policy does not authorize copying SideStore source, artwork, binaries or restricted resources. Accepted byStore
requirements take precedence when they differ from the reference.

Before implementing a page or navigation flow, inspect the corresponding pinned SideStore behavior: layout, navigation,
content organization, visible controls, interactions, loading/empty/error/success states and accessibility behavior.
Identify accepted byStore-specific differences, implement the equivalent presentation within byStore's boundaries, and
document material differences with their authoritative basis. Do not invent a replacement layout when a corresponding
reference exists. Ask the product owner when a material visual decision is unresolved by the reference and accepted
requirements.

The product owner's custom byStore redesign is deferred until the current roadmap is complete, the application is
functionally integrated, required workflows have been tested, material functional/integration defects are resolved, and
the product owner gives explicit authorization. Until then, do not implement or anticipate alternate navigation,
Settings simplification, alternative application discovery, catalog aggregation, or other custom interface changes.
Do not create roadmap tasks for these deferred ideas. This policy does not alter priorities, dependencies, module
ownership, licensing or security requirements.

## Directory responsibilities and dependency direction

| Unit           | Allowed knowledge                                                                   | Forbidden coupling / reason                                                                                     |
|----------------|-------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------|
| Domain         | Foundation value types, typed contracts, deterministic policy; minimal availability | SwiftUI/UIKit/Core Data/Keychain/native imports, singleton managers, server DTOs leaking into UI                |
| Workflows      | Domain ports/models and explicit injected policies; M-module edges in Architecture  | Concrete infrastructure types, AppShell views, cross-feature view models, hidden network/file calls             |
| Infrastructure | Domain contracts, selected pinned specialized libraries, system/native adapters     | UI navigation, direct presentation or policy that chooses a team/provider/target without workflow authorization |
| App target     | Composition, workflow interfaces, infrastructure construction and UI                | Native pointer/managed object exposure to views; second install/refresh engine in intents                       |
| Widget shared  | Minimal Codable/Sendable projection schemas and pure formatting                     | Primary DB model, account/device/signing secrets, any native engine                                             |
| Widget target  | WidgetKit/AppIntents + shared projection + explicit app action envelope             | Direct install/refresh/Apple authentication/device mutation or raw private storage                              |
| Backup helper  | Scoped backup schema, container-copy engine, approved platform launch bridge        | Main app account/session database or unrestricted general-purpose file service                                  |
| Tests          | Unit-specific contracts plus fakes; integration tests may compose adapters          | Real credentials/keys/pairing records in fixtures; unlabelled network/hardware assumptions                      |

Review imports, package products, link maps, embedded files, resources, test support and actual call direction.
Only M04's admitted local Infrastructure composition may include the 131 bridge and 249 loader. Keep the
remote client, helper and widget free of local engines and ADI. Use the approved synthetic pair outside all
shipped targets. Do not copy external VPN apps or put byServer in the iOS dependency graph.
 No M11→M12 edge: backup
coordinator calls explicit app-operation ports, and M11 does not call back into Backups. No M05→M03 edge: Portal accepts
session context. Notification/widget projections receive committed events via composition, so AppManagement does not
import those implementations. A protocol that exists only to hide a cycle is not a valid fix; move
ownership/coordination to the correct boundary.

## File organization and naming

**MUST:** one cohesive responsibility per file/type. Related tiny value types may share a file when consumed together
and tested as one concept. A `ProfileRefreshCoordinator.swift` can include its local step enum; a new
`EverythingManager.swift` cannot contain auth, device, archive, database and UI responsibilities. Split when
responsibilities, dependency sets, abstraction levels, repeated conditional branches, independent state owners or
isolated tests diverge. No arbitrary line-count cap substitutes for this analysis.

Names describe purpose (`SigningIdentityStore`, `PairingRecordImporter`, `InstallObservation`,
`ProfileRefreshCoordinator`), not copied `ALT` names unless constrained inside a compatibility adapter. Use suffixes
`View`, `ViewModel`/`Model` for presentation state, `Coordinator` for multi-owner sequencing, `Repository` for domain
persistence contracts, `Adapter`/`Client` for external boundary, `Policy` for deterministic decisions. Avoid vague
`Helper`, `Common`, `Utils` or generic base classes without a demonstrated stable shared invariant.

Place a protocol near its consumer in Domain; implement it under Infrastructure or Workflows according to ownership. A
protocol is warranted for a substitutable external/storage/clock/decision seam or cross-module contract, not every
concrete type. Put type-owned behavior with the type; extensions with a separate, cohesive capability may live in
`Type+Capability.swift`. Do not scatter essential invariants across dozens of extension files or add global extensions
on unrelated foreign types merely to shorten call sites.

Shared utilities require at least two real consumers and a domain-independent responsibility. Keep specific App Group
mapping, entitlement rewriting, cert matching or archive path policy with its owner; no shared catch-all dumping ground.
Code comments explain non-obvious protocol/ownership/compatibility reasons and cite pinned source/audit/ADR when useful;
do not add meaningless test reminders or copy broad stale comments from reference code.

## Domain models and interfaces

Use the canonical shared declarations in
[Architecture's module contracts](ARCHITECTURE.md#shared-contract-vocabulary). `DecisionPort` uses the existing
attempt-bound Domain values. Translate SwiftUI lifecycle state in the app. Observation ports expose the committed
envelope over the existing reducer events and snapshots. The owner applies recovery through the reducer, and M17
commits and replays its results. Preserve the reducer's types at the boundary.

Declare the protected input/reference/export contracts in Domain independently of the owner-approved mutation
batches. Keep backing bytes, raw paths and native handles with their authorized adapter, with owner/scope,
generation, deadline, one-use claim and drain checks before access or cleanup. Wire DTOs are separate from Domain
DTOs. Map them at app composition or ingress. Widget/helper products have no Domain or vault dependency.

Domain types **MUST** be immutable Sendable values wherever possible. Wrap IDs so AccountID, TeamMembershipID, DeviceID,
CertificateFingerprint, OriginalBundleID, EffectiveBundleID and OperationID cannot be interchanged. Use typed enums for
state/outcome and separate `confirmed`, `partial`, `unknown`, `unavailable` and `cancelled` from Bool. Represent
missing/unsupported evidence explicitly. Do not normalize an absent hash, token, key or profile to empty Data/String and
call it valid.

Contracts state inputs/outputs, validation, owner/lifetime, error semantics, cancellation and concurrency. Server
JSON/plist/native/Core Data objects are mapped at the adapter boundary; never pass NSManagedObject, unsafe pointer, raw
auth dictionaries or mutable framework configuration across modules. Preserve original external codes in sanitized
errors without exposing raw payloads. Keep original and effective bundle graph and authorization metadata separate from
display name and source ID.

## Services, dependency injection and UI separation

**MUST:** constructor-inject capability/repository/config/clock/decision/logging ports. The app composition root
constructs concrete adapters exactly once per intended scope and injects them into workflows; factory closures may
construct per-job isolated stages/native clients. No new uncontrolled `.shared`, global mutable selection caches,
service locator, arbitrary environment lookup or default singleton argument. System singletons can exist only inside a
system adapter with documented scope and injectable test seam.

Views **MUST NOT** perform signing, portal requests, network/file persistence, retry policy, profile matching, device
initialization or raw Keychain access. A presentation model sends a typed command, observes state/progress and presents
explicit user-decision requests. It may format values and validate basic editing syntax; authoritative validation occurs
in the owning domain/service too. UIKit bridges adapt platform UI only. Deep links/AppIntents/files enter the same
validation/command service and must not bypass consent merely because no view is open.

No `Task.detached` created in a view as unowned business work. A disappearing view cancels observation; a persisted
operation retains ownership until terminal/reconciled state. Navigation and UI effects stay on MainActor, separate from
background/device job lifetime.

## State and Swift concurrency

Mandatory rules:

- **C01:** Each mutable subsystem has one owner actor/serial queue or a documented lock invariant. Declare the isolation
  of caches, config, native handles, sessions and progress. Avoid `@unchecked Sendable`; each exception identifies the
  synchronization proof and stress tests in DECISIONS.md.
- **C02:** Use structured task groups/child tasks with bounded fan-out. A JobSupervisor retains long-lived tasks,
  operation IDs and shutdown responsibility. No fire-and-forget mutation, unmanaged infinite loop or unbounded
  per-app/native task creation.
- **C03:** MainActor owns UI state only. Expensive archive/signing/SRP/native calls run on a bounded blocking executor
  when synchronous. `async` or actor isolation does not itself move blocking work off a cooperative thread.
- **C04:** Actor reentrancy is explicit. A generation/lease is checked after awaits before publishing or mutating.
  Awaiting a native call does not authorize another call on the same raw handle.
- **C05:** Cooperative cancellation stops new work, cancels supported I/O and awaits dependents before cleanup. If a
  native API lacks safe cancellation, retain its owner until return and report Cancelling with cancellation request;
  qualification must bound
  that call. Never free active memory as cancellation.
- **C06:** Use one serialized M10 native lane per target device, DB-backed conflict locks per (DeviceID,effective main
  bundle ID), and one exclusive stage per artifact job. Read-only concurrency is
  allowed only for independently owned handles and measured/validated protocol support. Do not copy SideStore's parallel
  app task group and assume shared native state is safe.
- **C07:** Every checked continuation resumes once on success, error and cancellation; callback lifetime/context
  retention is explicit. Nil operation, timeout, view dismissal and duplicate callback paths must terminate predictably.
  End OS background assertions/callbacks exactly once.
- **C08:** Sendable DTOs/events cross boundaries; no mutable dictionaries of `Any`, NSManagedObject,
  `UnsafeMutableRawPointer` or NSError userInfo as a shared concurrency contract. Limit `@preconcurrency` imports to
  justified compatibility adapters.

Configuration is frozen per job. Account/team/backend/protocol/target/provider changes use validated ChangePlan →
drain → apply → restart → re-probe. Source version changes cannot alter an already selected artifact. In-memory
readiness evidence expires when route/session/device generation changes.

## Errors and recovery

All fallible boundary methods **MUST** throw or return typed explicit outcomes. No untrusted force unwrap/cast/
`fatalError`, no `try?`/`catch {}` that turns required work into success, no print-and-continue after
checksum/key/profile/peer validation failure. A `try?` is acceptable only for explicitly optional best-effort work with
a documented fallback and observable nonfatal result (for example removing an already absent owned temp file); it must
not suppress an unknown mutation or required vault write.

Errors retain domain, phase, stable code, operation ID, retry category, effect certainty and allowed next action.
Sanitize before persistence/UI/logging. User cancellation is not network failure. Source hash absence is not a verified
hash. Unsupported API/OS/backend returns unavailable with feature/compatibility reason. No automatic destructive
reset/revocation, certificate replacement, backend/provider downgrade or profile-refresh-to-reinstall conversion in a
generic catch block.

Retry only safe reads/known pre-mutation transient calls with a bounded policy. Portal changes can already have
succeeded; reconcile existing resources. After submitted install/profile mutation, unknown acknowledgement requires
device readback/reconciliation and possibly user action. Save failure after device success is a recovery state, never a
fully committed success. Cleanup errors are retained separately from the primary error without erasing it.

## Persistence boundaries and security

The accepted store/vault/files/group architecture and P01–P20 lifecycle table are authoritative
in [Architecture](ARCHITECTURE.md#persistence-architecture), under ACCEPTED ADR-012/021 and ENT identities. ADR-025 is
accepted policy; DG-001–010 gate only affected component integration/distribution uses. **MUST:** repositories qualify
every query/write by the relevant installation/account/team/device identity. Database objects stay on context queues
inside adapters. Writes return observable errors; file+vault+DB changes use explicit journal/compensation because no
distributed transaction exists.

Use atomic private-file promotion and versioned manifests; keep original artifacts and last-good backup until confirmed
replacement. Cache eviction honors leases/references/active jobs. Migration preserves old store until successful commit;
do not auto-recreate on read/migration error. Export SQLite only through a consistent store snapshot including WAL
handling. Do not copy historic SideStore schema/mappings by habit.

For the ADR-027 production sequence, enforce [CON-M17 resource recovery](ARCHITECTURE.md#con-m17-resource-recovery) and
[ADR-027](DECISIONS.md#adr-027). Register owner bindings and holds in the same private writer transactions as their
source state. Compose owner inventories and the recovery coordinator in M01. Keep the coordinator in Workflows and
the writer lane, private recovery codecs, reservations, Vault/File readback and deletion in Infrastructure.
Require the actual owner and current installation, inventory and journal revisions for every cleanup. The same
reservation must gate new reference, lease and mutation admissions to its target. Restore unfinished reservations
before admitting work after launch. Inventory reports, cursor acknowledgements and ordinary scoped commands alone
confer no recovery delete authority. Keep proof bytes, live leases, protected paths and raw metadata out of logs,
ordinary DTO persistence and widget/helper targets.

[ADR-028](DECISIONS.md#adr-028) uses that private writer for configuration and account/device generation ordering.
The configuration checkpoint and scoped CAS must be verified in the save transaction. Keep the full setting scope
when looking up saved revisions or commit evidence. Production transition state is durable, and incompatible
writers must be excluded before activation. M01 restores and registers exact owner evidence before enabling writes.

For [ADR-033](DECISIONS.md#adr-033), M12 coordinates the protected pending transfer. M03 owns current Apple
identity proof and live session admission, M04 and M06 own their exact associations, and M17 restores holds and
executes the publication CAS. The pending journal is private M17 state. Keep credentials, challenge answers and
live leases out of its records and keep the original attempt available for readback after interruption. Only a
confirmed publication permits bootstrap suppression.
An injected fixture coordinator may verify the local contract and cannot qualify production generation admission.

Security rules are mandatory:

- No passwords/tokens/2FA/PIN/private keys/P12/pairing/ADI blobs/raw GSA/provider messages in logs, crash attachments,
  widget data, defaults or ordinary export. Redact before formatting and before every sink/native callback. Stable
  identifiers and URL query credentials are sensitive too.
- Private keys and pairing data stay in protected vault/file roots with explicit accessibility/synchronization/backup
  policy. No target-app P12 embedding or serial-as-secret convention. A Keychain label or export password parameter is
  not encryption evidence.
- Validate profile issuer/trust policy, device/team/app/cert/expiry and exact entitlement/bundle mapping. No
  first-profile fallback, silent cert mismatch or string-subject trust heuristic as authorization.
- All file/network input is untrusted. Bound bytes, entries, work, paths, nested structures and parser allocations.
  Root-relative no-follow extraction/copy plus exclusive stages; reject collisions and unsupported shapes deliberately.
  These limits cannot be disabled by compatibility verification preferences.
- Provider/server choice is explicit; require appropriate authenticated transport/operator policy. No silent
  cross-operator failover that violates user trust scope. Native library/provider downloads require authenticated
  metadata/digest and provenance/rights before execution.
- App Groups grant container access to all entitled members. Keep widget projection minimal; use the separate helper
  transfer group. Encryption/authorization must be explicit if a shared group cannot provide needed isolation.
- External URL callbacks require expected scheme/operation/one-use nonce and validated data. File extensions, URL-open
  completion, TCP reachability, serial number and cached UDID never prove authority.

## Logging, configuration and diagnostics

One structured log/event contract uses stable event codes and allowlisted fields. Each adapter includes
phase/duration/error code and redacted correlation ID as appropriate. Never dump UserDefaults, response bodies, raw
NSError userInfo or native buffers wholesale. Support exports describe truncation/omission and are temporary protected
artifacts with explicit user-selected destination/lifetime. Debug mode and a hidden gesture do not authorize secret
export. Retention is bounded and cleanup cannot erase an unresolved recovery journal.

Config belongs to typed schemas (SET entries), product/target config or versioned adapter protocol constants, not
scattered string literals. Public Apple protocol strings are not byStore branding. Separate build identity, user
preference, secret, network endpoint and observed runtime state. Defaults/allowed values/change effects must match the
registry; preserve legacy typo keys during explicit migration. Imports decode and validate a candidate without modifying
active config/account until success. Unknown fields/version changes have explicit compatibility behavior.

## Native FFI and dependency management

Every native adapter **MUST** document constructor/free/error allocator pairs, owned/borrowed/consumed handles, callback
context lifetime/thread, null+length/encoding checks, synchronization, timeout/cancel support and teardown order in
code/API comments and the existing decision/evidence records. Match the exact artifact header/ABI; release bytes,
architecture slices and flags must be verified. No unmanaged pointers outside adapter scope, no long-lived borrowed
Swift buffer, no C++ exception escape, no double-free after native ownership transfer, no void-pointer cast used to
bypass type/lifetime checks.

Pin packages/artifacts/lockfiles and record source revisions, artifact SHA-256, license/grant/notices and build
provenance. Branch constraints without a retained exact resolution are insufficient reproducibility. A Swift wrapper
does not make native code memory-safe or solve copyleft. A runtime backend choice does not remove static package edges.
Do not add both backends, another ZIP/crypto framework, a service locator, a UI kit or a reactive library without a
demonstrated capability gap, ADR impact and acceptance cost. Preserve existing reference/dependency pins unless a task
explicitly authorizes an update.

## Reuse and refactoring policy

Classify every imported unit in its task and decision evidence:

| Strategy              | Required treatment                                                                                                                                              |
|-----------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Direct reuse          | Exact pinned component/API; preserve attribution, baseline fixtures, ownership and independent acceptance; this is a candidate, never an automatic safety pass. |
| Adapted reuse         | Keep specialized implementation, change orchestration/input validation/state/error/lifetime boundaries; identify every changed behavior and defect gate.        |
| Reimplementation      | Recreate product workflow/UI/state model using observed behavior; justify replacing a specialized engine and prove equivalence before removing old capability.  |
| External dependency   | Preserve explicit external app/service setup/return/trust/availability contract, e.g. LocalDevVPN or SideJITServer.                                             |
| Compatibility wrapper | Normalize a legacy/native interface behind typed contract without pretending underlying defects are repaired.                                                   |
| Behavioral reference  | Use source to specify user-visible capability/schema/recovery without copying its architecture or code.                                                         |

Mandatory sequence: locate original source and dependencies → understand behavior/limitations and license → read the
accepted byStore contract (change it only through change control) → establish trustworthy baseline fixtures →
reuse/adapt the smallest cohesive unit → validate
equivalence and negative cases → refactor only with a documented reason → rerun affected regressions. Known unsafe
output is not a golden acceptance fixture; preserve it as a negative regression and use an independent oracle for
repaired behavior. No clone-and-delete/rename foundation, no blind broad refactor, no speculative generic operation
framework, no rewriting SRP/signing/device protocols merely for stylistic consistency.

## Testing standards and quality gates

Use the app-hosted `ByStoreIntegrationTests` target and the existing `ByStoreLocal` plan for app integration and
fixture-driven presentation tests. SwiftPM unit tests remain in their packages. Give new Xcode-managed source and
test files explicit target membership in `project.pbxproj`. Record the membership edit in the task's expected paths
and require the target producer before compiling any test. Keep fixture checks independently runnable.

BST-APP-0014 supplies the separate app-hosted `ByStoreDeviceAcceptanceTests` XCTest target, shared
`ByStoreDeviceAcceptance` scheme and same-named test plan. Device files belong only to that test bundle.
The [device validation contract](roadmap/execution-contract-and-validation.md#physical-device-validation) defines
compile and execution commands, isolated configuration, authorization, result capture and gate ownership. Use
Swift 6 complete concurrency and the iOS 15 floor. An unavailable authorized cell is BLOCKED. Local and unsigned
SDK builds record their own evidence, and every required platform behavior needs its own observed receipt.

Use XCTest for iOS integration/UI and suitable package tests; Swift Testing may be used for pure/package tests if the
selected toolchain/deployment execution matrix supports it. Do not add a test framework dependency without need. Tests
verify a real contract/failure boundary, not a duplicate implementation or arbitrary file length. Use injected clocks,
fake providers/portal/device repositories and deterministic operation IDs; native protocol tests require controlled
peers and resource instrumentation. All identities/archives/backups in fixtures are synthetic or legally distributable
and have provenance; never commit real pairing/cert/private key/ADI/password/token/UDID.

The T01–T16/G01–G14 matrices in Architecture allocate required coverage. Unit tests are not device proof; simulator
no-op device branches cannot satisfy native acceptance. Execute only authorized/available checks and record exact
commands, configuration, outcome and limits. No build/test execution is authorized in Phase 1.5; later implementation
tasks must run their appropriate required checks.

| Gate            | Mandatory evidence before corresponding completion claim                                                                                               |
|-----------------|--------------------------------------------------------------------------------------------------------------------------------------------------------|
| Source review   | FEAT/SET/WF/EV/audit/ADR mapping, exact pinned path/symbol, known defects and scope; unsupported behavior identified.                                  |
| Implementation  | Requested module/files only, explicit dependencies/state, errors/cancellation/security and preserved parity; inspect diff for unrelated changes.       |
| Compilation     | Correct targets/config/toolchain/platforms and entitlements; no unexplained warnings/new availability failures. Build success is labeled compile-only. |
| Automated tests | Appropriate meaningful unit/state/adapter/negative fixtures with observed command results; skipped/unavailable tests listed separately.                |
| Integration     | Real selected adapters with controlled services/files/native ABI; exact artifacts and negative paths, no real credentials in logs.                     |
| Physical device | Named hardware/OS/build/team/protocol/backend/route and real user-visible effect, especially install/profile-only refresh/self-update/backup/JIT.      |
| Regression      | Affected cross-module flows, schema/setting migrations and compatibility branches rechecked; no unsupported blanket retest claims.                     |
| Documentation   | Architecture/Structure/Decisions/Roadmap references/status match implementation and evidence; local links/anchors and feature/setting coverage pass.   |

## Code review checklist

A reviewer must be able to answer yes or identify a blocking documented exception:

- Does the diff implement the requested FEAT/SET/WF scope with exact original/audit references and current ADR status?
- Does each type/file have one cohesive responsibility, with domain/UI/native/persistence separation and no new
  hidden/global dependencies?
- Are account/team/device/key/profile/source identities qualified and frozen per job; does configuration change
  drain/revalidate affected services?
- Are cancellation/timeout/error/partial-effect/unknown-outcome and cleanup paths explicit, including callbacks and
  process interruption?
- Are untrusted inputs bounded/confined and every signing/profile/peer/key assumption validated independently where
  required?
- Are native handles/allocators/threads/lifetimes safe and isolated; are logging/export/group/temporary-file boundaries
  protected?
- Do required tests/checks support exactly the stated completion level, with device/Apple/provider gates still visible
  when unexecuted?
- Are relevant roadmap/ADR/registry references updated without unrelated refactoring, version drift, extra documentation
  or changes to immutable references?

## Definition of Done

Implementation status IMPLEMENTED means the scoped code/configuration is delivered; local checks and every other
applicable gate are tracked independently as validation evidence.
“Functionally qualified” additionally requires applicable integration/device/security/provenance gates with recorded
evidence. If those are unavailable, report **implemented; validation pending**, keep the task's validation status open
and preserve blocking dependencies. Never mark full parity complete because all files compile, mocks pass or a wrapper
exists.

Done requires correct feature/setting behavior, explicit error/recovery/cancellation/security ownership, compatible
state/schema/config migration, reviewed reuse/license obligations, appropriate executed tests, relevant regression
evidence, documentation consistency and preserved unrelated worktree changes. A failed or unexecuted required acceptance
criterion prevents DONE; a partial success is recorded as partial, not erased. No silent feature reduction or
prerequisite bypass to make a checkbox pass.

## Mandatory Codex workflow

Every future implementation task MUST:

1. Read Architecture, Structure, the relevant Roadmap task/dependency/acceptance section, current Decisions and
   applicable repository instructions. Use the populated Phase 2 task IDs and current dependencies; planning itself does
   not authorize implementation.
2. Inspect current git state before edits; preserve unrelated/pre-existing work. Verify relevant reference pins and read
   applicable audits plus exact original source bodies, not just a previous assistant summary.
3. State requested scope, FEAT/SET/WF IDs, owning contracts/files, relevant decision status, reuse classification, known
   gates and validation appropriate to the change. Resolve required pending choices before dependent work; continue
   independent authorized work where possible.
4. Implement only authorized scope; respect architecture, no unrelated refactor/version/update/operational action.
   Preserve attribution and specialized code unless replacement is justified and validated.
5. Add/update meaningful tests for changed contracts/failure boundaries and execute the required available
   compile/automated/integration checks. Physical-device/Apple/provider/native operations require the applicable
   authorization/environment; do not substitute mock success.
6. Review the final diff for security, state/effect ownership, concurrency/FFI, migration and scope. Update existing
   architectural decisions when material, not separate unsolicited reports.
7. Update relevant roadmap status/validation dimensions with exact evidence and unmet gates. Passing local checks cannot
   close an unexecuted device requirement. Record skipped tests and reasons distinctly from failures/passes.
8. Report concrete behavior changed, files, validation performed and material limits/risks. Do not claim
   deployment/device qualification unless observed. Create no extra documentation without authorization and no
   commit/push/deployment unless requested.

When a new user instruction explicitly authorizes a scope or exception, apply that instruction; do not repeatedly ask
for already granted permission. If a truly required decision/approval is missing, prepare a concrete reviewable result
first, explain the exact constraint, and ask only for what blocks dependent work. Do not stop routine reversible
documentation/review work for speculative approvals.

## Prohibited patterns

| Rule | Prohibition / enforceable review criterion                                                                                               |
|------|------------------------------------------------------------------------------------------------------------------------------------------|
| S01  | Monolithic files/types spanning unrelated account/device/signing/UI/store responsibilities; split by ownership/testability/dependencies. |
| S02  | Unrelated responsibilities in a type or catch-all “Manager/Utils” without cohesive contract.                                             |
| S03  | Business/security/persistence/network/native logic embedded in views or platform UI bridges.                                             |
| S04  | Uncontrolled global mutable state, selected identity caches or new singleton/service locator access in domain/workflows.                 |
| S05  | Hidden dependencies via default singleton arguments, environment lookup or callbacks reaching arbitrary globals.                         |
| S06  | Duplicated install/auth/signing engines for widget/background/foreground or unnecessary parallel ZIP/crypto implementations.             |
| S07  | Scattered hardcoded endpoints/product/group IDs, untracked mutable dependency branches or protocol constants renamed as branding.        |
| S08  | Deprecated/private APIs without exact reason, affected platform contract, alternative considered and validation/exception record.        |
| S09  | Force unwrap/cast/trap of untrusted archive/network/plist/native/Keychain data; missing input cannot become empty success.               |
| S10  | Silent error suppression, checksum mismatch continuation, failed vault writes or unknown device mutation reported complete.              |
| S11  | Credential/token/PIN/key/pairing/ADI/raw payload logging or unsafe generic diagnostic/default dumps.                                     |
| S12  | Unmanaged pointer lifetime, mismatched allocator/free, native callbacks outliving retained context or memory freed while executing.      |
| S13  | Unbounded tasks/threads/retries/parser allocations/emulation or concurrent shared native handle use.                                     |
| S14  | Undocumented cross-module import/call/state dependency or a protocol introduced merely to conceal a cycle.                               |
| S15  | New third-party package/native artifact without a concrete need, exact pin/provenance/license and acceptance impact.                     |
| S16  | Speculative abstractions, generic plugin engine or interface-per-type with no actual substitution/test/ownership need.                   |
| S17  | Unnecessary rewrite/blind refactor of validated specialized protocol/crypto/signing code before a reliable baseline.                     |
| S18  | Feature/task DONE without applicable validation; treating compile/simulator/mocks/source-audit as device/Apple acceptance.               |

## Exceptions and justification

An exception must be narrow, time/scenario bounded and recorded in the existing DECISIONS.md with stable ADR ID, status,
exact rule, affected scope/FEAT/SET/module, evidence, options/rationale, risk/mitigation, validation and removal/revisit
condition. Add a concise code pointer comment when needed. Proposed/pending choices are not acceptance. No new exception
document, broad TODO waiver or “already audited” exemption. A mandatory security boundary or complete-parity requirement
can change only by explicit authorized decision with equivalent replacement/compatibility treatment; inability to
validate is reported, never silently accepted.

## Documentation authority and contract change control

Exactly four architecture/planning documents are maintained directly in docs/: ARCHITECTURE.md (functional/technical
CON/ENT/SET/WF contracts), STRUCTURE.md (organization and enforceable coding rules), DECISIONS.md
(choices/rationale/qualification), ROADMAP.md (future tasks/dependencies/status/evidence). REF.md and existing docs/ref
audits remain reference material. Future agents MUST NOT create architecture, module/API contract,
implementation/integration/testing/migration plan, feature-specification, technical-investigation or dependency-decision
Markdown documents/directories without explicit user authorization. In particular no CONTRACTS.md, API_DESIGN.md,
MODULE_SPEC.md, INTEGRATION_PLAN.md, TEST_PLAN.md, MIGRATION_PLAN.md, IMPLEMENTATION_NOTES.md, docs/contracts/ or extra
planning directory. Normal Swift doc comments, protocol/public API comments, tests and necessary inline explanations
remain allowed.

Before changing an ACCEPTED contract: (1) name stable CON/ENT/SET/WF/ADR IDs; (2) show concrete inadequacy and evidence;
(3) determine whether implementation detail can solve it; (4) prefer a compatible solution; (5) if unavoidable record
the decision/rationale/status in existing DECISIONS; (6) update all affected contract/ownership/state/dependency/source
references in these four docs; (7) update impacted future roadmap tasks/dependencies/validation, preserving IDs/history.
No silent replacement or extra document workaround. Routine private implementation detail does not require a new
protocol or ADR.

## Contract implementation invariants

- Each task begins by naming its actual ROADMAP task ID, FEAT/SET/WF, CON-M, ENT/P, ADR and T/G requirements. Phase 2
  task IDs now exist in ROADMAP.md; a scoped implementation request selects them. Read original pinned source/audit;
  task-specific changes must preserve accepted interfaces.
  Implement, add appropriate meaningful tests, run available authorized checks, report unexecuted validation, then
  update independent roadmap statuses. Do not add planning files.
- CON-M01–CON-M18 signatures/DTO ownership are semantic contracts, not private function mandates. ByStoreDomain owns
  values/ports/reducer; Workflows imports Domain only, Infrastructure imports Domain/system/selected specialized
  packages, app composes both. Shared DTO package imports neither. No protocol for every concrete type, generic
  unrelated-entity repository, arbitrary step plugin engine or manager spanning unrelated owners.
- Exact ENT keys govern DB constraints: installed current slot DeviceID+effective bundle ID; account/team/source/signer
  are explicit bindings, not duplicate installed slots. SourceAppID remains source-scoped; release
  version/build/channel/artifact identity is separate. Never equate serial/email/name/bundle strings with authority.
- M02 alone writes durable preferences; each internal business owner alone writes its domain state/override family; OS
  writes widget configuration; MainActor model writes session display state. M17 is storage mechanics only. Implement
  the added byStore column/family schemas for all 187 SET entries, including secure default changes and migration
  aliases. No two competing defaults/JSON stores.
- Only the common operation reducer may transition Created, Queued, WaitingPrerequisites, Running, Cancelling,
  Cancelled, Failed, Succeeded, Interrupted, RecoveryRequired. Keep phase/progress/effect certainty independent. Journal
  before external effects; save observations/outcome/outbox atomically; reconcile after termination/unknown result. M12
  parent passes explicit lock ownership to M11 child, no recursive reacquisition or M11→M12 call.
- Seven readiness facts, typed capability qualifications, immutable generations and required readback are mandatory.
  Never auto fallback backend/provider or convert profile-only renewal to full install. Missing native readback is a
  named unsupported/qualification condition, not invented success. Per-device raw native access stays serial even across
  different app locks.
- Swift6 strict concurrency with Sendable DTOs and MainActor presentation is the target; availability-guard iOS15 paths.
  After every suspension validate generation before effects; native handle lifetime stays exclusively owned until drain.
  Document allocator/free/borrow/timeout/teardown in code comments and relevant existing contracts. A timeout race
  cannot free active memory.
- Private Core Data/SQLite, Security vault, protected immutable artifacts and separate minimal groups follow
  ADR-012/021. Stage vault/file candidates then promote owner-approved DB refs; cross-owner account import is atomic
  visibility after all candidate validation, never signout-first. No wholesale historic schema import, automatic
  destructive reset or insecure P12 fallback.
- Error envelope, bounded retry/timeouts/cancel/cleanup, archive quotas/safe symlinks, exact profiles/key match, signing
  repairs and independent verification are review gates. CodeSignKit/IDevice wrappers do not close known native/security
  defects. No tests/builds/device operations were run in this documentation phase.
- Task implementation statuses are DRAFT/READY/IN_PROGRESS/IMPLEMENTED/BLOCKED; validation statuses are
  NOT_RUN/IN_PROGRESS/PASS/FAIL/BLOCKED. DONE is derived, not a separate manually assigned state. Missing
  external/device gates block only affected execution/qualification/distribution; independent permitted work continues.

## Mandatory dependency compliance policy

ADR-025 is ACCEPTED as policy; exact DEP/CRATE/BIN dispositions and DG-001–010 in Architecture are mandatory for future
dependency work. Integration approval, redistribution approval and release compliance are different states. User intends
public free distribution, with source publication acceptable in principle but final release/source terms still DG-001;
do not choose a restrictive or permissive overall license silently.

1. Before adding/copying/adapting/linking a dependency, identify exact upstream/revision/product and source/file-level
   license grants, copyright, exceptions and notices. README/license declarations count as primary evidence, while a
   missing standalone file is a gap to resolve, not automatic permission or automatic absence of any grant.
2. Inspect transitive/native/resource/runtime closure per app/helper/widget/support target, including static/dynamic
   products and native objects. Runtime selection or default-off settings do not prove a dependency is absent. Exact
   versioned Cargo/SPM source identity and selected features/target graph are required; no parent MIT blanket.
3. Distributed prebuilt bytes require exact hash,
   producer/source/build/lock/features/toolchain/deployment/slices/headers and complete component notice/provenance
   evidence. Quarantine absent/conflicting evidence; matching checksum or code signature alone does not qualify source
   correspondence or licensing rights. Do not execute unknown opaque libraries to investigate provenance.
4. Preserve required full license/copyright/NOTICE and modification marks; apply component-specific patent,
   nonendorsement, origin/data and file-source conditions. AND remains conjunctive; genuine OR requires recorded choice.
   Do not copy a permissive grant from a different component version.
5. For GPL/AGPL use, record actual covered-work/source-disclosure scope and channel compatibility; preserve exact
   corresponding source/build/install material where required. For LGPL actual static/shared linkage, provide a
   practical relink/replacement/source/terms plan. For MPL, preserve covered-file source obligations rather than
   asserting all app files inherit MPL. No dynamic-loading/process/network/app-separation loophole is assumed.
6. Maintain accepted backend/contracts/full parity. Remote targets exclude rsemu, Unicorn and ADI. M04 owns the isolated DEP-053
   bridge under CON-M04. Exclude Unicorn everywhere; optional features remain allocated with gates. No ad-hoc replacement merely
   because a license is inconvenient: compare capability/ABI/error/cancel/state/security and license implications in
   existing authorities first. Rebuilding unchanged incompatible code is not a legal fix.
7. Distinguish external companions/services from bundled software and direct source/IPA hosting from metadata links. Do
   not copy LocalDevVPN/server executables/assets by habit. Explicit rights are required for content actually
   served/mirrored; no universal publisher-liability or no-liability claim substitutes for actual conduct review.
8. Classify build tools, generated templates and linked compiler/runtime code separately. Record exact tool
   licenses/versions and relevant output exceptions. Execution of a GPL/MPL generator does not automatically license
   every output, while copied templates/runtime can impose real terms. Before changing a project target, package graph,
   SDK/deployment setting or generator input, run scripts/tools.py --check and include its source-input hash receipt in
   the existing task record. A pin mismatch requires an explicit toolchain update; do not weaken the check. This check
   qualifies declared inputs only and does not pass artifact provenance, notices or release gates.
9. Future Codex dependency changes must read ADR-025 and applicable DEP/CRATE/BIN/DG records, inspect exact primary
   evidence, report unresolved rights, update dispositions/gates in these same four docs, preserve source pins unless
   authorized, and run appropriate authorized validation. Never silently add an unverified release binary or claim legal
   clearance from an earlier audit. External permission requests are evidence requirements; this phase did not send any
   messages to rightsholders.
10. Every release separately checks final per-target byte inventory/SBOM, exact notices/license choices, matching
    modified source offer/archive, build/relink/install materials as applicable and DG disposition. Implementation
    completion alone cannot pass redistribution/release compliance or runtime/security gates. Missing evidence blocks
    only dependent integration/use/qualification/distribution edges; unrelated original work continues.

Four-document planning control remains: no separate licensing/compliance investigation/architecture Markdown or planning
directory without explicit authorization. Necessary upstream license/notice resources, machine-readable release
manifests/SBOMs and corresponding-source archives are product/release deliverables in later authorized tasks, not a new
planning authority. None were added to this repository now. A planning-file restriction never waives mandatory legal
delivery conditions; DG-001 must authorize final project/source release terms before publication.

## Phase 2 execution linkage

[ROADMAP.md](roadmap/execution-contract-and-validation.md#future-codex-execution-contract) now supplies actual task IDs,
stages, file expectations, acceptance, crosswalks and separate implementation/validation states. Preserve these rules
and the mandatory dependency policy when executing any selected task; readiness does not waive runtime, rights or
distribution gates. The roadmap extends the dependency schema with explicit redistribution/release edges while retaining
all existing categories. No source/project/package/test files were created in Phase 2.


## Production task evidence

Define each task's exact producer outputs, owner and local evidence in its canonical record. Preserve the
implementation-only boundary of BST-PST-0006 and the downstream ADR-027 authority, storage, composition and
qualification tasks. An app assembly consumes concrete released outputs of business owners. It cannot attest
their inventory or authorize their resource retirement. Existing private-store writers, scope boundaries and
disabled destructive recovery defaults remain binding.

Use the [roadmap stage rules](roadmap/planning-and-rules.md#production-readiness-and-evidence) and canonical
checker for every planning, status and dependency change. Preserve the four normative authorities and their
existing roadmap navigation. Generated views and the structured roadmap registry remain part of the existing
planning authority. Local evidence, real use and distribution each carry a named receipt.
