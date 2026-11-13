# byStore roadmap index

Use the [canonical task index](roadmap/task-index.md#canonical-execution-sequence) for execution order and current
readiness. The task specification file ranges below identify catalog slices.

## Reading order

1. [Planning and execution rules](roadmap/planning-and-rules.md)
2. [Task index and current counts](roadmap/task-index.md)
3. [Milestones, batches and execution readiness](roadmap/execution.md)
4. [Canonical task dependency graph](roadmap/dependency-graph.md)
5. [Requirement crosswalks, features and settings](roadmap/crosswalks-features-settings.md)
6. [Workflows, contracts, entities and decisions](roadmap/crosswalks-workflows-contracts-decisions.md)
7. [Dependency, binary and gate qualification](roadmap/crosswalks-dependencies.md)
8. [Audit finding and qualification ledger](roadmap/audit-ledger.md)
9. [Exact pinned source catalog](roadmap/source-catalog.md)
10. [Task specifications 001–038](roadmap/tasks-001-038.md)
11. [Task specifications 039–079](roadmap/tasks-039-079.md)
12. [Task specifications 080–119](roadmap/tasks-080-119.md)
13. [Task specifications 120–157](roadmap/tasks-120-157.md)
14. [Task specifications 158–196](roadmap/tasks-158-196.md)
15. [Task specifications 197–233](roadmap/tasks-197-233.md)
16. [Task specifications 234–273](roadmap/tasks-234-273.md)
17. [Task specifications 274–313](roadmap/tasks-274-313.md)
18. [Task specifications 314–351](roadmap/tasks-314-351.md)
19. [Future Codex execution contract and planning validation record](roadmap/execution-contract-and-validation.md)

[BST-PST-0010](roadmap/tasks-274-313.md#bst-pst-0010) extends the persistence slice. The catalog ranges remain
stable navigation labels.
The [stabilization record](roadmap/execution-contract-and-validation.md#architectural-stabilization)
links the shared contract producers and device validation arrangement.

## Batch execution order

[Canonical execution sequence](roadmap/task-index.md#canonical-execution-sequence) ·
[Batch groups](roadmap/execution.md#recommended-implementation-batches) ·
[Milestones](roadmap/execution.md#integration-milestones) ·
[BATCH-001 execution and completion](roadmap/execution.md#batch-001-execution-and-completion) ·
[Integrity check and audit](roadmap/execution-contract-and-validation.md#dependency-integrity-audit)

The task records declare prerequisites and stages. Maintain the index, batches and adjacency view together under
the [dependency integrity rules](roadmap/execution-contract-and-validation.md#dependency-integrity-audit).
A later qualification gate can remain open after its implementation output is available.

## Current foundation status

The [BST-VAL-0002](roadmap/tasks-274-313.md#bst-val-0002) source grant and notice inventory is implemented. Its
validation remains BLOCKED because the historical AltSign/PyDunk source spans and final project distribution profile
are not established, and selected dependency target closure/release evidence does not exist. The next READY task in the
canonical sequence was [BST-VAL-0008](roadmap/tasks-314-351.md#bst-val-0008), now IMPLEMENTED with an asset, companion
and IPA handling inventory in [ARCHITECTURE.md](ARCHITECTURE.md#bst-val-0008-resource-ipa-inventory). Validation is
BLOCKED: the Xcode project names `AppIcon`/`AccentColor` without source catalogs; local AltSideStore IPA files lack
verified producer/source correspondence and redistribution grants; and byStore has no per-target license, project
LICENSE, selected delivery channel or release artifact. The owner has specified public, free, open-source intent;
that does not itself select license terms or clear assets and
binaries. [BST-VAL-0009](roadmap/tasks-314-351.md#bst-val-0009)
is IMPLEMENTED with an exact local Xcode/Swift/SDK pin, current package/target/generated-input inventory, a read-only
toolchain check and synthetic provenance/notice tests recorded
in [ARCHITECTURE.md](ARCHITECTURE.md#bst-val-0009-build-input-inventory).
Its validation remains BLOCKED: no compatible simulator runtime is installed, and release-only target, source-license,
runtime provenance and distribution gates remain open. [BST-APP-0031](roadmap/tasks-001-038.md#bst-app-0031) at position
009 is now IMPLEMENTED; all 46 Domain package tests, all four package suites (49 tests total), generic iOS/simulator
builds
and simulator test-bundle compilation passed. Simulator execution remains BLOCKED because no runtime is installed;
T14/T16
qualification is still open. Position 010, [BST-PST-0010](roadmap/tasks-274-313.md#bst-pst-0010), is now
IMPLEMENTED/PASS:
eight focused tests, all 57 package tests, generic iOS and simulator builds, and app-hosted XCTest build-for-testing
passed.
No simulator runtime is installed, so no simulator tests were executed; runtime behavior and system-vault behavior are
not
claimed. Position 011, [BST-ACC-0012](roadmap/tasks-039-079.md#bst-acc-0012), is now IMPLEMENTED/PASS: 12 focused tests,
all
four package suites (69 tests), generic iOS and simulator builds, and app-hosted XCTest build-for-testing passed. The
task delivers immutable Accounts values and ports only; no authentication, persistence or live account workflow is
claimed. No simulator runtime is installed, so simulator tests were not executed. The directly affected Accounts,
Portal, Identities, Provisioning and T02 regression task records now reflect delivered implementation inputs and
their remaining qualification gates. Position 012, [BST-ANI-0012](roadmap/tasks-080-119.md#bst-ani-0012), is IMPLEMENTED
with immutable M04 provider,
lease, configuration and ADI reference contracts, nine typed configuration overrides, a separate nine-key transient
response-header allowlist and nine focused tests. All four package suites passed (78 tests total); generic iOS and
simulator builds and simulator build-for-testing succeeded. Validation remains BLOCKED at the T03 provider/ADI, T07
native/FFI and T15 durable persistence/security matrices owned by later adapter and persistence work. No provider
runtime, native, persistence or device behavior is claimed. Its delivery reduced direct consumer pending counts:
BST-APP-0017 3→2, BST-ANI-0001 5→4, BST-ANI-0007/0008/0009/0010/0011 4→3 each, BST-PST-0009 3→2 and
BST-VAL-0013 1→0; none were promoted because remaining prerequisites and qualification gates remain. Position 013,
[BST-POR-0007](roadmap/tasks-080-119.md#bst-por-0007), is now IMPLEMENTED: its immutable M05 values and exact
CON-M05 protocol passed 10 focused tests and all four package suites (88 tests total), generic iOS and simulator builds,
and simulator app-hosted build-for-testing. Validation remains BLOCKED at full mandatory T02/T04/T15 account,
identity/profile and persistence/security matrices; no authentication transport, live Portal behavior, real certificate
or profile effect, or persistence adapter is claimed. Its delivery reduces pending implementation inputs for
BST-APP-0019 2→1, BST-POR-0001 4→3, BST-POR-0002–0006 5→4 each and BST-POR-0008 2→1; none were promoted because
other implementation inputs remain. Position 014,
[BST-IDN-0017](roadmap/tasks-080-119.md#bst-idn-0017), is IMPLEMENTED with 10 focused tests, all four package suites
(98 tests), generic iOS and simulator builds, and app-hosted simulator build-for-testing passed. The 69-check build-input
integrity check and `git diff --check` passed at that update. Validation remains BLOCKED at T04/T06/T15 owner integrations
and simulator runtime execution; no live certificate, signer, persistence or device behavior is claimed. Its 19 direct consumers each
had one fewer pending implementation input; BST-ART-0022 was promoted to READY after its complete contract and remaining
inputs were verified. Position 015, [BST-PRV-0010](roadmap/tasks-120-157.md#bst-prv-0010), is now IMPLEMENTED with
13 focused tests and all four package suites (111 tests) passing. Generic iOS and simulator builds, simulator app-hosted
build-for-testing, the 69-check integrity check and `git diff --check` passed. Validation remains BLOCKED at T04
certificate/profile trust, T06 signing/verifier and T09 profile-only device refresh; no compatible Simulator runtime is
installed, and no live Portal/CMS/device effects are claimed. Its 13 direct consumers each have one fewer pending
implementation input. BST-VAL-0014 moved DRAFT→READY after its two implementation dependencies were delivered; its T04
qualification dependencies remain open. Position 016, [BST-ART-0022](roadmap/tasks-120-157.md#bst-art-0022), is
IMPLEMENTED with 15 focused synthetic tests and all four package suites (126 tests total) passing. Generic iOS and
Simulator builds and simulator app-hosted build-for-testing passed. Validation remains BLOCKED at T05/T06/T15 owner
integration matrices; this host has no simulator runtime and no live archive/signing/persistence behavior is
claimed. Its 31 direct consumers each have one fewer pending implementation input; BST-CFG-0027, BST-CAT-0018,
BST-PST-0009, BST-VAL-0015 and BST-VAL-0016 became READY after their implementation inputs and scopes were checked.
Position 017, [BST-CFG-0027](roadmap/tasks-039-079.md#bst-cfg-0027), is IMPLEMENTED with the exact four-operation
CON-M02 port, immutable scoped configuration values, candidate validation, revision/generation-bound plans, typed
authorization, import previews and saved-versus-active observations. Its 28 focused tests and all four package suites
(154 tests total) passed; generic iOS, generic Simulator and simulator app-hosted build-for-testing passed. The
`python3 scripts/tools.py --check --json` and `git diff --check` results are recorded in the task card. T01 passed for the
pure Domain contract; validation remains BLOCKED at mandatory T14 presentation/widget and T15 M17 persistence/security
qualification. No compatible simulator runtime is installed, and no durable store, UI/widget consumer or external
configuration effect is claimed. Its eight direct implementation consumers each have one fewer pending input;
BST-CFG-0001 moved DRAFT→READY after all three implementation providers were verified. At that point the next
canonical READY task was position 018, [BST-CAT-0018](roadmap/tasks-158-196.md#bst-cat-0018).
Position 018, [BST-CAT-0018](roadmap/tasks-158-196.md#bst-cat-0018), is IMPLEMENTED with the exact seven-operation
CON-M09 `CatalogPort`, immutable scoped Catalog/Source/Release values, bounded validation, URL identity/alias handling,
revision-bound release selection and removal receipts. Its 34 focused synthetic tests and all four package suites (188
tests total) passed. Unsigned generic iOS and Simulator builds and app-hosted simulator `build-for-testing` compiled;
`python3 scripts/tools.py --check --json` exited 0. Validation remains BLOCKED at mandatory T05/T10/T14 owner
integration and presentation matrices; no simulator runtime is installed, the test bundle emitted XCTest 17.0 versus
iOS 15.0 link warnings, and Foundation IDNA mapping behavior has not been qualified across the supported OS matrix.
No live catalog, network, persistence, UI, widget or device behavior is claimed. Its 22 direct implementation
consumers each have one fewer pending input. [BST-VAL-0020](roadmap/tasks-314-351.md#bst-val-0020) at position 258 moved
DRAFT→READY after its only implementation input and accepted decisions were verified; its qualification-only M09
dependencies remain open. At that point, the next canonical READY task was position 019,
[BST-DEV-0028](roadmap/tasks-158-196.md#bst-dev-0028). See the
[task index](roadmap/task-index.md#task-index-and-current-counts) for current counts and readiness.

Position 019, [BST-DEV-0028](roadmap/tasks-158-196.md#bst-dev-0028), is IMPLEMENTED with the accepted CON-M10 Domain values and `DeviceConnectivityPort`, including typed mutation commands, bounded queries, fact-based readiness, qualification-bound capabilities and protected pairing references. Its 17 focused synthetic tests and all four package suites (205 tests total) pass. Generic iOS and Simulator builds and ByStoreLocal app-hosted simulator `build-for-testing` pass; the test bundle emitted XCTest 17.0 versus iOS 15.0 linker warnings. `python3 scripts/tools.py --check --json` and `git diff --check` pass. No Simulator runtime is installed, so simulator test execution was not run. Validation remains BLOCKED at mandatory T07 native ABI/peer/lifetime, T08 install/journal integration and T09 profile-only refresh/readback qualification; no native backend, live peer, install, refresh, or physical-device behavior is claimed. Its 28 direct consumers each have one fewer pending implementation input. BST-OPS-0025, BST-JIT-0008 and BST-VAL-0017 moved DRAFT→READY after their complete implementation inputs and accepted decisions were checked. The next canonical READY task was position 020, [BST-OPS-0025](roadmap/tasks-197-233.md#bst-ops-0025).

Position 020, [BST-OPS-0025](roadmap/tasks-197-233.md#bst-ops-0025), is IMPLEMENTED/BLOCKED with the accepted CON-M11 immutable Domain values and `AppManagementPort`, reusing the shared M08 observation/recovery contracts, M07 provisioning plans and M10 qualified capabilities. Its 16 focused synthetic tests and all four package suites (221 tests total) passed. Generic iOS and Simulator builds and ByStoreLocal app-hosted Simulator `build-for-testing` compiled; the test bundle emitted XCTest 17.0 versus iOS 15.0 linker warnings. `python3 scripts/tools.py --check --json` and `git diff --check` pass. No Simulator runtime is installed, so simulator test execution was not run. Validation remains BLOCKED at mandatory T08 install/journal/readback, T09 profile-only refresh/readback and T15 M17 persistence/security qualification; no live install, profile mutation, persistence or device behavior is claimed. Its 28 direct consumers each have one fewer pending implementation input. BST-VAL-0018 and BST-VAL-0019 moved DRAFT→READY after their exact implementation inputs and accepted decisions were checked; validation-only prerequisites remain open.

Position 021, [BST-BAK-0019](roadmap/tasks-234-273.md#bst-bak-0019), is IMPLEMENTED/BLOCKED with the CON-M12 Domain port, immutable scoped backup/restore/helper values and manifest/result contracts. Its 19 focused tests and all four package suites (242 tests total) passed; generic iOS and Simulator builds and app-hosted Simulator `build-for-testing` passed. The M17 prerequisite was repaired to provide the shared `ProtectedTransferInput` contract and revalidated. No Simulator runtime is installed, so simulator tests were not run. Validation remains BLOCKED at T05 archive qualification, T11 helper/restore and callback qualification, T15 persistence/security qualification, and the unresolved M11 same-parent target-lock token handoff; no helper, storage, device or serialized child-install behavior is claimed. Its 20 direct implementation consumers each have one fewer pending input. BST-BAK-0003 at position 191 and BST-VAL-0021 at position 323 moved DRAFT→READY after their implementation inputs and accepted decisions were checked; their helper and validation-only producer gates remain open. The next canonical READY task is position 022, [BST-JIT-0008](roadmap/tasks-234-273.md#bst-jit-0008).

Position 022, [BST-JIT-0008](roadmap/tasks-234-273.md#bst-jit-0008), is IMPLEMENTED/BLOCKED with the accepted CON-M13 DeveloperTools Domain contract, generation-bound device/process/session values, verified developer-image plans, attempt-scoped plaintext consent, independent prerequisite facts and the shared operation-observation/recovery seam. Its 11 focused synthetic tests and all four package suites (253 tests total) passed. Generic iOS and Simulator builds and app-hosted Simulator `build-for-testing` compiled; the test build reports XCTest 17.0 versus iOS 15.0 linker warnings. `python3 scripts/tools.py --check --json` passed. No Simulator runtime is installed, so simulator test execution was not run; no device JIT, DDI mount, server or live activation is claimed. Mandatory T07/T12/T15/G10/G13 qualification remains BLOCKED. Eight of nine direct consumers received their named Domain input and each pending implementation count fell by one; BST-JIT-0001 remains pending because its owner repository and persistence-mapping boundary were not part of this task. BST-VAL-0022 moved DRAFT→READY after its sole implementation input and accepted ADRs were verified; its owner qualification dependencies remain open. Positions 023–025, BST-BGD-0011, BST-NTF-0008 and BST-WGT-0010, were left DRAFT despite zero pending implementation dependencies: their blocker entries still named the now-delivered APP-0001/0002/0003 outputs. Their accepted CON-M14/15/16 contracts, ADR decisions and producer outputs were verified, and the stale blockers were cleared. All three are now READY with validation NOT_RUN; they are independent BATCH-006 contract tasks. At that checkpoint, position 023 was next, followed at positions 024 and 025 by [BST-NTF-0008](roadmap/tasks-234-273.md#bst-ntf-0008) and [BST-WGT-0010](roadmap/tasks-274-313.md#bst-wgt-0010).

- [BST-APP-0001](roadmap/tasks-001-038.md#bst-app-0001) is IMPLEMENTED; validation remains BLOCKED at its simulator
  gate.
- [BST-APP-0002](roadmap/tasks-001-038.md#bst-app-0002) is IMPLEMENTED; 12 package tests, cross-ID type checks and
  generic iOS/simulator builds passed. Its simulator test-plan execution remains BLOCKED because this host has no
  installed runtime.
- [BST-APP-0003](roadmap/tasks-001-038.md#bst-app-0003) is IMPLEMENTED; 10 focused Domain tests and generic
  iOS/simulator app and test-bundle builds passed. Its simulator test-plan execution remains BLOCKED because this host
  has no installed runtime.
- [BST-OPS-0001](roadmap/tasks-197-233.md#bst-ops-0001) is IMPLEMENTED; 18 reducer tests, all four package suites,
  generic iOS/simulator builds and simulator test-bundle compilation passed. Validation remains BLOCKED on the mandatory
  full T08 install/journal, T09 refresh and T15 persistence/security matrices, which require their M11/M17 owner
  integrations.
- [BST-APP-0004](roadmap/tasks-001-038.md#bst-app-0004) is IMPLEMENTED; all four package suites (40 tests), 10
  deterministic operation cases in a temporary host-only runner, six generic scheme builds and simulator test-bundle
  compilation passed. Its simulator test-plan execution remains BLOCKED because no runtime is installed. BATCH-001 also
  retains the unchanged BST-OPS-0001 T08/T09/T15 integration blockers.
- [BST-APP-0031](roadmap/tasks-001-038.md#bst-app-0031) is IMPLEMENTED; nine focused contract tests and all 46 Domain
  package tests passed. All four package suites passed (49 tests total), as did generic iOS/simulator builds and
  simulator
  test-bundle compilation. Simulator execution remains BLOCKED because this host has no runtime; T14 UI/route execution
  and
  T16 distribution qualification remain open.
- [BST-POR-0007](roadmap/tasks-080-119.md#bst-por-0007) is IMPLEMENTED with immutable scoped Developer Portal values,
  effect-bound mutation/reconciliation inputs and the exact CON-M05 port. Ten focused tests and all four package suites
  (88 tests total) passed; generic iOS and simulator builds plus simulator app-hosted build-for-testing passed.
  Validation
  remains BLOCKED at the mandatory full T02/T04/T15 owner integration matrices; no live Portal behavior or M17
  persistence qualification is claimed.
- [BST-IDN-0017](roadmap/tasks-080-119.md#bst-idn-0017) is IMPLEMENTED with the exact CON-M06
  identity values and port, 10 focused tests, 98 passing tests across all four package suites,
  generic iOS/simulator builds and simulator app-hosted build-for-testing. Validation remains
  BLOCKED at T04 real certificate/key/profile qualification, T06 signing/verifier integration and
  T15 M17 persistence/security qualification; no simulator runtime is installed and no real signing
  or device operation was run. BST-ART-0022 is IMPLEMENTED/BLOCKED with 15 focused Domain tests; all four package
  suites (126 tests), generic iOS/Simulator builds and simulator app-hosted test-bundle compilation passed. T05/T06/T15
  integration qualification and simulator execution remain blocked. Its 31 direct consumers have one fewer pending
  implementation input; five are READY after their implementation prerequisites and exact scopes were reviewed.
- [BST-PRV-0010](roadmap/tasks-120-157.md#bst-prv-0010) is IMPLEMENTED/BLOCKED: the exact six-method CON-M07 port and
  immutable provisioning values have 13 focused tests; all four package suites passed (111 tests), along with generic
  iOS/Simulator builds and simulator app-hosted build-for-testing. The 69-check integrity check and diff check passed.
  Mandatory T04/T06/T09 owner integration qualification remains open, and this host has no compatible simulator runtime.
  Thirteen direct implementation consumers have one fewer pending input; BST-VAL-0014 is READY for its defined synthetic
  qualification scope while its separate external qualification dependencies remain pending.
- [BST-PST-0010](roadmap/tasks-274-313.md#bst-pst-0010) is IMPLEMENTED/PASS. It publishes scoped protected input,
  the M17-owned `ProtectedTransferInput` specialization for M12 account-transfer intake, opaque persistable vault
  references, owner-bound export protection/leases, protected file scopes and typed deletion authorization. The
  prerequisite repair's focused suite passed 10 tests; the revalidated four-package suites passed 223 tests
  (Domain 220, each other package 1). Generic unsigned iOS and Simulator builds and app-hosted Simulator
  `build-for-testing` passed. Xcode 27.2 / Swift 6.4.2 were used; no Simulator runtime is installed, so simulator
  tests were not executed. Owner adapters still own atomic claiming, secure borrowing, read draining and cleanup; the
  task does not claim system vault, protected filesystem or hardware behavior.
- [BST-PST-0001](roadmap/tasks-274-313.md#bst-pst-0001) is BLOCKED before implementation because its hard
  dependency [BST-PST-0009](roadmap/tasks-274-313.md#bst-pst-0009) is now READY/NOT_RUN with the required Domain-owned
  CON-M17 types available; persistence mechanics remain unimplemented. Existing package tests and ByStoreLocal generic
  iOS/simulator builds passed as baseline only; no Core Data implementation or task tests were added.
- [BST-VAL-0002](roadmap/tasks-274-313.md#bst-val-0002) delivered the pinned-source grant/notice inventory in
  [ARCHITECTURE.md](ARCHITECTURE.md#bst-val-0002-source-trace). It found no
  selected third-party copied source in the current byStore targets. Its historical AltSign/PyDunk lineage and
  redistribution qualification remain blocked; no component is approved for release by this inventory.
- [BST-VAL-0008](roadmap/tasks-314-351.md#bst-val-0008) delivered the asset, companion and IPA handling ledger in
  [ARCHITECTURE.md](ARCHITECTURE.md#bst-val-0008-resource-ipa-inventory). It distinguishes external metadata links,
  user-local acquisition, project caching/mirroring and public redistribution; no reference asset, companion binary or
  IPA is approved for bundling. Its target/release validation remains BLOCKED at the recorded packaging and rights
  gates.
- [BST-VAL-0009](roadmap/tasks-314-351.md#bst-val-0009) is IMPLEMENTED: Xcode/Swift/SDK and effective target settings
  were pinned; current local package, build-input and generated-input closure is recorded; six synthetic provenance and
  notice tests, 40 package tests and generic iOS Simulator test-bundle compilation passed. The test plan was not run
  because no simulator runtime is installed. Release T16/DG qualification remains BLOCKED until real target artifacts,
  runtime notices, source-to-binary receipts, source license and channel terms exist.

Per-task commands, evidence and blocker resolution are recorded in the linked specifications
and [task index](roadmap/task-index.md).

Position 023, [BST-BGD-0011](roadmap/tasks-234-273.md#bst-bgd-0011), is now IMPLEMENTED/BLOCKED. The M14 Domain contract supplies immutable trigger/completion, eligible refresh selection, explicit operation authorization, finite budget/cancellation, keepalive/service-state and cellular-restoration values. Its 10 focused tests and all four package suites (263 tests) pass; generic unsigned iOS/Simulator builds and app-hosted build-for-testing pass. No compatible Simulator runtime is installed, and mandatory T08/T13/T14 owner integration remains blocked; no runtime scheduler, refresh, persistence, notification, widget, UI or device effect is claimed. Ten direct consumer outputs were verified; BST-BGD-0001 still awaits its persistence owner/repository boundary. Position 024, [BST-NTF-0008](roadmap/tasks-234-273.md#bst-ntf-0008), is the next canonical READY task.

Position 024, [BST-NTF-0008](roadmap/tasks-234-273.md#bst-ntf-0008), is now IMPLEMENTED/BLOCKED. It delivers the exact CON-M15 `NotificationsPort` and immutable scoped Domain contracts for authorization, committed events, desired projections, idempotent scheduling, cancellation, and navigation-only interactions with independent delivery evidence. Twelve focused synthetic tests and all four package suites (275 tests) pass. Generic unsigned iOS and Simulator builds plus app-hosted Simulator `build-for-testing` pass; no compatible Simulator runtime is installed, so runtime tests were not executed. T13/T14/T15 owner integration and G11/G12 OS/runtime qualification remain BLOCKED; no OS notification service, persistence, UI, widget, delivery, or device behavior is claimed. All nine direct-consumer inputs are recorded; BST-NTF-0001 retains three separate persistence prerequisites. The next canonical READY task is position 025, [BST-WGT-0010](roadmap/tasks-274-313.md#bst-wgt-0010).


Position 025, [BST-WGT-0010](roadmap/tasks-274-313.md#bst-wgt-0010), remains IMPLEMENTED/BLOCKED. The corrective pass fixed two validation gaps: `WidgetProjection.validateForPublication` now rejects `generatedAt` later than its caller-supplied validation time with `staleGeneration`, while an expired projection retains `deadlineExceeded`; `AppActionEnvelope.validate` now confirms the current projection still supports the navigation action. Two focused tests were added; BSTWGT0010Tests passes 16/16 and all four package suites pass (288 Domain + 1 Workflows + 1 Infrastructure + 1 WidgetShared = 291 tests). Generic unsigned iOS and Simulator builds pass. App-hosted Simulator `build-for-testing` passes with the validation-only override `ENABLE_DEBUG_DYLIB=NO`; the default YES setting fails to link because Xcode emits `ByStore.debug.dylib` while `TEST_HOST` expects `ByStore.app/ByStore`. No project build setting was changed. The test build also warns that XCTest 17.0 is newer than the iOS 15.0 deployment target; generic destinations emit a missing `operatingSystemVersion` placeholder warning. `python3 scripts/tools.py --check --json` passes all 69 checks and `git diff --check` passes. No compatible Simulator runtime is installed, so runtime execution remains unavailable. T14/T15/G12 integration, persistence/security, WidgetKit and OS qualification remain BLOCKED; no adapters, App Group persistence, timeline providers, intent runtime or widget UI were implemented. Nine direct consumers retain their evidence and one fewer pending input each; their other prerequisites remain open. The next canonical READY task is position 026, [BST-DEV-0002](roadmap/tasks-158-196.md#bst-dev-0002).

Position 026, [BST-DEV-0002](roadmap/tasks-158-196.md#bst-dev-0002), is IMPLEMENTED/BLOCKED. It stages the exact pinned IDevice source and independently builds reproducible arm64 iOS15 device and Simulator static archives with receipts, dependency/feature closures, generated headers, symbols, per-member deployment metadata and standalone C ABI compile/link probes. Device SHA256 is 531a77412e319267a8d4cea429465b726e01ac40672aab24218907a1a4142924; Simulator SHA256 is 17816bf46762dbd1aac0e2d7e0188f94779bda13903b5ec6cc5411cdf090f4fd. All four Swift package suites pass (291 tests); generic unsigned iOS and Simulator builds and app-hosted Simulator build-for-testing pass. Generic destinations emitted operatingSystemVersion placeholder warnings; the test target emitted XCTest 17.0 versus iOS15 linker warnings. No Simulator runtime or physical-device route was available, so runtime/device effects were not tested. T07/T08/T09 and DG-002/003/004/005/009/010 remain blocked; no redistribution or production qualification is approved for the controlled baseline. Four implementation consumers had one fewer pending input; four validation consumers record baseline evidence while remaining unqualified. At that point, position 027, [BST-DEV-0003](roadmap/tasks-158-196.md#bst-dev-0003), was READY after its APP-0001/0002/0003 outputs and applicable checks were verified; the current implementation and validation result follows.

Position 027, [BST-DEV-0003](roadmap/tasks-158-196.md#bst-dev-0003), is IMPLEMENTED/BLOCKED. Its corrective review makes the raw native return explicit as `rawResult`; effective outcomes preserve it but cannot confirm an effect. Cancellation, deadline, stale completion and potentially mutating calls require reconciliation unless the call is explicitly read-only. Duplicate resource-owner identity is rejected without cleanup or membership change. BSTDEV0003Tests passes 29/29; all four package suites pass (320 tests: Domain 288, Workflows 1, Infrastructure 30, WidgetShared 1). Generic unsigned iOS and Simulator builds and app-hosted Simulator `build-for-testing` exit 0; the test-bundle link warns XCTest 17.0 exceeds iOS 15.0. No compatible Simulator runtime is installed. `python3 scripts/tools.py --check --json` reports 67/69 because this host is macOS 27.2.1/build 26B131 while the recorded pin is 27.2/build 26B123; the other 67 checks pass. T07 native ABI/sanitizer, T08 install/journal and T09 refresh/readback qualification remain BLOCKED; no native ABI or device effect was exercised. The 27 direct consumer evidence records reflect the corrected behavior; dependency counts and task ordering are unchanged. The next canonical READY task is position 028, [BST-DEV-0029](roadmap/tasks-158-196.md#bst-dev-0029).

Position 028, [BST-DEV-0029](roadmap/tasks-158-196.md#bst-dev-0029), is IMPLEMENTED/BLOCKED. The exact pinned RemotePairingKit source was staged with reviewed adaptations for strict structure-aware pairing JSON and duplicate-key rejection, plus required `response._1.handshake._0` ACK-path validation without an invented leaf value or correlation rule, expected-peer-key-bound Pair-Verify, strict State4/State6 proof, explicit enrollment consent, no verify-to-setup fallback, last-good pairing-record preservation and bounded receive deadlines. The focused suite passes 2/2 with 335 ASan/UBSan native assertions; the ACK regressions reject empty/malformed responses and prove failure occurs before Pair-Verify State 1, result publication or session-key exposure, including a complete synthetic fixture-only SRP Pair-Setup through State 6; all four Swift packages pass (322 tests). Generic ByStoreLocal iOS and Simulator app-target builds and app-hosted Simulator build-for-testing exit 0; those builds do not include/link RPK. The native C++17 sanitizer harness compiles and links the RPK implementation, while the default CMake command builds its static library but fails the CLI link on omitted TCP/RSD implementation units. No Simulator runtime is installed. The tools checker reports 67/69 solely for the host macOS pin mismatch (expected 27.2/26B123; observed 27.2.1/26B131). T07 native ABI/lifetime/device, T08 install/journal, T09 refresh and DG-001–010 release qualification remain BLOCKED; shared NativeBlockingExecutor cancellation/drain cases pass, but RPK-specific cancellation-to-result integration is unqualified. No production M10 integration, live peer or redistribution approval is claimed. Its direct consumer BST-DEV-0008 now has two pending implementation inputs after BST-DEV-0030 delivered its parser output; BST-DEV-0008 remains DRAFT. Pinned RPK requires C++17 while Xcode records gnu++14; no iOS RPK target build is claimed. The next canonical READY task is position 030, [BST-DEV-0031](roadmap/tasks-158-196.md#bst-dev-0031).

Position 029, [BST-DEV-0030](roadmap/tasks-158-196.md#bst-dev-0030), remains IMPLEMENTED/BLOCKED. Its TLS correction keeps sockets nonblocking before `SSL_connect`, carries one steady-clock deadline through TCP, TLS and the CDTunnel handshake, gives sends a finite 60-second default plus an absolute-deadline API, and serializes SSL calls while readiness waits occur outside the SSL mutex. Cancellation interrupts TCP/TLS waits and `close()` invalidates the attempt generation before draining borrowers; failed handshakes do not publish tunnel information, and partial/unknown sends invalidate without replay. BSTDEV0030Tests passes 2/2 with 464 ASan/UBSan native assertions, including loopback TLS-PSK timeout, reset, cancellation, EINTR, full-duplex progress, partial transfer timeout and close-during-connect/backpressured-send cases. BSTDEV0029Tests passes 2/2 with 335 assertions. All four packages pass (324 tests). Fresh host CMake library/CLI build and C11 ABI compile/link/run pass. Generic unsigned iOS and Simulator app builds and app-hosted `build-for-testing` pass with both default settings and `ENABLE_DEBUG_DYLIB=NO`; XCTest 17.0 versus iOS 15.0 linker warnings remain. App builds do not compile/link RPK. No Simulator runtime is installed. `python3 scripts/tools.py --check --json` exits 1 with 67/69 checks passing; only the host macOS pin differs (expected 27.2/build 26B123, observed 27.2.1/build 26B131). A deterministic TCP-connect timeout, forced positive short `SSL_write` then completion, `SSL_write` WANT_READ and arbitrary `POLLNVAL` are not individually exercised. Synchronous `getaddrinfo` can exceed the deadline and cannot be promptly cancelled; host-input/resolver qualification remains with M10. Live device/owner integration, allocator fault injection, target-specific iOS C++17/ABI qualification, T07/T08/T09 and DG-001–010 remain blocked. The legacy `recv` API returns `-1` for cancellation/disconnect/socket/TLS errors and cannot distinguish those failure kinds. No device behavior or redistribution approval is claimed. BST-DEV-0008 remains DRAFT with two pending implementation inputs. The next canonical READY task is position 030, [BST-DEV-0031](roadmap/tasks-158-196.md#bst-dev-0031).

Position 030, [BST-DEV-0031](roadmap/tasks-158-196.md#bst-dev-0031), remains IMPLEMENTED/BLOCKED. The corrective pass retains shutdown registrations through terminal notification and lease drain, synchronizes stream teardown through a shared tunnel lifetime gate, and defines the final generation/registration check as dispatch admission. Admitted callbacks may begin after invalidation and are drained by reader join; later/stale callbacks are rejected. Self-retirement is deferred until lease release. BSTDEV0031Tests passes 203 native assertions under ASan/UBSan and TSan; BSTDEV0030Tests passes 464 assertions; BSTDEV0029Tests passes 335 assertions; all four packages pass (325 tests). Fresh RPK CMake library/CLI and C11 ABI probe pass. Generic unsigned iOS, generic Simulator and app-hosted Simulator build-for-testing pass, but the app builds do not link RPK; no Simulator runtime is installed. `python3 scripts/tools.py --check --json` remains 67/69 for the recorded host macOS version/build mismatch. Allocator/export exception and real TLS reader teardown evidence, target ABI/owner integration, T07/T08/T09 and DG-001/002/003/004/005/007/010 remain blocked. At that time position 031, [BST-DEV-0032](roadmap/tasks-158-196.md#bst-dev-0032), was next READY.

Position 031, [BST-DEV-0032](roadmap/tasks-158-196.md#bst-dev-0032), is IMPLEMENTED/BLOCKED. The final review fixed the GetValue envelope gap: `get_value()` now applies the shared Lockdown Request/Error/optional Result validator before accepting Value, preserving typed errors and cached last-good identity; production-path tests cover malformed, contradictory, missing/wrong Request, nested Value, redaction and identity preservation. The audit found no additional task-scope Lockdown read defect. The selected IDevice pin is `3e55c8486b2057e40c1f74aaaa1155c82341cf76`; patch SHA256 is `6e92aa3f993b716e4d36a7c9decaed26c8d772372354e575ebdfac8b5c9f9cd8`, manifest SHA256 is `73d2dee36d27b8b0e0081164beb3721e331f5a602e754ed06215d9f8323de72e`, and compiled source-tree SHA256 is `ce3c4abadfb0e5468e879a3db98a4dd39064540d6ad3b1d2f9bdcef5addebd92`. Two clean isolated target builds produced byte-identical device archive SHA256 `b61e2b30d7bab34a56a75db997ca2236d7c003cfa79ba9361004c07325666553` and arm64 Simulator archive SHA256 `0e1110bc483f4ceb65917574227016473dd11d3ff2d3dc0c3ed2137bcd2586e7`; the verifier confirms the staged Cargo source, dependency-info receipt, target metadata and C11 compile/link probes. Focused BSTDEV0032Tests passes 6/6; default/OpenSSL Rust library suites pass 42/42 and 36/36; all four package suites pass (331 tests). BSTDEV0029/0030/0031 regressions pass 2/2, 2/2 and 1/1 with 335, 464 and 203 native assertions; BSTDEV0031 also passes a separate TSan run (203 assertions). Generic unsigned iOS, Simulator and app-hosted Simulator build-for-testing pass after priming the same DerivedData with a generic app build. A C11 host probe links and executes against an AWS-LC host archive built from the staged patched source. No Simulator runtime is installed. `tools.py` remains 67/69 only for macOS 27.2/build 26B123 versus observed 27.2.1/build 26B131. M10 owner linkage/readback, service-specific plaintext authority, deadline/cancellation reconciliation, supported-OS progress-state completeness, T07/T08/T09 and DG-002/003/004/005/009/010 remain BLOCKED; no device behavior or redistribution approval is claimed. Position 032, [BST-ANI-0003](roadmap/tasks-039-079.md#bst-ani-0003), is IMPLEMENTED/BLOCKED. The investigation maps the Anisette local-emulator API and TCI chain to all 73 members of the pinned Unicorn iOS archive, identifies GPL-2-only bitmap, physical-memory and NEON objects, and records the artifact SHA256, source-list evidence, iOS minos 26.5 and absent final byStore link closure. No additional compatible grants were found. The current binary is blocked from the proposed AGPLv3 combined integration/release; archive presence is not app linkage. AnisetteKit’s remote provider path remains conditional on package/target factoring. DG-002/003/004/005/006/010 and T16 remain blocked; ANI-0004 stays BLOCKED with one undelivered implementation input. No production build, device test, or permission request was made. The next canonical READY task is position 033, [BST-ANI-0005](roadmap/tasks-080-119.md#bst-ani-0005).

Position 033, [BST-ANI-0005](roadmap/tasks-080-119.md#bst-ani-0005), is IMPLEMENTED/BLOCKED (derived_done=false). The investigation records historical BIN-006/BIN-007 identities and source-to-runtime paths, but the producer, lawful source chain and authorization remain unverified. The historical ODA metadata and advertised/observed archive digests conflict, so that candidate remains rejected. Remote mode is a conditional architecture because it can avoid client ADI `.so` files; provider authorization and data handling still require qualification. Local ODA remains blocked pending artifact rights, authenticated provenance and explicit acquisition, execution and retention authority. No ADI use or redistribution is authorized.

Position 034, [BST-VAL-0001](roadmap/tasks-274-313.md#bst-val-0001), is IMPLEMENTED/BLOCKED (derived_done=false). The owner-confirmed intent is public, free and open source; the task records the current target and dependency inventory and verified license evidence. The exact project license and final source-disclosure and distribution selections remain unresolved. Release qualification remains separate from independent original development: unknown licensing evidence must be documented without automatically blocking that development.

Position 035, [BST-VAL-0006](roadmap/tasks-274-313.md#bst-val-0006), is IMPLEMENTED/BLOCKED (derived_done=false). Its qualification record covers remote, local ODA, user-supplied, app-bundled and runtime-downloaded modes, historical binary identities and the rejected archive-digest candidate. Primary authorization evidence is still missing. The current byStore package closure has no ADI integration; rights, provenance and applicable integration and release gates remain open. No ADI payload was fetched or executed for this task. The next canonical task is position 036, [BST-PST-0009](roadmap/tasks-274-313.md#bst-pst-0009), READY / NOT_RUN; it has not been started.

Position 036, [BST-PST-0009](roadmap/tasks-274-313.md#bst-pst-0009), is IMPLEMENTED/BLOCKED (derived_done=false). It delivers the six-method CON-M17 PersistenceSecurityPort and immutable scoped store, owner-mutation, vault, protected-file, journal, transfer-promotion and migration contracts. BSTPST0009Tests passes 11/11; all four packages pass 342 tests (Domain 299, Workflows 1, Infrastructure 41, WidgetShared 1). Generic unsigned iOS and Simulator builds pass; app-hosted Simulator build-for-testing passes after using the generic Simulator build’s primed DerivedData. The test bundle reports XCTest 17.0 linked against the iOS 15 target, and AppIntents metadata extraction is skipped because the app has no AppIntents dependency. No Simulator runtime is installed, so runtime tests did not execute. `python3 scripts/tools.py --check --json` is 67/69 only for the pinned macOS 27.2/build 26B123 versus observed 27.2.1/build 26B131; `python3 scripts/check_task_index.py` passes all 352 records and `git diff --check` passes. Mandatory T05/T07/T15/T16 remain BLOCKED pending concrete storage/security adapters, runtime and release evidence. P19 diagnostics remains an M18 owner extension until its typed CON-M18 event value exists; no duplicate diagnostics DTO was introduced. BST-PST-0001 is READY/BLOCKED, and BST-PST-0002/0003 are READY/NOT_RUN after their exact Domain prerequisites were verified; later M17 consumers retain their remaining blockers. The next canonical READY task is position 037, [BST-DIA-0016](roadmap/tasks-274-313.md#bst-dia-0016).


Position 037, [BST-DIA-0016](roadmap/tasks-274-313.md#bst-dia-0016), is IMPLEMENTED/BLOCKED (derived_done=false). It delivers the exact five-operation CON-M18 DiagnosticsPort and immutable Sendable event, health, export, protected explorer, and authorized maintenance contracts, reusing the compiled APP-0002/0003 and PST-0010 types. The corrective review fixed HealthReport construction so it validates structure and evidence identity/scope/generation without evaluating freshness at the future operation deadline; `HealthReport.validate(...)` checks freshness at caller-supplied wall-clock time. MaintenanceReceipt retains the maximum reported committed revision; concrete persistence adapters must verify actual revisions, transaction ordering and atomicity. BSTDIA0016Tests passes 11/11; all four Swift package suites pass (353 tests: Domain 310, Workflows 1, Infrastructure 41, WidgetShared 1). Generic unsigned ByStoreLocal iOS and Simulator builds pass; app-hosted Simulator build-for-testing passes with ENABLE_DEBUG_DYLIB=NO and warns that XCTest 17.0 exceeds the iOS 15.0 deployment target. No compatible Simulator runtime is installed, so Simulator tests did not execute. The 69-check tools audit reports 67/69 only because macOS is 27.2.1/build 26B131 while the pin is 27.2/build 26B123. The task-index checker passes all 352 tasks, and git diff --check passes. T07/T14/T15/G13 remain BLOCKED; no persistence, native, UI, adapter, device, release, or external-effect qualification is claimed. Seventeen direct consumers received the exact M18 Domain input and each has one fewer pending implementation input; BST-DIA-0001 retains its distinct M18 owner identity/record/repository-boundary input. Dependent tasks were not promoted because their other inputs and readiness evidence remain outstanding. The next canonical READY task is position 038, [BST-PST-0001](roadmap/tasks-274-313.md#bst-pst-0001), READY/BLOCKED; it was not started.


Position 038, [BST-PST-0001](roadmap/tasks-274-313.md#bst-pst-0001), is IMPLEMENTED/BLOCKED (derived_done=false). The private v1 Core Data store round-trips all 18 `OwnerStoreRecord` variants and atomically publishes owner-issued M03 account, M04 `ProviderStateSnapshot`, and M06 `IdentityReport` destination state. M17 revalidates destination owner revisions, durable versus live authorization generations, expected store revision, and exact confirmed vault/file receipts inside the existing CAS transaction; destination rows, scope revision, and exact commit ledger are saved together. The ledger identity also hashes stable M03/M04/M06 approval and candidate identities plus opaque confirmed vault references and promoted-file receipt identities, while excluding deadlines and volatile timestamps; therefore a replay with the same destination records but different approvals or Vault/File evidence is rejected, while an exact unknown-after-save retry reconciles. Pre-save faults roll back, and stale/incompatible retries preserve the committed revision. Process-bound freshness is tied to the persisted row fingerprint (key, owner, scope, generations, row revision, codec/type, operation and payload digests); commit publication, read snapshots and marker updates are serialized, deletion clears the marker, uncertain saves invalidate it, exact reconciliation restores it, same-process reopen retains it, and process restart requires owner revalidation. Historical temporal records remain readable, but do not authorize current work without matching freshness. The production database is app-private Application Support with no discovered App Group or extension/helper writer path; same-process CAS is tested and cross-process safety is not claimed. The host Core Data suite passes 40/40, reconstruction tests 4/4, transfer contract tests 11/11, and all four package suites pass 357 tests (Domain 314, Workflows 1, Infrastructure 41, WidgetShared 1). Infrastructure build, generic unsigned iOS and Simulator builds, and ByStoreLocal app-hosted Simulator `build-for-testing` pass; XCTest 17.0 linking against the iOS 15 target warns. No Simulator runtime is installed, so the app-hosted tests did not execute. `python3 scripts/tools.py --check --json` remains 67/69 only because observed macOS 27.2.1/build 26B131 differs from the preserved 27.2/build 26B123 pin; Xcode 27.2/build 27B52, Swift 6.4.2, and both SDK pins pass. `python3 scripts/check_task_index.py` and `git diff --check` pass. Simulator, iOS file-protection, device reboot/recovery, T05/T07/T15/T16, and release qualification remain open. Position 039, [BST-PST-0002](roadmap/tasks-274-313.md#bst-pst-0002), remains READY/NOT_RUN and was not started.
