[Roadmap index](../ROADMAP.md) · [Previous](planning-and-rules.md) · [Next](execution.md) · [Execution batches](execution.md#recommended-implementation-batches)

## Task index and current counts

<!-- BEGIN ROADMAP COUNTS -->
**352 tasks** and **2,369 task edges** (2,022 implementation, 282 qualification, 65 distribution).

Implementation totals are 280 DRAFT, 22 READY, 0 IN_PROGRESS, 28 IMPLEMENTED, 22 BLOCKED.
Validation totals are 123 NOT_RUN, 0 IN_PROGRESS, 2 PASS, 0 FAIL, 227 BLOCKED. Derived DONE is 2.

28 tasks have delivered implementation. 40 unfinished tasks have zero pending implementation inputs in the task index.
Recorded scope, decisions, and qualification evidence still determine readiness.
<!-- END ROADMAP COUNTS -->

BST-APP-0001 host package tests, generic target builds and XCTest
bundle compilation passed; its simulator execution remains BLOCKED because no runtime is installed. BST-APP-0002
has 12 passing package tests, passing cross-ID type checks and passing generic iOS/simulator builds; its required
simulator test remains BLOCKED by the same missing runtime. BST-APP-0003 has 10 focused Domain tests, passing package
suites and generic target/test-bundle builds; its simulator gate is BLOCKED by that missing runtime. BST-OPS-0001 has
18 focused reducer tests (37 Domain tests total); all four package suites passed (40 tests total), as did generic iOS
and simulator builds plus simulator test-bundle compilation. Its mandatory full T08/T09/T15 integration matrices
remain BLOCKED pending the M11 and M17 owner implementations. BST-APP-0004 is IMPLEMENTED; all four package suites (40
tests) and its 10 deterministic operation cases in a temporary host runner passed; its generic scheme builds and
simulator test-bundle compilation passed. Its required simulator test-plan execution remains BLOCKED because no
runtime is installed. BATCH-001 also retains the unchanged BST-OPS-0001 T08/T09/T15 integration blockers. BST-PST-0010
is IMPLEMENTED/PASS with 10 focused tests and a current four-package revalidation of 223 tests (Domain 220, each
other package 1), generic unsigned iOS and Simulator builds, and app-hosted XCTest build-for-testing. No simulator
runtime is installed, so simulator tests were not run; this task requires compilation rather than runtime execution.
BST-PST-0001 is BLOCKED before implementation because its hard dependency
BST-PST-0009 is now READY/NOT_RUN but has not yet delivered the required CON-M17 Domain store DTOs. No
infrastructure-local copies were created. Existing package tests and generic ByStoreLocal builds pass as baseline only.
BST-VAL-0008 is IMPLEMENTED with its resource/companion/IPA ledger in ARCHITECTURE.md. Validation remains BLOCKED:
the project has no AppIcon/AccentColor resource catalog, the ignored AltSideStore IPA files lack verified source/build
correspondence and redistribution rights, and exact per-target licenses and distribution channel remain unselected.
The owner has now specified public, free, open-source intent; the exact license grants and release evidence remain
separate gates. BST-VAL-0009 is IMPLEMENTED with its toolchain, build-input and generated-input inventory in
ARCHITECTURE.md. Its Xcode/Swift/SDK/settings checks, 6 synthetic tests, 40 package tests and generic simulator
test-bundle
compilation passed. Validation remains BLOCKED because no simulator runtime exists for app-hosted execution and T16/DG
release gates still lack target artifacts, source-to-binary/runtime closure, per-target license terms and distribution
channel evidence. BST-APP-0031 at position 009 is IMPLEMENTED; validation is BLOCKED at T14/T16. BST-PST-0010 at
position 010 is IMPLEMENTED/PASS with the documented shared protected values and synthetic validation. Its completion
made the Accounts, Anisette, DeviceConnectivity and Diagnostics public-contract tasks eligible as their inputs arrived.
BST-ACC-0012 at position 011 is now IMPLEMENTED/PASS. Its completion also made BST-ACC-0002, BST-POR-0007,
BST-PRV-0010, BST-ART-0022 and BST-VAL-0012 eligible; BST-VAL-0012 retains its separate qualification prerequisites.
BST-ANI-0012 at position 012 is IMPLEMENTED with nine typed configuration overrides, a separate allowlisted transient
response-header type, nine focused tests, all 78 package tests, generic iOS/simulator builds and simulator
build-for-testing
passed. Its mandatory T03/T07/T15 qualification remains BLOCKED; simulator runtime
execution was unavailable. Direct consumer pending counts were reduced by one; no task was promoted solely by that
delivery.
Position 013, [BST-POR-0007](tasks-080-119.md#bst-por-0007), is IMPLEMENTED with 10 focused tests, all 88 tests
across four package suites, generic iOS and simulator builds, and simulator app-hosted build-for-testing passed. Its
validation remains BLOCKED at mandatory full T02/T04/T15 owner integration matrices. Position 014,
[BST-IDN-0017](tasks-080-119.md#bst-idn-0017), is IMPLEMENTED: 10 focused tests and all four package suites (98 tests
total) passed; generic iOS and simulator builds and simulator app-hosted build-for-testing passed. Its validation is
BLOCKED at mandatory T04 certificate/key/profile, T06 signing/verifier and T15 persistence/security qualification; no
simulator runtime is installed, and no live certificate, signing, persistence or device behavior is claimed. The
69-check
build-input integrity check and `git diff --check` passed at that update. Its 19 direct consumers had their pending
implementation counts reduced by one; BST-ART-0022 moved DRAFT→READY after its exact CON-M08
contract, implementation files and named inputs were rechecked.
Position 015, [BST-PRV-0010](tasks-120-157.md#bst-prv-0010), is IMPLEMENTED with 13 focused tests and all four package
suites (111 tests total) passing. Generic iOS and simulator builds, simulator app-hosted build-for-testing, the 69-check
build-input integrity check and `git diff --check` passed. Validation remains BLOCKED at mandatory T04
certificate/profile,
T06 signing/verifier and T09 profile-only device refresh qualification; no compatible simulator runtime is installed and
no live Portal, CMS trust, signing or device effect is claimed. Its 13 direct consumers each have one fewer pending
implementation input. BST-VAL-0014 moved DRAFT→READY because its two implementation producers are delivered and its
synthetic T04 scope is exact; its separate qualification dependencies remain open. Position 016,
[BST-ART-0022](tasks-120-157.md#bst-art-0022), is IMPLEMENTED with 15 focused synthetic tests, all four package
suites (126 tests), generic iOS and Simulator builds, and simulator app-hosted build-for-testing compiled. Validation
remains BLOCKED at T05/T06/T15 adapter, signing/verifier and persistence qualification; no compatible simulator
runtime is installed, and no live archive/signing/store/device behavior is claimed. Its 31 direct consumers each
have one fewer pending implementation input. BST-CFG-0027, BST-CAT-0018, BST-PST-0009, BST-VAL-0015 and
BST-VAL-0016 moved DRAFT→READY because their exact implementation inputs and scopes are now available;
validation-only prerequisites remain open. At that point the next canonical READY task was position 017,
[BST-CFG-0027](tasks-039-079.md#bst-cfg-0027).

Position 018, [BST-CAT-0018](tasks-158-196.md#bst-cat-0018), is IMPLEMENTED with the exact seven-operation CON-M09
`CatalogPort`, immutable scoped Catalog/Source/Release values, bounded validation, URL identity/alias handling,
revision-bound release selection and removal receipts. Its 34 focused synthetic tests and all four package suites (188
tests total) passed. Unsigned generic iOS and Simulator builds and app-hosted simulator `build-for-testing` compiled;
`python3 scripts/tools.py --check --json` exited 0. Validation remains BLOCKED at mandatory T05/T10/T14 owner
integration and presentation matrices; no simulator runtime is installed, the test bundle emitted XCTest 17.0 versus
iOS 15.0 link warnings, and Foundation IDNA mapping behavior has not been qualified across the supported OS matrix.
No live catalog, network, persistence, UI, widget or device behavior is claimed. Its 22 direct implementation
consumers each have one fewer pending input. BST-VAL-0020 at position 258 moved DRAFT→READY after its sole
implementation input and accepted decisions were checked; its qualification-only M09 dependencies remain open. The
At the prior update the next canonical READY task was position 019, BST-DEV-0028; it is now IMPLEMENTED/BLOCKED.
Position 020,
[BST-OPS-0025](tasks-197-233.md#bst-ops-0025), is now IMPLEMENTED/BLOCKED with the CON-M11 Domain values and public
ports.
Its focused 16-test suite and all four package suites (221 tests total) passed; generic iOS and Simulator builds and
app-hosted Simulator build-for-testing compiled. `python3 scripts/tools.py --check --json` and `git diff --check`
pass. No Simulator runtime is installed, so simulator tests were not executed. Mandatory T08 installation/journal,
T09 profile-only/readback and T15 persistence/security qualification remain blocked; no live device or owner-effect
behavior is claimed. Its 28 direct consumers each have one fewer pending implementation input. BST-VAL-0018 and
BST-VAL-0019 moved DRAFT→READY after their implementation inputs and accepted decisions were checked;
qualification-only dependencies remain open. Position 021, [BST-BAK-0019](tasks-234-273.md#bst-bak-0019), is
IMPLEMENTED/BLOCKED with 19 focused tests and 242 tests across all four packages passing. Generic iOS and Simulator
builds and app-hosted Simulator `build-for-testing` passed; no Simulator runtime is installed. T05 archive, T11
helper/restore/callback, T15 persistence/security and the M11 same-parent lock-token handoff remain qualification
blockers. Its 20 direct consumers each have one fewer pending implementation input. BST-BAK-0003 at position 191 and
BST-VAL-0021 at position 323 moved DRAFT→READY after their implementation inputs and accepted decisions were
rechecked; qualification-only dependencies remain open.

Position 022, [BST-JIT-0008](tasks-234-273.md#bst-jit-0008), is IMPLEMENTED/BLOCKED with the accepted CON-M13
DeveloperTools Domain contract, typed prerequisites, verified developer-image plan, attempt-scoped plaintext consent,
process/session generation binding and shared operation observation/recovery seam. Its 11 focused tests and all four
package suites (253 tests total) passed. Generic iOS and Simulator builds and app-hosted Simulator build-for-testing
passed; the test build emits XCTest 17.0 versus iOS 15.0 linker warnings. `python3 scripts/tools.py --check --json`
passed. No Simulator runtime is installed, so no simulator test, device JIT, DDI mount, server or live activation was
run. Mandatory T07/T12/T15/G10/G13 qualification remains BLOCKED. Eight of nine direct consumers received their
named Domain input and each pending implementation count fell by one; BST-JIT-0001 remains pending because its owner
repository and persistence-mapping boundary were not part of this task. BST-VAL-0022 moved DRAFT→READY after its sole
implementation input and accepted ADRs were verified; its JIT owner qualification dependencies remain open. Positions
023–025, BST-BGD-0011, BST-NTF-0008 and BST-WGT-0010, were also READY by their dependency graph but had stale DRAFT
statuses and blocker text naming the already-delivered APP-0001/0002/0003 outputs. The producer evidence, accepted
CON-M14/15/16 contracts and listed ADR decisions were verified; the stale blockers were cleared and all three records
are now READY with validation still NOT_RUN. They are independent BATCH-006 members and retain the canonical position
order. At that checkpoint, position 023 was next; positions 024 and 025 were also READY.

Position 023, [BST-BGD-0011](tasks-234-273.md#bst-bgd-0011), is now IMPLEMENTED/BLOCKED. It delivers immutable M14
trigger, completion, refresh-selection, work-authorization, finite budget/cancellation, keepalive, service-observation
and cellular-restoration values with the exact `BackgroundPort` contract. BSTBGD0011Tests passes 10/10; all four package
suites pass (260 Domain + 1 Workflows + 1 Infrastructure + 1 WidgetShared = 263 tests). Generic unsigned iOS and
Simulator builds plus ByStoreLocal app-hosted build-for-testing pass. No compatible Simulator runtime is installed, so
runtime tests were not run. Mandatory T08/T13/T14 owner integration remains BLOCKED; no scheduler, refresh effect,
persistence, notification, widget, UI, cellular cleanup or physical-device behavior is claimed. Ten direct-consumer
dependency outputs are verified and their pending counts each fell by one; BST-BGD-0001 remains pending its owner
repository/persistence mapping boundary. The next canonical READY task is position
024, [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008).

Position 024, [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008), is IMPLEMENTED/BLOCKED. It delivers the exact CON-M15
`NotificationsPort`, immutable scoped authorization/event/projection/schedule/interaction values, redacted typed
receipts and independent delivery evidence. Twelve focused tests and all four package suites (275 tests) pass. Generic
unsigned iOS/Simulator builds and app-hosted Simulator build-for-testing pass. No Simulator runtime is installed, so
runtime execution is BLOCKED. T13/T14/T15 owner/security integration and G11/G12 OS/runtime qualification remain open;
no notification service, persistence, app routing, widget, presentation or device behavior is claimed. All nine direct
consumers now have their exact Domain inputs and each pending implementation count fell by one; BST-NTF-0001 remains
DRAFT with three separate M17 persistence dependencies. The next canonical READY task is position
025, [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010).

Position 025, [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010), remains IMPLEMENTED/BLOCKED. The corrective pass fixed two
validation gaps: `WidgetProjection.validateForPublication` now rejects `generatedAt` later than its caller-supplied
validation time with `staleGeneration`, while an expired projection retains `deadlineExceeded`;
`AppActionEnvelope.validate` now confirms the current projection still supports the navigation action. Two focused tests
were added; BSTWGT0010Tests passes 16/16 and all four package suites pass (288 Domain + 1 Workflows + 1 Infrastructure +
1 WidgetShared = 291 tests). Generic unsigned iOS and Simulator builds pass. App-hosted Simulator `build-for-testing`
passes with the validation-only override `ENABLE_DEBUG_DYLIB=NO`; the default YES setting fails to link because Xcode
emits `ByStore.debug.dylib` while `TEST_HOST` expects `ByStore.app/ByStore`. No project setting was changed. The test
build warns that XCTest 17.0 is newer than the iOS 15.0 deployment target, and generic destinations emit a missing
`operatingSystemVersion` placeholder warning. `python3 scripts/tools.py --check --json` passes all 69 checks and
`git diff --check` passes. No compatible Simulator runtime is installed. T14/T15/G12 integration, persistence/security,
WidgetKit and OS qualification remain BLOCKED; no App Group persistence, widget adapter, timeline, intent execution or
device behavior is claimed. Nine direct consumers retain their evidence and one fewer pending implementation input each;
their other prerequisites remain open. The next canonical READY task is position
026, [BST-DEV-0002](tasks-158-196.md#bst-dev-0002).

| Domain | Tasks | Primary responsibility          |
|--------|-------|---------------------------------|
| APP    | 36    | M01 — Application shell         |
| CFG    | 27    | M02 — Configuration             |
| ACC    | 13    | M03 — Accounts                  |
| ANI    | 12    | M04 — Anisette                  |
| POR    | 8     | M05 — Developer Portal          |
| IDN    | 17    | M06 — Signing identities        |
| PRV    | 10    | M07 — Provisioning              |
| ART    | 23    | M08 — Artifacts and signing     |
| CAT    | 18    | M09 — Sources and catalog       |
| DEV    | 37    | M10 — Device connectivity       |
| OPS    | 25    | M11 — Application operations    |
| BAK    | 19    | M12 — Backup and recovery       |
| JIT    | 8     | M13 — Developer tools           |
| BGD    | 11    | M14 — Background execution      |
| NTF    | 8     | M15 — Notifications             |
| WGT    | 10    | M16 — Widgets                   |
| PST    | 10    | M17 — Persistence and security  |
| DIA    | 16    | M18 — Diagnostics               |
| VAL    | 44    | M01 — Qualification and release |

## Canonical execution sequence

Use the position column for sequential planning. The pending-input count includes direct implementation
predecessors whose recorded implementation is undelivered. Zero means the graph has no outstanding producer
for this task. Check the recorded scope, exact output and local evidence before treating a task as READY.

<!-- BEGIN ROADMAP SEQUENCE -->

Position 026, [BST-DEV-0002](tasks-158-196.md#bst-dev-0002), is IMPLEMENTED/BLOCKED. The exact pinned 485-file IDevice
source, independent arm64 iOS15 device and Simulator static archives, generated headers,
toolchain/lock/feature/runtime-versus-build dependency receipts, member platform/minOS/symbol inventories and strict C
ABI compile/link probes are recorded. Both artifacts reproduce to the same SHA256 across separate output roots: device
531a77412e319267a8d4cea429465b726e01ac40672aab24218907a1a4142924 and Simulator
17816bf46762dbd1aac0e2d7e0188f94779bda13903b5ec6cc5411cdf090f4fd. All four Swift package suites pass (291 total); pinned
Rust builds emitted 11 upstream idevice dead-code warnings and one FFI unused-import warning, with no source fixes;
generic unsigned iOS, generic Simulator and app-hosted Simulator build-for-testing pass. Xcode reports
generic-destination operatingSystemVersion placeholder warnings and XCTest 17.0 versus the iOS15 target warnings. No
Simulator runtime or physical-device route is available, so no runtime/device effects were tested. T07/T08/T09 native
owner, install and profile qualification and DG-002/003/004/005/009/010 release gates remain BLOCKED; the baseline is
for controlled local evaluation only and is not approved for release. Four implementation consumers had their pending
input count reduced by one; four validation consumers now record baseline-only evidence without changing their
Position 027, [BST-DEV-0003](tasks-158-196.md#bst-dev-0003), is IMPLEMENTED/BLOCKED. Its corrective review makes the raw native return explicit as `rawResult`; effective outcomes preserve it but cannot confirm an effect. Cancellation, deadline, stale completion and potentially mutating calls require reconciliation unless the call is explicitly read-only. Duplicate resource-owner identity is rejected without cleanup or membership change. BSTDEV0003Tests passes 29/29; all four package suites pass (320 tests: Domain 288, Workflows 1, Infrastructure 30, WidgetShared 1). Generic unsigned iOS and Simulator builds and app-hosted Simulator `build-for-testing` exit 0; the test-bundle link warns XCTest 17.0 exceeds iOS 15.0. No compatible Simulator runtime is installed. `python3 scripts/tools.py --check --json` reports 67/69 because this host is macOS 27.2.1/build 26B131 while the recorded pin is 27.2/build 26B123; the other 67 checks pass. T07 native ABI/sanitizer, T08 install/journal and T09 refresh/readback qualification remain BLOCKED; no native ABI or device effect was exercised. The 27 direct consumer evidence records reflect the corrected behavior; dependency counts and task ordering are unchanged. The next canonical READY task is position 028, [BST-DEV-0029](tasks-158-196.md#bst-dev-0029).

Position 028, [BST-DEV-0029](tasks-158-196.md#bst-dev-0029), is IMPLEMENTED/BLOCKED. The exact pinned RemotePairingKit source was staged with reviewed adaptations for strict structure-aware pairing JSON and duplicate-key rejection, plus required `response._1.handshake._0` ACK-path validation without an invented leaf value or correlation rule, expected-peer-key-bound Pair-Verify, strict State4/State6 proof, explicit enrollment consent, no verify-to-setup fallback, last-good pairing-record preservation and bounded receive deadlines. The focused suite passes 2/2 with 335 ASan/UBSan native assertions; the ACK regressions reject empty/malformed responses and prove failure occurs before Pair-Verify State 1, result publication or session-key exposure, including a complete synthetic fixture-only SRP Pair-Setup through State 6; all four Swift packages pass (322 tests). Generic ByStoreLocal iOS and Simulator app-target builds and app-hosted Simulator build-for-testing exit 0; those builds do not include/link RPK. The native C++17 sanitizer harness compiles and links the RPK implementation, while the default CMake command builds its static library but fails the CLI link on omitted TCP/RSD implementation units. No Simulator runtime is installed. The tools checker reports 67/69 solely for the host macOS pin mismatch (expected 27.2/26B123; observed 27.2.1/26B131). T07 native ABI/lifetime/device, T08 install/journal, T09 refresh and DG-001–010 release qualification remain BLOCKED; shared NativeBlockingExecutor cancellation/drain cases pass, but RPK-specific cancellation-to-result integration is unqualified. No production M10 integration, live peer or redistribution approval is claimed. Its direct consumer BST-DEV-0008 still has three pending implementation inputs. Pinned RPK requires C++17 while Xcode records gnu++14; no iOS RPK target build is claimed. The next canonical READY task remains position 029, [BST-DEV-0030](tasks-158-196.md#bst-dev-0030).

| Position | Task                                          | Batch                               | Title                                                                            | Owner | Implementation | Validation | Pending implementation inputs |
|----------|-----------------------------------------------|-------------------------------------|----------------------------------------------------------------------------------|-------|----------------|------------|-------------------------------|
| 001 x    | [BST-APP-0001](tasks-001-038.md#bst-app-0001) | [BATCH-001](execution.md#batch-001) | Create the independent app and four-package testable workspace                   | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 002 x    | [BST-APP-0002](tasks-001-038.md#bst-app-0002) | [BATCH-001](execution.md#batch-001) | Introduce distinct identity and frozen-context values                            | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 003 x    | [BST-APP-0003](tasks-001-038.md#bst-app-0003) | [BATCH-001](execution.md#batch-001) | Implement typed failures, deadlines and interaction decisions                    | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 004 x    | [BST-OPS-0001](tasks-197-233.md#bst-ops-0001) | [BATCH-001](execution.md#batch-001) | Implement the complete operation reducer and effect model                        | M11   | IMPLEMENTED    | BLOCKED    | 0                             |
| 005 x    | [BST-APP-0004](tasks-001-038.md#bst-app-0004) | [BATCH-001](execution.md#batch-001) | Wire deterministic fixtures and fault-injection test plans                       | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 006 x    | [BST-VAL-0002](tasks-274-313.md#bst-val-0002) | [BATCH-002](execution.md#batch-002) | Qualify exact copied/adapted grants and notices                                  | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 007 x    | [BST-VAL-0008](tasks-314-351.md#bst-val-0008) | [BATCH-002](execution.md#batch-002) | Inventory planned assets, external apps and IPA handling                         | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 008 x    | [BST-VAL-0009](tasks-314-351.md#bst-val-0009) | [BATCH-002](execution.md#batch-002) | Inventory and pin build tooling and generated inputs                             | M17   | IMPLEMENTED    | BLOCKED    | 0                             |
| 009 x    | [BST-APP-0031](tasks-001-038.md#bst-app-0031) | [BATCH-003](execution.md#batch-003) | Implement AppShell public values and ports                                       | M01   | IMPLEMENTED    | BLOCKED    | 0                             |
| 010 x    | [BST-PST-0010](tasks-274-313.md#bst-pst-0010) | [BATCH-003](execution.md#batch-003) | Publish shared protected input, reference and export lease values                | M17   | IMPLEMENTED    | PASS       | 0                             |
| 011 x    | [BST-ACC-0012](tasks-039-079.md#bst-acc-0012) | [BATCH-003](execution.md#batch-003) | Implement Accounts public values and ports                                       | M03   | IMPLEMENTED    | PASS       | 0                             |
| 012 x    | [BST-ANI-0012](tasks-080-119.md#bst-ani-0012) | [BATCH-003](execution.md#batch-003) | Implement Anisette public values and ports                                       | M04   | IMPLEMENTED    | BLOCKED    | 0                             |
| 013 x    | [BST-POR-0007](tasks-080-119.md#bst-por-0007) | [BATCH-004](execution.md#batch-004) | Implement Portal public values and ports                                         | M05   | IMPLEMENTED    | BLOCKED    | 0                             |
| 014 x    | [BST-IDN-0017](tasks-080-119.md#bst-idn-0017) | [BATCH-004](execution.md#batch-004) | Implement Identities public values and ports                                     | M06   | IMPLEMENTED    | BLOCKED    | 0                             |
| 015 x    | [BST-PRV-0010](tasks-120-157.md#bst-prv-0010) | [BATCH-004](execution.md#batch-004) | Implement Provisioning public values and ports                                   | M07   | IMPLEMENTED    | BLOCKED    | 0                             |
| 016 x    | [BST-ART-0022](tasks-120-157.md#bst-art-0022) | [BATCH-004](execution.md#batch-004) | Implement Artifacts public values and ports                                      | M08   | IMPLEMENTED    | BLOCKED    | 0                             |
| 017 x    | [BST-CFG-0027](tasks-039-079.md#bst-cfg-0027) | [BATCH-004](execution.md#batch-004) | Implement Configuration public values and ports                                  | M02   | IMPLEMENTED    | BLOCKED    | 0                             |
| 018 x    | [BST-CAT-0018](tasks-158-196.md#bst-cat-0018) | [BATCH-005](execution.md#batch-005) | Implement Catalog public values and ports                                        | M09   | IMPLEMENTED    | BLOCKED    | 0                             |
| 019 x    | [BST-DEV-0028](tasks-158-196.md#bst-dev-0028) | [BATCH-005](execution.md#batch-005) | Implement DeviceConnectivity public values and ports                             | M10   | IMPLEMENTED    | BLOCKED    | 0                             |
| 020 x    | [BST-OPS-0025](tasks-197-233.md#bst-ops-0025) | [BATCH-005](execution.md#batch-005) | Implement AppManagement public values and ports                                  | M11   | IMPLEMENTED    | BLOCKED    | 0                             |
| 021 x    | [BST-BAK-0019](tasks-234-273.md#bst-bak-0019) | [BATCH-005](execution.md#batch-005) | Implement Backups public values and ports                                        | M12   | IMPLEMENTED    | BLOCKED    | 0                             |
| 022 x    | [BST-JIT-0008](tasks-234-273.md#bst-jit-0008) | [BATCH-006](execution.md#batch-006) | Implement DeveloperTools public values and ports                                 | M13   | IMPLEMENTED    | BLOCKED    | 0                             |
| 023 x    | [BST-BGD-0011](tasks-234-273.md#bst-bgd-0011) | [BATCH-006](execution.md#batch-006) | Implement Background public values and ports                                     | M14   | IMPLEMENTED    | BLOCKED    | 0                             |
| 024 x    | [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008) | [BATCH-006](execution.md#batch-006) | Implement Notifications public values and ports                                  | M15   | IMPLEMENTED    | BLOCKED    | 0                             |
| 025 x    | [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010) | [BATCH-006](execution.md#batch-006) | Implement WidgetBridge public values and ports                                   | M16   | IMPLEMENTED    | BLOCKED    | 0                             |
| 026 x    | [BST-DEV-0002](tasks-158-196.md#bst-dev-0002) | [BATCH-008](execution.md#batch-008) | Qualify and build iOS15 IDevice artifacts                                        | M10   | IMPLEMENTED    | BLOCKED    | 0                             |
| 027 x    | [BST-DEV-0003](tasks-158-196.md#bst-dev-0003) | [BATCH-008](execution.md#batch-008) | Implement allocator-aware native owners and serial blocking execution            | M10   | IMPLEMENTED    | BLOCKED    | 0                             |
| 028 x    | [BST-DEV-0029](tasks-158-196.md#bst-dev-0029) | [BATCH-009](execution.md#batch-009) | Repair RPK peer proof and pair-state completion                                  | M10   | IMPLEMENTED    | BLOCKED    | 0                             |
| 029      | [BST-DEV-0030](tasks-158-196.md#bst-dev-0030) | [BATCH-009](execution.md#batch-009) | Bound RPK packet, RSD and service parsing                                        | M10   | READY          | NOT_RUN    | 0                             |
| 030      | [BST-DEV-0031](tasks-158-196.md#bst-dev-0031) | [BATCH-009](execution.md#batch-009) | Repair RPK TLS negotiation, ABI errors and reader shutdown                       | M10   | READY          | NOT_RUN    | 0                             |
| 031      | [BST-DEV-0032](tasks-158-196.md#bst-dev-0032) | [BATCH-009](execution.md#batch-009) | Repair C backend peer trust and strict service completion                        | M10   | READY          | NOT_RUN    | 0                             |
| 032      | [BST-ANI-0003](tasks-039-079.md#bst-ani-0003) | [BATCH-010](execution.md#batch-010) | Investigate local emulator capability and GPL combination evidence               | M04   | READY          | NOT_RUN    | 0                             |
| 033      | [BST-ANI-0005](tasks-080-119.md#bst-ani-0005) | [BATCH-010](execution.md#batch-010) | Investigate ADI provenance and use rights                                        | M04   | READY          | NOT_RUN    | 0                             |
| 034      | [BST-VAL-0001](tasks-274-313.md#bst-val-0001) | [BATCH-011](execution.md#batch-011) | Record final source/license and release profile                                  | M01   | BLOCKED        | BLOCKED    | 0                             |
| 035      | [BST-VAL-0006](tasks-274-313.md#bst-val-0006) | [BATCH-011](execution.md#batch-011) | Qualify ADI rights and integrity evidence per mode                               | M01   | BLOCKED        | BLOCKED    | 0                             |
| 036      | [BST-PST-0009](tasks-274-313.md#bst-pst-0009) | [BATCH-012](execution.md#batch-012) | Implement PersistenceSecurity public values and ports                            | M17   | READY          | NOT_RUN    | 0                             |
| 037      | [BST-DIA-0016](tasks-274-313.md#bst-dia-0016) | [BATCH-012](execution.md#batch-012) | Implement Diagnostics public values and ports                                    | M18   | READY          | NOT_RUN    | 0                             |
| 038      | [BST-PST-0001](tasks-274-313.md#bst-pst-0001) | [BATCH-007](execution.md#batch-007) | Open a private independent versioned Core Data store                             | M17   | BLOCKED        | BLOCKED    | 1                             |
| 039      | [BST-PST-0002](tasks-274-313.md#bst-pst-0002) | [BATCH-007](execution.md#batch-007) | Implement scoped system Security vault and borrow leases                         | M17   | DRAFT          | NOT_RUN    | 1                             |
| 040      | [BST-PST-0003](tasks-274-313.md#bst-pst-0003) | [BATCH-007](execution.md#batch-007) | Implement protected roots, file scopes and atomic promotion                      | M17   | DRAFT          | NOT_RUN    | 1                             |
| 041      | [BST-PST-0004](tasks-274-313.md#bst-pst-0004) | [BATCH-013](execution.md#batch-013) | Persist deduplication, locks and write-ahead effect receipts                     | M17   | DRAFT          | NOT_RUN    | 2                             |
| 042      | [BST-PST-0005](tasks-274-313.md#bst-pst-0005) | [BATCH-014](execution.md#batch-014) | Publish committed events with replay and acknowledgement                         | M17   | DRAFT          | NOT_RUN    | 1                             |
| 043      | [BST-PST-0006](tasks-274-313.md#bst-pst-0006) | [BATCH-014](execution.md#batch-014) | Migrate independent schema and recover staged vault/file references              | M17   | DRAFT          | NOT_RUN    | 4                             |
| 044      | [BST-CFG-0001](tasks-001-038.md#bst-cfg-0001) | [BATCH-015](execution.md#batch-015) | Implement typed CFG-v1 schemas and accepted default overrides                    | M02   | READY          | NOT_RUN    | 0                             |
| 045      | [BST-CFG-0003](tasks-039-079.md#bst-cfg-0003) | [BATCH-015](execution.md#batch-015) | Implement Configuration owner repository and lifecycle                           | M02   | DRAFT          | NOT_RUN    | 3                             |
| 046      | [BST-CFG-0002](tasks-001-038.md#bst-cfg-0002) | [BATCH-016](execution.md#batch-016) | Apply scoped configuration change plans with drain and reprobe                   | M02   | DRAFT          | NOT_RUN    | 3                             |
| 047      | [BST-CFG-0025](tasks-039-079.md#bst-cfg-0025) | [BATCH-016](execution.md#batch-016) | Unconsumed compatibility settings                                                | M02   | DRAFT          | BLOCKED    | 2                             |
| 048      | [BST-CFG-0026](tasks-039-079.md#bst-cfg-0026) | [BATCH-016](execution.md#batch-016) | Configuration editor presentation modes                                          | M02   | DRAFT          | BLOCKED    | 2                             |
| 049      | [BST-CFG-0004](tasks-039-079.md#bst-cfg-0004) | [BATCH-017](execution.md#batch-017) | Implement m01 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 050      | [BST-CFG-0005](tasks-039-079.md#bst-cfg-0005) | [BATCH-017](execution.md#batch-017) | Implement m03 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 051      | [BST-CFG-0006](tasks-039-079.md#bst-cfg-0006) | [BATCH-017](execution.md#batch-017) | Implement provider setting schema, migration and owner delivery                  | M02   | DRAFT          | NOT_RUN    | 2                             |
| 052      | [BST-CFG-0007](tasks-039-079.md#bst-cfg-0007) | [BATCH-017](execution.md#batch-017) | Implement m13 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 053      | [BST-CFG-0008](tasks-039-079.md#bst-cfg-0008) | [BATCH-018](execution.md#batch-018) | Implement m14 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 054      | [BST-CFG-0009](tasks-039-079.md#bst-cfg-0009) | [BATCH-018](execution.md#batch-018) | Implement m10 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 055      | [BST-CFG-0010](tasks-039-079.md#bst-cfg-0010) | [BATCH-018](execution.md#batch-018) | Implement m11 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 056      | [BST-CFG-0011](tasks-039-079.md#bst-cfg-0011) | [BATCH-018](execution.md#batch-018) | Implement m12 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 057      | [BST-CFG-0012](tasks-039-079.md#bst-cfg-0012) | [BATCH-019](execution.md#batch-019) | Implement m18 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 058      | [BST-CFG-0013](tasks-039-079.md#bst-cfg-0013) | [BATCH-019](execution.md#batch-019) | Implement m05 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 059      | [BST-CFG-0014](tasks-039-079.md#bst-cfg-0014) | [BATCH-019](execution.md#batch-019) | Implement m09 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 060      | [BST-CFG-0015](tasks-039-079.md#bst-cfg-0015) | [BATCH-019](execution.md#batch-019) | Implement m08 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 061      | [BST-CFG-0016](tasks-039-079.md#bst-cfg-0016) | [BATCH-020](execution.md#batch-020) | Implement m07 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 062      | [BST-CFG-0017](tasks-039-079.md#bst-cfg-0017) | [BATCH-020](execution.md#batch-020) | Implement m06 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 063      | [BST-CFG-0018](tasks-039-079.md#bst-cfg-0018) | [BATCH-020](execution.md#batch-020) | Implement m17 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 064      | [BST-CFG-0019](tasks-039-079.md#bst-cfg-0019) | [BATCH-020](execution.md#batch-020) | Implement m15 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 065      | [BST-CFG-0020](tasks-039-079.md#bst-cfg-0020) | [BATCH-021](execution.md#batch-021) | Implement appleheaders setting schema, migration and owner delivery              | M02   | DRAFT          | NOT_RUN    | 2                             |
| 066      | [BST-CFG-0021](tasks-039-079.md#bst-cfg-0021) | [BATCH-021](execution.md#batch-021) | Implement m16 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    | 2                             |
| 067      | [BST-CFG-0022](tasks-039-079.md#bst-cfg-0022) | [BATCH-021](execution.md#batch-021) | Implement logging setting schema, migration and owner delivery                   | M02   | DRAFT          | NOT_RUN    | 2                             |
| 068      | [BST-CFG-0023](tasks-039-079.md#bst-cfg-0023) | [BATCH-021](execution.md#batch-021) | Implement session setting schema, migration and owner delivery                   | M02   | DRAFT          | NOT_RUN    | 2                             |
| 069      | [BST-APP-0005](tasks-001-038.md#bst-app-0005) | [BATCH-022](execution.md#batch-022) | Compose scoped services and committed-event consumers                            | M01   | DRAFT          | NOT_RUN    | 0                             |
| 070      | [BST-APP-0006](tasks-001-038.md#bst-app-0006) | [BATCH-022](execution.md#batch-022) | Implement Application shell owner repository and lifecycle                       | M01   | DRAFT          | NOT_RUN    | 3                             |
| 071      | [BST-APP-0015](tasks-001-038.md#bst-app-0015) | [BATCH-023](execution.md#batch-023) | Build independent navigation and decision presentation                           | M01   | DRAFT          | NOT_RUN    | 1                             |
| 072      | [BST-APP-0016](tasks-001-038.md#bst-app-0016) | [BATCH-023](execution.md#batch-023) | Present account, challenge, repair and team workflows                            | M01   | DRAFT          | NOT_RUN    | 1                             |
| 073      | [BST-APP-0017](tasks-001-038.md#bst-app-0017) | [BATCH-023](execution.md#batch-023) | Present provider consent, registry and configuration editors                     | M01   | DRAFT          | NOT_RUN    | 1                             |
| 074      | [BST-APP-0018](tasks-001-038.md#bst-app-0018) | [BATCH-023](execution.md#batch-023) | Present certificates, keys and protected import/export                           | M01   | DRAFT          | NOT_RUN    | 1                             |
| 075      | [BST-APP-0019](tasks-001-038.md#bst-app-0019) | [BATCH-024](execution.md#batch-024) | Present Developer Portal resource tools                                          | M01   | DRAFT          | NOT_RUN    | 1                             |
| 076      | [BST-APP-0020](tasks-001-038.md#bst-app-0020) | [BATCH-024](execution.md#batch-024) | Present browse, search, categories and featured releases                         | M01   | DRAFT          | NOT_RUN    | 1                             |
| 077      | [BST-APP-0021](tasks-001-038.md#bst-app-0021) | [BATCH-024](execution.md#batch-024) | Present screenshots, release notes, news and outbound links                      | M01   | DRAFT          | NOT_RUN    | 1                             |
| 078      | [BST-APP-0022](tasks-001-038.md#bst-app-0022) | [BATCH-024](execution.md#batch-024) | Present installed slots, updates and operation outcomes                          | M01   | DRAFT          | NOT_RUN    | 1                             |
| 079      | [BST-APP-0007](tasks-001-038.md#bst-app-0007) | [BATCH-025](execution.md#batch-025) | First-launch identity hygiene                                                    | M01   | DRAFT          | BLOCKED    | 3                             |
| 080      | [BST-APP-0008](tasks-001-038.md#bst-app-0008) | [BATCH-025](execution.md#batch-025) | Boot dependency initialization                                                   | M01   | DRAFT          | BLOCKED    | 4                             |
| 081      | [BST-APP-0009](tasks-001-038.md#bst-app-0009) | [BATCH-025](execution.md#batch-025) | Onboarding pages and replay                                                      | M01   | DRAFT          | BLOCKED    | 3                             |
| 082      | [BST-APP-0010](tasks-001-038.md#bst-app-0010) | [BATCH-025](execution.md#batch-025) | Deep-link installation                                                           | M01   | DRAFT          | BLOCKED    | 3                             |
| 083      | [BST-APP-0023](tasks-001-038.md#bst-app-0023) | [BATCH-026](execution.md#batch-026) | Present per-bundle customization and profile editors                             | M01   | DRAFT          | NOT_RUN    | 1                             |
| 084      | [BST-APP-0024](tasks-001-038.md#bst-app-0024) | [BATCH-026](execution.md#batch-026) | Present pairing, route and backend readiness tools                               | M01   | DRAFT          | NOT_RUN    | 1                             |
| 085      | [BST-APP-0025](tasks-001-038.md#bst-app-0025) | [BATCH-026](execution.md#batch-026) | Present backup/restore, activation and transfer recovery                         | M01   | DRAFT          | NOT_RUN    | 1                             |
| 086      | [BST-APP-0026](tasks-001-038.md#bst-app-0026) | [BATCH-026](execution.md#batch-026) | Present JIT, DDI and server diagnostics                                          | M01   | DRAFT          | NOT_RUN    | 1                             |
| 087      | [BST-APP-0011](tasks-001-038.md#bst-app-0011) | [BATCH-027](execution.md#batch-027) | View app and shortcut donation                                                   | M01   | DRAFT          | BLOCKED    | 3                             |
| 088      | [BST-APP-0012](tasks-001-038.md#bst-app-0012) | [BATCH-027](execution.md#batch-027) | Themes and alternate byStore icon                                                | M01   | DRAFT          | BLOCKED    | 2                             |
| 089      | [BST-APP-0013](tasks-001-038.md#bst-app-0013) | [BATCH-027](execution.md#batch-027) | Support, feedback and licenses                                                   | M01   | DRAFT          | BLOCKED    | 1                             |
| 090      | [BST-APP-0014](tasks-001-038.md#bst-app-0014) | [BATCH-027](execution.md#batch-027) | Build variants and entitlements                                                  | M01   | DRAFT          | BLOCKED    | 0                             |
| 091      | [BST-APP-0027](tasks-001-038.md#bst-app-0027) | [BATCH-028](execution.md#batch-028) | Present typed settings, compatibility and personalization                        | M01   | DRAFT          | NOT_RUN    | 2                             |
| 092      | [BST-APP-0028](tasks-001-038.md#bst-app-0028) | [BATCH-028](execution.md#batch-028) | Present health, logs, resources and scoped maintenance                           | M01   | DRAFT          | NOT_RUN    | 3                             |
| 093      | [BST-APP-0029](tasks-001-038.md#bst-app-0029) | [BATCH-028](execution.md#batch-028) | Qualify independent UI accessibility and localization                            | M01   | DRAFT          | NOT_RUN    | 2                             |
| 094      | [BST-PST-0007](tasks-274-313.md#bst-pst-0007) | [BATCH-029](execution.md#batch-029) | Keychain maintenance                                                             | M17   | DRAFT          | BLOCKED    | 4                             |
| 095      | [BST-PST-0008](tasks-274-313.md#bst-pst-0008) | [BATCH-029](execution.md#batch-029) | Persistent migrations and shared state                                           | M17   | DRAFT          | BLOCKED    | 4                             |
| 096      | [BST-VAL-0011](tasks-314-351.md#bst-val-0011) | [BATCH-030](execution.md#batch-030) | Pure domain and operation invariants                                             | M01   | DRAFT          | NOT_RUN    | 2                             |
| 097      | [BST-VAL-0026](tasks-314-351.md#bst-val-0026) | [BATCH-030](execution.md#batch-030) | Build, target and release compliance regressions                                 | M01   | DRAFT          | NOT_RUN    | 1                             |
| 098      | [BST-ACC-0001](tasks-039-079.md#bst-acc-0001) | [BATCH-031](execution.md#batch-031) | Implement Accounts owner repository and lifecycle                                | M03   | DRAFT          | NOT_RUN    | 4                             |
| 099      | [BST-ACC-0008](tasks-039-079.md#bst-acc-0008) | [BATCH-032](execution.md#batch-032) | Account switching                                                                | M03   | DRAFT          | BLOCKED    | 4                             |
| 100      | [BST-ACC-0009](tasks-039-079.md#bst-acc-0009) | [BATCH-032](execution.md#batch-032) | Logout retention                                                                 | M03   | DRAFT          | BLOCKED    | 4                             |
| 101      | [BST-ACC-0010](tasks-039-079.md#bst-acc-0010) | [BATCH-032](execution.md#batch-032) | Apple client header customization                                                | M03   | DRAFT          | BLOCKED    | 3                             |
| 102      | [BST-ANI-0001](tasks-039-079.md#bst-ani-0001) | [BATCH-033](execution.md#batch-033) | Implement Anisette owner repository and lifecycle                                | M04   | DRAFT          | NOT_RUN    | 4                             |
| 103      | [BST-ANI-0009](tasks-080-119.md#bst-ani-0009) | [BATCH-034](execution.md#batch-034) | Anisette registry and offline list                                               | M04   | DRAFT          | BLOCKED    | 3                             |
| 104      | [BST-ANI-0010](tasks-080-119.md#bst-ani-0010) | [BATCH-034](execution.md#batch-034) | Anisette header customization                                                    | M04   | DRAFT          | BLOCKED    | 3                             |
| 105      | [BST-ANI-0011](tasks-080-119.md#bst-ani-0011) | [BATCH-034](execution.md#batch-034) | ADI reset and retention                                                          | M04   | DRAFT          | BLOCKED    | 3                             |
| 106      | [BST-ANI-0002](tasks-039-079.md#bst-ani-0002) | [BATCH-035](execution.md#batch-035) | Separate remote Anisette models/client from unconditional native products        | M04   | DRAFT          | NOT_RUN    | 1                             |
| 107      | [BST-ANI-0004](tasks-080-119.md#bst-ani-0004) | [BATCH-035](execution.md#batch-035) | Build and qualify the legally selected iOS15 emulator path                       | M04   | BLOCKED        | BLOCKED    | 1                             |
| 108      | [BST-DEV-0001](tasks-158-196.md#bst-dev-0001) | [BATCH-036](execution.md#batch-036) | Implement Device connectivity owner repository and lifecycle                     | M10   | DRAFT          | NOT_RUN    | 4                             |
| 109      | [BST-DEV-0011](tasks-158-196.md#bst-dev-0011) | [BATCH-037](execution.md#batch-037) | Pairing file import                                                              | M10   | DRAFT          | BLOCKED    | 3                             |
| 110      | [BST-DEV-0012](tasks-158-196.md#bst-dev-0012) | [BATCH-037](execution.md#batch-037) | Pairing protocol selection                                                       | M10   | DRAFT          | BLOCKED    | 3                             |
| 111      | [BST-DEV-0014](tasks-158-196.md#bst-dev-0014) | [BATCH-037](execution.md#batch-037) | Wireless pairing client                                                          | M10   | DRAFT          | BLOCKED    | 2                             |
| 112      | [BST-DEV-0015](tasks-158-196.md#bst-dev-0015) | [BATCH-037](execution.md#batch-037) | Wireless pairing server                                                          | M10   | DRAFT          | BLOCKED    | 2                             |
| 113      | [BST-DEV-0013](tasks-158-196.md#bst-dev-0013) | [BATCH-038](execution.md#batch-038) | Pairing inspection, edit and removal                                             | M10   | DRAFT          | BLOCKED    | 3                             |
| 114      | [BST-DEV-0016](tasks-158-196.md#bst-dev-0016) | [BATCH-038](execution.md#batch-038) | Bonjour service discovery                                                        | M10   | DRAFT          | BLOCKED    | 2                             |
| 115      | [BST-DEV-0018](tasks-158-196.md#bst-dev-0018) | [BATCH-038](execution.md#batch-038) | Device readiness                                                                 | M10   | DRAFT          | BLOCKED    | 2                             |
| 116      | [BST-DEV-0020](tasks-158-196.md#bst-dev-0020) | [BATCH-038](execution.md#batch-038) | Local route override                                                             | M10   | DRAFT          | BLOCKED    | 3                             |
| 117      | [BST-DEV-0004](tasks-158-196.md#bst-dev-0004) | [BATCH-039](execution.md#batch-039) | Repair IDevice Lockdown and RP peer authentication                               | M10   | READY          | NOT_RUN    | 0                             |
| 118      | [BST-DEV-0005](tasks-158-196.md#bst-dev-0005) | [BATCH-039](execution.md#batch-039) | Expose installed-app and profile readback through exact FFI                      | M10   | DRAFT          | NOT_RUN    | 1                             |
| 119      | [BST-DEV-0008](tasks-158-196.md#bst-dev-0008) | [BATCH-039](execution.md#batch-039) | Repair and qualify RemotePairingKit native path                                  | M10   | DRAFT          | NOT_RUN    | 3                             |
| 120      | [BST-DEV-0009](tasks-158-196.md#bst-dev-0009) | [BATCH-039](execution.md#batch-039) | Repair and qualify optional EMProxy product                                      | M10   | DRAFT          | NOT_RUN    | 1                             |
| 121      | [BST-DEV-0017](tasks-158-196.md#bst-dev-0017) | [BATCH-040](execution.md#batch-040) | Device identity lookup                                                           | M10   | DRAFT          | BLOCKED    | 3                             |
| 122      | [BST-DEV-0019](tasks-158-196.md#bst-dev-0019) | [BATCH-040](execution.md#batch-040) | External LocalDevVPN setup                                                       | M10   | DRAFT          | BLOCKED    | 3                             |
| 123      | [BST-DEV-0021](tasks-158-196.md#bst-dev-0021) | [BATCH-040](execution.md#batch-040) | Remote-server mode                                                               | M10   | DRAFT          | BLOCKED    | 3                             |
| 124      | [BST-DEV-0022](tasks-158-196.md#bst-dev-0022) | [BATCH-040](execution.md#batch-040) | RP port override and retry                                                       | M10   | DRAFT          | BLOCKED    | 2                             |
| 125      | [BST-DEV-0024](tasks-158-196.md#bst-dev-0024) | [BATCH-041](execution.md#batch-041) | EMProxy WireGuard compatibility                                                  | M10   | DRAFT          | BLOCKED    | 3                             |
| 126      | [BST-DEV-0025](tasks-158-196.md#bst-dev-0025) | [BATCH-041](execution.md#batch-041) | Readiness recovery and reconnect                                                 | M10   | DRAFT          | BLOCKED    | 3                             |
| 127      | [BST-DEV-0026](tasks-158-196.md#bst-dev-0026) | [BATCH-041](execution.md#batch-041) | AFC artifact upload                                                              | M10   | DRAFT          | BLOCKED    | 2                             |
| 128      | [BST-DEV-0035](tasks-197-233.md#bst-dev-0035) | [BATCH-041](execution.md#batch-041) | Implement scoped app-container service capabilities                              | M10   | DRAFT          | NOT_RUN    | 2                             |
| 129      | [BST-IDN-0001](tasks-080-119.md#bst-idn-0001) | [BATCH-042](execution.md#batch-042) | Implement Signing identities owner repository and lifecycle                      | M06   | DRAFT          | NOT_RUN    | 4                             |
| 130      | [BST-IDN-0005](tasks-080-119.md#bst-idn-0005) | [BATCH-043](execution.md#batch-043) | Certificate discovery                                                            | M06   | DRAFT          | BLOCKED    | 2                             |
| 131      | [BST-IDN-0007](tasks-080-119.md#bst-idn-0007) | [BATCH-043](execution.md#batch-043) | Certificate reuse                                                                | M06   | DRAFT          | BLOCKED    | 2                             |
| 132      | [BST-IDN-0008](tasks-080-119.md#bst-idn-0008) | [BATCH-043](execution.md#batch-043) | Certificate revocation                                                           | M06   | DRAFT          | BLOCKED    | 3                             |
| 133      | [BST-IDN-0009](tasks-080-119.md#bst-idn-0009) | [BATCH-043](execution.md#batch-043) | Certificate expiration/status                                                    | M06   | DRAFT          | BLOCKED    | 2                             |
| 134      | [BST-IDN-0002](tasks-080-119.md#bst-idn-0002) | [BATCH-044](execution.md#batch-044) | Implement protected interoperable PKCS12 import/export                           | M06   | DRAFT          | NOT_RUN    | 1                             |
| 135      | [BST-IDN-0003](tasks-080-119.md#bst-idn-0003) | [BATCH-044](execution.md#batch-044) | Implement authenticated BSTX v1 protected transfer codec                         | M06   | DRAFT          | NOT_RUN    | 1                             |
| 136      | [BST-IDN-0004](tasks-080-119.md#bst-idn-0004) | [BATCH-045](execution.md#batch-045) | Certificate export callback                                                      | M06   | DRAFT          | BLOCKED    | 4                             |
| 137      | [BST-IDN-0010](tasks-080-119.md#bst-idn-0010) | [BATCH-045](execution.md#batch-045) | P12 identity import                                                              | M06   | DRAFT          | BLOCKED    | 3                             |
| 138      | [BST-IDN-0011](tasks-080-119.md#bst-idn-0011) | [BATCH-045](execution.md#batch-045) | P12 identity export                                                              | M06   | DRAFT          | BLOCKED    | 3                             |
| 139      | [BST-IDN-0012](tasks-080-119.md#bst-idn-0012) | [BATCH-045](execution.md#batch-045) | Private key inspection and editing                                               | M06   | DRAFT          | BLOCKED    | 3                             |
| 140      | [BST-DEV-0010](tasks-158-196.md#bst-dev-0010) | [BATCH-046](execution.md#batch-046) | Pairing export callback                                                          | M10   | DRAFT          | BLOCKED    | 3                             |
| 141      | [BST-DEV-0036](tasks-197-233.md#bst-dev-0036) | [BATCH-046](execution.md#batch-046) | Implement bounded device diagnostics and heartbeat leases                        | M10   | DRAFT          | NOT_RUN    | 1                             |
| 142      | [BST-IDN-0013](tasks-080-119.md#bst-idn-0013) | [BATCH-047](execution.md#batch-047) | Signing identity persistence                                                     | M06   | DRAFT          | BLOCKED    | 3                             |
| 143      | [BST-IDN-0015](tasks-080-119.md#bst-idn-0015) | [BATCH-047](execution.md#batch-047) | Embedded identity convention                                                     | M06   | DRAFT          | BLOCKED    | 4                             |
| 144      | [BST-POR-0001](tasks-080-119.md#bst-por-0001) | [BATCH-048](execution.md#batch-048) | Implement Developer Portal owner repository and lifecycle                        | M05   | DRAFT          | NOT_RUN    | 3                             |
| 145      | [BST-PRV-0001](tasks-080-119.md#bst-prv-0001) | [BATCH-049](execution.md#batch-049) | Implement Provisioning owner repository and lifecycle                            | M07   | DRAFT          | NOT_RUN    | 3                             |
| 146      | [BST-ART-0001](tasks-120-157.md#bst-art-0001) | [BATCH-050](execution.md#batch-050) | Implement Artifacts and signing owner repository and lifecycle                   | M08   | DRAFT          | NOT_RUN    | 3                             |
| 147      | [BST-ART-0012](tasks-120-157.md#bst-art-0012) | [BATCH-051](execution.md#batch-051) | Original payload cache                                                           | M08   | DRAFT          | BLOCKED    | 3                             |
| 148      | [BST-ART-0013](tasks-120-157.md#bst-art-0013) | [BATCH-051](execution.md#batch-051) | Per-job staging and cleanup                                                      | M08   | DRAFT          | BLOCKED    | 4                             |
| 149      | [BST-ART-0019](tasks-120-157.md#bst-art-0019) | [BATCH-051](execution.md#batch-051) | Catalog icon and Markdown cache                                                  | M08   | DRAFT          | BLOCKED    | 3                             |
| 150      | [BST-ART-0020](tasks-120-157.md#bst-art-0020) | [BATCH-051](execution.md#batch-051) | Cache maintenance                                                                | M08   | DRAFT          | BLOCKED    | 4                             |
| 151      | [BST-ART-0002](tasks-120-157.md#bst-art-0002) | [BATCH-052](execution.md#batch-052) | Adapt ZIPFoundation with confined streaming archive policy                       | M08   | DRAFT          | NOT_RUN    | 1                             |
| 152      | [BST-ART-0003](tasks-120-157.md#bst-art-0003) | [BATCH-052](execution.md#batch-052) | Repair bounded Mach-O, FAT64 and signature-layout primitives                     | M08   | DRAFT          | NOT_RUN    | 1                             |
| 153      | [BST-ART-0004](tasks-120-157.md#bst-art-0004) | [BATCH-052](execution.md#batch-052) | Repair DER entitlement and designated-requirement encoding                       | M08   | DRAFT          | NOT_RUN    | 1                             |
| 154      | [BST-ART-0007](tasks-120-157.md#bst-art-0007) | [BATCH-053](execution.md#batch-053) | Document and URL import                                                          | M08   | DRAFT          | BLOCKED    | 3                             |
| 155      | [BST-ART-0008](tasks-120-157.md#bst-art-0008) | [BATCH-053](execution.md#batch-053) | IPA and app-directory acquisition                                                | M08   | DRAFT          | BLOCKED    | 3                             |
| 156      | [BST-ART-0009](tasks-120-157.md#bst-art-0009) | [BATCH-053](execution.md#batch-053) | IPA declared dependency download                                                 | M08   | DRAFT          | BLOCKED    | 3                             |
| 157      | [BST-ART-0010](tasks-120-157.md#bst-art-0010) | [BATCH-053](execution.md#batch-053) | Metadata inspection                                                              | M08   | DRAFT          | BLOCKED    | 3                             |
| 158      | [BST-ART-0011](tasks-120-157.md#bst-art-0011) | [BATCH-054](execution.md#batch-054) | Source integrity verification                                                    | M08   | DRAFT          | BLOCKED    | 3                             |
| 159      | [BST-ART-0014](tasks-120-157.md#bst-art-0014) | [BATCH-054](execution.md#batch-054) | Info.plist customization                                                         | M08   | DRAFT          | BLOCKED    | 3                             |
| 160      | [BST-ART-0015](tasks-120-157.md#bst-art-0015) | [BATCH-054](execution.md#batch-054) | App extension policy                                                             | M08   | DRAFT          | BLOCKED    | 3                             |
| 161      | [BST-ART-0016](tasks-120-157.md#bst-art-0016) | [BATCH-054](execution.md#batch-054) | Alternate application icon                                                       | M08   | DRAFT          | BLOCKED    | 3                             |
| 162      | [BST-ART-0005](tasks-120-157.md#bst-art-0005) | [BATCH-055](execution.md#batch-055) | Repair contained nested resource signing and transactional output                | M08   | DRAFT          | NOT_RUN    | 3                             |
| 163      | [BST-ART-0006](tasks-120-157.md#bst-art-0006) | [BATCH-055](execution.md#batch-055) | Implement independent full signed-output verification                            | M08   | DRAFT          | NOT_RUN    | 3                             |
| 164      | [BST-CAT-0001](tasks-120-157.md#bst-cat-0001) | [BATCH-056](execution.md#batch-056) | Implement Sources and catalog owner repository and lifecycle                     | M09   | DRAFT          | NOT_RUN    | 3                             |
| 165      | [BST-CAT-0004](tasks-120-157.md#bst-cat-0004) | [BATCH-057](execution.md#batch-057) | Source discovery registry                                                        | M09   | DRAFT          | BLOCKED    | 2                             |
| 166      | [BST-CAT-0008](tasks-120-157.md#bst-cat-0008) | [BATCH-057](execution.md#batch-057) | Legacy and modern source formats                                                 | M09   | DRAFT          | BLOCKED    | 2                             |
| 167      | [BST-CAT-0011](tasks-120-157.md#bst-cat-0011) | [BATCH-057](execution.md#batch-057) | Screenshots and preview                                                          | M09   | DRAFT          | BLOCKED    | 3                             |
| 168      | [BST-CAT-0005](tasks-120-157.md#bst-cat-0005) | [BATCH-058](execution.md#batch-058) | Source add validation                                                            | M09   | DRAFT          | BLOCKED    | 3                             |
| 169      | [BST-CAT-0009](tasks-120-157.md#bst-cat-0009) | [BATCH-058](execution.md#batch-058) | Catalog app metadata                                                             | M09   | DRAFT          | BLOCKED    | 3                             |
| 170      | [BST-CAT-0010](tasks-120-157.md#bst-cat-0010) | [BATCH-058](execution.md#batch-058) | Versions and release notes                                                       | M09   | DRAFT          | BLOCKED    | 3                             |
| 171      | [BST-CAT-0016](tasks-158-196.md#bst-cat-0016) | [BATCH-058](execution.md#batch-058) | Source authentication and pledge heritage                                        | M09   | DRAFT          | BLOCKED    | 3                             |
| 172      | [BST-CAT-0002](tasks-120-157.md#bst-cat-0002) | [BATCH-059](execution.md#batch-059) | Deep-link source addition                                                        | M09   | DRAFT          | BLOCKED    | 3                             |
| 173      | [BST-CAT-0003](tasks-120-157.md#bst-cat-0003) | [BATCH-059](execution.md#batch-059) | Source release selection                                                         | M09   | DRAFT          | BLOCKED    | 3                             |
| 174      | [BST-CAT-0006](tasks-120-157.md#bst-cat-0006) | [BATCH-059](execution.md#batch-059) | Source refresh and per-source errors                                             | M09   | DRAFT          | BLOCKED    | 3                             |
| 175      | [BST-CAT-0012](tasks-158-196.md#bst-cat-0012) | [BATCH-059](execution.md#batch-059) | Search, category and sorting                                                     | M09   | DRAFT          | BLOCKED    | 1                             |
| 176      | [BST-CAT-0007](tasks-120-157.md#bst-cat-0007) | [BATCH-060](execution.md#batch-060) | Source removal                                                                   | M09   | DRAFT          | BLOCKED    | 3                             |
| 177      | [BST-CAT-0013](tasks-158-196.md#bst-cat-0013) | [BATCH-060](execution.md#batch-060) | Featured and recently updated                                                    | M09   | DRAFT          | BLOCKED    | 3                             |
| 178      | [BST-CAT-0014](tasks-158-196.md#bst-cat-0014) | [BATCH-060](execution.md#batch-060) | Source detail and external links                                                 | M09   | DRAFT          | BLOCKED    | 3                             |
| 179      | [BST-CAT-0015](tasks-158-196.md#bst-cat-0015) | [BATCH-060](execution.md#batch-060) | News and linked installation                                                     | M09   | DRAFT          | BLOCKED    | 3                             |
| 180      | [BST-OPS-0002](tasks-197-233.md#bst-ops-0002) | [BATCH-061](execution.md#batch-061) | Implement Application operations owner repository and lifecycle                  | M11   | DRAFT          | NOT_RUN    | 3                             |
| 181      | [BST-OPS-0003](tasks-197-233.md#bst-ops-0003) | [BATCH-062](execution.md#batch-062) | Foreground reconciliation                                                        | M11   | DRAFT          | BLOCKED    | 4                             |
| 182      | [BST-OPS-0004](tasks-197-233.md#bst-ops-0004) | [BATCH-062](execution.md#batch-062) | Permission review                                                                | M11   | DRAFT          | BLOCKED    | 3                             |
| 183      | [BST-OPS-0008](tasks-197-233.md#bst-ops-0008) | [BATCH-062](execution.md#batch-062) | Install progress and cancellation                                                | M11   | DRAFT          | BLOCKED    | 4                             |
| 184      | [BST-OPS-0009](tasks-197-233.md#bst-ops-0009) | [BATCH-062](execution.md#batch-062) | Installed app detection                                                          | M11   | DRAFT          | BLOCKED    | 3                             |
| 185      | [BST-OPS-0010](tasks-197-233.md#bst-ops-0010) | [BATCH-063](execution.md#batch-063) | Installed details and expiration                                                 | M11   | DRAFT          | BLOCKED    | 3                             |
| 186      | [BST-OPS-0011](tasks-197-233.md#bst-ops-0011) | [BATCH-063](execution.md#batch-063) | Update detection and UI                                                          | M11   | DRAFT          | BLOCKED    | 4                             |
| 187      | [BST-OPS-0017](tasks-197-233.md#bst-ops-0017) | [BATCH-063](execution.md#batch-063) | Remove tracked record                                                            | M11   | DRAFT          | BLOCKED    | 3                             |
| 188      | [BST-OPS-0018](tasks-197-233.md#bst-ops-0018) | [BATCH-063](execution.md#batch-063) | Active app limits                                                                | M11   | DRAFT          | BLOCKED    | 3                             |
| 189      | [BST-BAK-0001](tasks-197-233.md#bst-bak-0001) | [BATCH-064](execution.md#batch-064) | Implement Backup and recovery owner repository and lifecycle                     | M12   | DRAFT          | NOT_RUN    | 4                             |
| 190      | [BST-BAK-0002](tasks-197-233.md#bst-bak-0002) | [BATCH-065](execution.md#batch-065) | Stage and atomically publish owner-approved account transfers                    | M12   | DRAFT          | NOT_RUN    | 6                             |
| 191      | [BST-BAK-0003](tasks-197-233.md#bst-bak-0003) | [BATCH-065](execution.md#batch-065) | Create minimal separate backup helper target and scoped wire DTO                 | M12   | READY          | NOT_RUN    | 0                             |
| 192      | [BST-BAK-0005](tasks-197-233.md#bst-bak-0005) | [BATCH-065](execution.md#batch-065) | Implement streaming authenticated BSTB v1 backup portability                     | M12   | DRAFT          | NOT_RUN    | 3                             |
| 193      | [BST-BAK-0006](tasks-197-233.md#bst-bak-0006) | [BATCH-066](execution.md#batch-066) | Backup result callback                                                           | M12   | DRAFT          | BLOCKED    | 3                             |
| 194      | [BST-BAK-0007](tasks-197-233.md#bst-bak-0007) | [BATCH-066](execution.md#batch-066) | Account backup export/import                                                     | M12   | DRAFT          | BLOCKED    | 4                             |
| 195      | [BST-BAK-0012](tasks-234-273.md#bst-bak-0012) | [BATCH-066](execution.md#batch-066) | Backup content semantics                                                         | M12   | DRAFT          | BLOCKED    | 4                             |
| 196      | [BST-BAK-0013](tasks-234-273.md#bst-bak-0013) | [BATCH-066](execution.md#batch-066) | Backup temporary promotion                                                       | M12   | DRAFT          | BLOCKED    | 3                             |
| 197      | [BST-BAK-0014](tasks-234-273.md#bst-bak-0014) | [BATCH-067](execution.md#batch-067) | Backup import/export                                                             | M12   | DRAFT          | BLOCKED    | 4                             |
| 198      | [BST-BAK-0015](tasks-234-273.md#bst-bak-0015) | [BATCH-067](execution.md#batch-067) | Helper callback and progress                                                     | M12   | DRAFT          | BLOCKED    | 6                             |
| 199      | [BST-BAK-0017](tasks-234-273.md#bst-bak-0017) | [BATCH-067](execution.md#batch-067) | Backup settings placeholders                                                     | M12   | DRAFT          | BLOCKED    | 2                             |
| 200      | [BST-ACC-0006](tasks-039-079.md#bst-acc-0006) | [BATCH-068](execution.md#batch-068) | Team selection                                                                   | M03   | DRAFT          | BLOCKED    | 3                             |
| 201      | [BST-ACC-0011](tasks-039-079.md#bst-acc-0011) | [BATCH-068](execution.md#batch-068) | Account configuration bootstrap                                                  | M03   | DRAFT          | BLOCKED    | 3                             |
| 202      | [BST-JIT-0001](tasks-234-273.md#bst-jit-0001) | [BATCH-069](execution.md#batch-069) | Implement Developer tools owner repository and lifecycle                         | M13   | DRAFT          | NOT_RUN    | 4                             |
| 203      | [BST-JIT-0002](tasks-234-273.md#bst-jit-0002) | [BATCH-070](execution.md#batch-070) | Direct device JIT                                                                | M13   | DRAFT          | BLOCKED    | 4                             |
| 204      | [BST-JIT-0004](tasks-234-273.md#bst-jit-0004) | [BATCH-070](execution.md#batch-070) | SideJITServer integration                                                        | M13   | DRAFT          | BLOCKED    | 2                             |
| 205      | [BST-JIT-0005](tasks-234-273.md#bst-jit-0005) | [BATCH-070](execution.md#batch-070) | DDI acquisition and mounting                                                     | M13   | DRAFT          | BLOCKED    | 3                             |
| 206      | [BST-JIT-0006](tasks-234-273.md#bst-jit-0006) | [BATCH-070](execution.md#batch-070) | Developer Mode and permissions                                                   | M13   | DRAFT          | BLOCKED    | 2                             |
| 207      | [BST-JIT-0003](tasks-234-273.md#bst-jit-0003) | [BATCH-071](execution.md#batch-071) | JIT protocol selection                                                           | M13   | DRAFT          | BLOCKED    | 3                             |
| 208      | [BST-JIT-0007](tasks-234-273.md#bst-jit-0007) | [BATCH-071](execution.md#batch-071) | SideJIT diagnostics and response inspector                                       | M13   | DRAFT          | BLOCKED    | 3                             |
| 209      | [BST-BGD-0001](tasks-234-273.md#bst-bgd-0001) | [BATCH-072](execution.md#batch-072) | Implement Background execution owner repository and lifecycle                    | M14   | DRAFT          | NOT_RUN    | 4                             |
| 210      | [BST-BGD-0002](tasks-234-273.md#bst-bgd-0002) | [BATCH-073](execution.md#batch-073) | Suspension and termination                                                       | M14   | DRAFT          | BLOCKED    | 3                             |
| 211      | [BST-BGD-0003](tasks-234-273.md#bst-bgd-0003) | [BATCH-073](execution.md#batch-073) | Background eligible-app selection                                                | M14   | DRAFT          | BLOCKED    | 3                             |
| 212      | [BST-BGD-0008](tasks-234-273.md#bst-bgd-0008) | [BATCH-073](execution.md#batch-073) | Idle-timer management                                                            | M14   | DRAFT          | BLOCKED    | 3                             |
| 213      | [BST-NTF-0001](tasks-234-273.md#bst-ntf-0001) | [BATCH-074](execution.md#batch-074) | Implement Notifications owner repository and lifecycle                           | M15   | DRAFT          | NOT_RUN    | 3                             |
| 214      | [BST-NTF-0002](tasks-234-273.md#bst-ntf-0002) | [BATCH-075](execution.md#batch-075) | Update and news notifications                                                    | M15   | DRAFT          | BLOCKED    | 3                             |
| 215      | [BST-NTF-0003](tasks-234-273.md#bst-ntf-0003) | [BATCH-075](execution.md#batch-075) | JIT success/error reporting                                                      | M15   | DRAFT          | BLOCKED    | 3                             |
| 216      | [BST-NTF-0004](tasks-234-273.md#bst-ntf-0004) | [BATCH-075](execution.md#batch-075) | Notification authorization                                                       | M15   | DRAFT          | BLOCKED    | 3                             |
| 217      | [BST-NTF-0007](tasks-234-273.md#bst-ntf-0007) | [BATCH-075](execution.md#batch-075) | Install/update results                                                           | M15   | DRAFT          | BLOCKED    | 3                             |
| 218      | [BST-NTF-0005](tasks-234-273.md#bst-ntf-0005) | [BATCH-076](execution.md#batch-076) | Expiration warning milestones                                                    | M15   | DRAFT          | BLOCKED    | 3                             |
| 219      | [BST-NTF-0006](tasks-234-273.md#bst-ntf-0006) | [BATCH-076](execution.md#batch-076) | Refresh result notifications                                                     | M15   | DRAFT          | BLOCKED    | 4                             |
| 220      | [BST-WGT-0001](tasks-234-273.md#bst-wgt-0001) | [BATCH-077](execution.md#batch-077) | Implement Widgets owner repository and lifecycle                                 | M16   | DRAFT          | NOT_RUN    | 1                             |
| 221      | [BST-DIA-0001](tasks-274-313.md#bst-dia-0001) | [BATCH-078](execution.md#batch-078) | Implement Diagnostics owner repository and lifecycle                             | M18   | DRAFT          | NOT_RUN    | 4                             |
| 222      | [BST-DIA-0002](tasks-274-313.md#bst-dia-0002) | [BATCH-079](execution.md#batch-079) | Debug account JSON transfer                                                      | M18   | DRAFT          | BLOCKED    | 4                             |
| 223      | [BST-DIA-0003](tasks-274-313.md#bst-dia-0003) | [BATCH-079](execution.md#batch-079) | Logging and rotation                                                             | M18   | DRAFT          | BLOCKED    | 4                             |
| 224      | [BST-DIA-0004](tasks-274-313.md#bst-dia-0004) | [BATCH-079](execution.md#batch-079) | Error history and refresh attempts                                               | M18   | DRAFT          | BLOCKED    | 4                             |
| 225      | [BST-DIA-0005](tasks-274-313.md#bst-dia-0005) | [BATCH-079](execution.md#batch-079) | Health diagnostics                                                               | M18   | DRAFT          | BLOCKED    | 4                             |
| 226      | [BST-DIA-0006](tasks-274-313.md#bst-dia-0006) | [BATCH-080](execution.md#batch-080) | Storage explorer and export                                                      | M18   | DRAFT          | BLOCKED    | 4                             |
| 227      | [BST-DIA-0007](tasks-274-313.md#bst-dia-0007) | [BATCH-080](execution.md#batch-080) | Bundle resource inspection                                                       | M18   | DRAFT          | BLOCKED    | 5                             |
| 228      | [BST-DIA-0008](tasks-274-313.md#bst-dia-0008) | [BATCH-080](execution.md#batch-080) | Database diagnostics and reset                                                   | M18   | DRAFT          | BLOCKED    | 4                             |
| 229      | [BST-DIA-0010](tasks-274-313.md#bst-dia-0010) | [BATCH-080](execution.md#batch-080) | Diagnostic feature visibility                                                    | M18   | DRAFT          | BLOCKED    | 3                             |
| 230      | [BST-DIA-0011](tasks-274-313.md#bst-dia-0011) | [BATCH-081](execution.md#batch-081) | Per-operation logging controls                                                   | M18   | DRAFT          | BLOCKED    | 3                             |
| 231      | [BST-DIA-0012](tasks-274-313.md#bst-dia-0012) | [BATCH-081](execution.md#batch-081) | Storage Explorer deletion                                                        | M18   | DRAFT          | BLOCKED    | 5                             |
| 232      | [BST-DIA-0013](tasks-274-313.md#bst-dia-0013) | [BATCH-081](execution.md#batch-081) | Storage Explorer renaming                                                        | M18   | DRAFT          | BLOCKED    | 5                             |
| 233      | [BST-DIA-0014](tasks-274-313.md#bst-dia-0014) | [BATCH-081](execution.md#batch-081) | Storage Explorer copy and paste                                                  | M18   | DRAFT          | BLOCKED    | 5                             |
| 234      | [BST-ACC-0002](tasks-039-079.md#bst-acc-0002) | [BATCH-082](execution.md#batch-082) | Establish GSA/SRP proof and crypto baseline before account use                   | M03   | READY          | NOT_RUN    | 0                             |
| 235      | [BST-ACC-0003](tasks-039-079.md#bst-acc-0003) | [BATCH-083](execution.md#batch-083) | Apple credential sign-in                                                         | M03   | DRAFT          | BLOCKED    | 4                             |
| 236      | [BST-ACC-0007](tasks-039-079.md#bst-acc-0007) | [BATCH-083](execution.md#batch-083) | Session restore and expiry                                                       | M03   | DRAFT          | BLOCKED    | 3                             |
| 237      | [BST-ACC-0004](tasks-039-079.md#bst-acc-0004) | [BATCH-084](execution.md#batch-084) | Two-factor methods                                                               | M03   | DRAFT          | BLOCKED    | 3                             |
| 238      | [BST-ACC-0005](tasks-039-079.md#bst-acc-0005) | [BATCH-084](execution.md#batch-084) | Account repair                                                                   | M03   | DRAFT          | BLOCKED    | 3                             |
| 239      | [BST-VAL-0012](tasks-314-351.md#bst-val-0012) | [BATCH-085](execution.md#batch-085) | Authentication proof, challenge and session regressions                          | M03   | READY          | NOT_RUN    | 0                             |
| 240      | [BST-VAL-0022](tasks-314-351.md#bst-val-0022) | [BATCH-085](execution.md#batch-085) | JIT/DDI and server protocol regressions                                          | M13   | READY          | NOT_RUN    | 0                             |
| 241      | [BST-ANI-0006](tasks-080-119.md#bst-ani-0006) | [BATCH-086](execution.md#batch-086) | Integrate only qualified local/native and remoteODA execution                    | M04   | BLOCKED        | BLOCKED    | 4                             |
| 242      | [BST-ANI-0007](tasks-080-119.md#bst-ani-0007) | [BATCH-087](execution.md#batch-087) | Anisette remote acquisition                                                      | M04   | DRAFT          | BLOCKED    | 3                             |
| 243      | [BST-ANI-0008](tasks-080-119.md#bst-ani-0008) | [BATCH-087](execution.md#batch-087) | On-device anisette                                                               | M04   | DRAFT          | BLOCKED    | 3                             |
| 244      | [BST-IDN-0014](tasks-080-119.md#bst-idn-0014) | [BATCH-088](execution.md#batch-088) | Running signature diagnostics                                                    | M06   | DRAFT          | BLOCKED    | 3                             |
| 245      | [BST-PRV-0008](tasks-120-157.md#bst-prv-0008) | [BATCH-089](execution.md#batch-089) | Bundle identifier customization                                                  | M07   | DRAFT          | BLOCKED    | 3                             |
| 246      | [BST-OPS-0022](tasks-197-233.md#bst-ops-0022) | [BATCH-090](execution.md#batch-090) | Certificate validation before refresh                                            | M11   | DRAFT          | BLOCKED    | 3                             |
| 247      | [BST-WGT-0005](tasks-274-313.md#bst-wgt-0005) | [BATCH-091](execution.md#batch-091) | Widget snapshot publication                                                      | M16   | DRAFT          | BLOCKED    | 3                             |
| 248      | [BST-WGT-0002](tasks-274-313.md#bst-wgt-0002) | [BATCH-092](execution.md#batch-092) | App detail widget                                                                | M16   | DRAFT          | BLOCKED    | 3                             |
| 249      | [BST-WGT-0003](tasks-274-313.md#bst-wgt-0003) | [BATCH-092](execution.md#batch-092) | Lock Screen widgets                                                              | M16   | DRAFT          | BLOCKED    | 3                             |
| 250      | [BST-WGT-0004](tasks-274-313.md#bst-wgt-0004) | [BATCH-092](execution.md#batch-092) | Active Apps widget                                                               | M16   | DRAFT          | BLOCKED    | 3                             |
| 251      | [BST-WGT-0006](tasks-274-313.md#bst-wgt-0006) | [BATCH-092](execution.md#batch-092) | Widget timelines and reload                                                      | M16   | DRAFT          | BLOCKED    | 3                             |
| 252      | [BST-WGT-0007](tasks-274-313.md#bst-wgt-0007) | [BATCH-093](execution.md#batch-093) | Widget selection and pagination intents                                          | M16   | DRAFT          | BLOCKED    | 3                             |
| 253      | [BST-WGT-0008](tasks-274-313.md#bst-wgt-0008) | [BATCH-093](execution.md#batch-093) | tvOS Top Shelf                                                                   | M16   | DRAFT          | BLOCKED    | 3                             |
| 254      | [BST-CFG-0024](tasks-039-079.md#bst-cfg-0024) | [BATCH-094](execution.md#batch-094) | Configuration import/export/reset                                                | M02   | DRAFT          | BLOCKED    | 3                             |
| 255      | [BST-DEV-0027](tasks-158-196.md#bst-dev-0027) | [BATCH-095](execution.md#batch-095) | tvOS file transfer                                                               | M10   | DRAFT          | BLOCKED    | 3                             |
| 256      | [BST-CAT-0017](tasks-158-196.md#bst-cat-0017) | [BATCH-096](execution.md#batch-096) | Conditional source flavor validation                                             | M09   | DRAFT          | BLOCKED    | 3                             |
| 257      | [BST-VAL-0013](tasks-314-351.md#bst-val-0013) | [BATCH-097](execution.md#batch-097) | Provider trust, state and mode regressions                                       | M04   | DRAFT          | NOT_RUN    | 0                             |
| 258      | [BST-VAL-0020](tasks-314-351.md#bst-val-0020) | [BATCH-097](execution.md#batch-097) | Catalog schema, identity and update regressions                                  | M09   | READY          | NOT_RUN    | 0                             |
| 259      | [BST-DIA-0015](tasks-274-313.md#bst-dia-0015) | [BATCH-098](execution.md#batch-098) | Console and widget log analysis                                                  | M18   | DRAFT          | BLOCKED    | 4                             |
| 260      | [BST-VAL-0007](tasks-314-351.md#bst-val-0007) | [BATCH-099](execution.md#batch-099) | Qualify chosen distribution channel and installation terms                       | M01   | DRAFT          | NOT_RUN    | 0                             |
| 261      | [BST-VAL-0025](tasks-314-351.md#bst-val-0025) | [BATCH-100](execution.md#batch-100) | Persistence, security and redaction regressions                                  | M17   | DRAFT          | NOT_RUN    | 1                             |
| 262      | [BST-APP-0030](tasks-001-038.md#bst-app-0030) | [BATCH-101](execution.md#batch-101) | Freeze deployable product, URL, Keychain and group namespaces                    | M01   | BLOCKED        | BLOCKED    | 0                             |
| 263      | [BST-WGT-0009](tasks-274-313.md#bst-wgt-0009) | [BATCH-102](execution.md#batch-102) | Implement and qualify separate tvOS Top Shelf target and app route               | M16   | BLOCKED        | BLOCKED    | 3                             |
| 264      | [BST-DEV-0033](tasks-197-233.md#bst-dev-0033) | [BATCH-103](execution.md#batch-103) | Repair C AFC/proxy errors, framing and lifetime                                  | M10   | READY          | NOT_RUN    | 0                             |
| 265      | [BST-DEV-0007](tasks-158-196.md#bst-dev-0007) | [BATCH-104](execution.md#batch-104) | Repair and qualify explicit libimobiledevice backend                             | M10   | DRAFT          | NOT_RUN    | 3                             |
| 266      | [BST-VAL-0004](tasks-274-313.md#bst-val-0004) | [BATCH-105](execution.md#batch-105) | Qualify optional C/OpenSSL licensing and relink deliverables                     | M01   | DRAFT          | NOT_RUN    | 0                             |
| 267      | [BST-ACC-0013](tasks-039-079.md#bst-acc-0013) | [BATCH-107](execution.md#batch-107) | Qualify SRP arithmetic, canonical inputs and SPD integrity assumptions           | M03   | DRAFT          | NOT_RUN    | 0                             |
| 268      | [BST-VAL-0044](tasks-314-351.md#bst-val-0044) | [BATCH-108](execution.md#batch-108) | Qualify remote-only Anisette mode independently of local artifacts               | M04   | BLOCKED        | BLOCKED    | 1                             |
| 269      | [BST-VAL-0029](tasks-314-351.md#bst-val-0029) | [BATCH-109](execution.md#batch-109) | Qualify G03: Anisette                                                            | M04   | BLOCKED        | BLOCKED    | 1                             |
| 270      | [BST-POR-0008](tasks-080-119.md#bst-por-0008) | [BATCH-110](execution.md#batch-110) | Adapt scoped SideSign Developer Portal transport                                 | M05   | DRAFT          | NOT_RUN    | 1                             |
| 271      | [BST-POR-0002](tasks-080-119.md#bst-por-0002) | [BATCH-111](execution.md#batch-111) | Device registration                                                              | M05   | DRAFT          | BLOCKED    | 4                             |
| 272      | [BST-POR-0003](tasks-080-119.md#bst-por-0003) | [BATCH-111](execution.md#batch-111) | Manual profile portal CRUD                                                       | M05   | DRAFT          | BLOCKED    | 4                             |
| 273      | [BST-POR-0004](tasks-080-119.md#bst-por-0004) | [BATCH-111](execution.md#batch-111) | Manual App ID management                                                         | M05   | DRAFT          | BLOCKED    | 4                             |
| 274      | [BST-POR-0005](tasks-080-119.md#bst-por-0005) | [BATCH-111](execution.md#batch-111) | Manual App Group management                                                      | M05   | DRAFT          | BLOCKED    | 4                             |
| 275      | [BST-PRV-0002](tasks-080-119.md#bst-prv-0002) | [BATCH-112](execution.md#batch-112) | App ID creation and reuse                                                        | M07   | DRAFT          | BLOCKED    | 4                             |
| 276      | [BST-PRV-0003](tasks-080-119.md#bst-prv-0003) | [BATCH-112](execution.md#batch-112) | Entitlement capability registration                                              | M07   | DRAFT          | BLOCKED    | 4                             |
| 277      | [BST-PRV-0004](tasks-080-119.md#bst-prv-0004) | [BATCH-112](execution.md#batch-112) | App Group provisioning                                                           | M07   | DRAFT          | BLOCKED    | 4                             |
| 278      | [BST-IDN-0006](tasks-080-119.md#bst-idn-0006) | [BATCH-113](execution.md#batch-113) | Certificate creation                                                             | M06   | DRAFT          | BLOCKED    | 4                             |
| 279      | [BST-PRV-0005](tasks-080-119.md#bst-prv-0005) | [BATCH-114](execution.md#batch-114) | Main and extension profiles                                                      | M07   | DRAFT          | BLOCKED    | 6                             |
| 280      | [BST-PRV-0006](tasks-080-119.md#bst-prv-0006) | [BATCH-115](execution.md#batch-115) | Manual profile assignment                                                        | M07   | DRAFT          | BLOCKED    | 3                             |
| 281      | [BST-PRV-0009](tasks-120-157.md#bst-prv-0009) | [BATCH-115](execution.md#batch-115) | Entitlements customization                                                       | M07   | DRAFT          | BLOCKED    | 3                             |
| 282      | [BST-IDN-0016](tasks-080-119.md#bst-idn-0016) | [BATCH-116](execution.md#batch-116) | Custom certificate assignment                                                    | M06   | DRAFT          | BLOCKED    | 3                             |
| 283      | [BST-POR-0006](tasks-080-119.md#bst-por-0006) | [BATCH-117](execution.md#batch-117) | Manual developer-device CRUD                                                     | M05   | DRAFT          | BLOCKED    | 4                             |
| 284      | [BST-ART-0017](tasks-120-157.md#bst-art-0017) | [BATCH-118](execution.md#batch-118) | Local signing and nested code                                                    | M08   | DRAFT          | BLOCKED    | 6                             |
| 285      | [BST-VAL-0014](tasks-314-351.md#bst-val-0014) | [BATCH-119](execution.md#batch-119) | Identity, protected transfer and profile regressions                             | M06   | READY          | NOT_RUN    | 0                             |
| 286      | [BST-VAL-0016](tasks-314-351.md#bst-val-0016) | [BATCH-119](execution.md#batch-119) | Independent signing equivalence corpus                                           | M08   | READY          | NOT_RUN    | 0                             |
| 287      | [BST-ART-0018](tasks-120-157.md#bst-art-0018) | [BATCH-120](execution.md#batch-120) | IPA repackaging and export                                                       | M08   | DRAFT          | BLOCKED    | 4                             |
| 288      | [BST-ART-0021](tasks-120-157.md#bst-art-0021) | [BATCH-121](execution.md#batch-121) | Cache item export and sharing                                                    | M08   | DRAFT          | BLOCKED    | 4                             |
| 289      | [BST-VAL-0015](tasks-314-351.md#bst-val-0015) | [BATCH-122](execution.md#batch-122) | Archive, acquisition and path-confinement regressions                            | M08   | READY          | NOT_RUN    | 0                             |
| 290      | [BST-ART-0023](tasks-120-157.md#bst-art-0023) | [BATCH-124](execution.md#batch-124) | Implement durable standalone signing/export operations                           | M08   | DRAFT          | NOT_RUN    | 4                             |
| 291      | [BST-APP-0032](tasks-001-038.md#bst-app-0032) | [BATCH-125](execution.md#batch-125) | Compose remote account and Portal production adapters                            | M01   | DRAFT          | NOT_RUN    | 20                            |
| 292      | [BST-DEV-0037](tasks-197-233.md#bst-dev-0037) | [BATCH-126](execution.md#batch-126) | Produce the final repaired IDevice source/artifact/ABI bundle                    | M10   | DRAFT          | NOT_RUN    | 3                             |
| 293      | [BST-DEV-0006](tasks-158-196.md#bst-dev-0006) | [BATCH-127](execution.md#batch-127) | Factor Minimuxer selected products and preserve capability gateway               | M10   | DRAFT          | NOT_RUN    | 2                             |
| 294      | [BST-VAL-0017](tasks-314-351.md#bst-val-0017) | [BATCH-106](execution.md#batch-106) | Native ABI, protocol and lifetime regressions                                    | M10   | READY          | NOT_RUN    | 0                             |
| 295      | [BST-VAL-0039](tasks-314-351.md#bst-val-0039) | [BATCH-123](execution.md#batch-123) | Qualify G13: Input/security                                                      | M17   | DRAFT          | NOT_RUN    | 0                             |
| 296      | [BST-DEV-0023](tasks-158-196.md#bst-dev-0023) | [BATCH-128](execution.md#batch-128) | Backend selection                                                                | M10   | DRAFT          | BLOCKED    | 3                             |
| 297      | [BST-DEV-0034](tasks-197-233.md#bst-dev-0034) | [BATCH-128](execution.md#batch-128) | Implement strict install, uninstall and profile device commands                  | M10   | DRAFT          | NOT_RUN    | 3                             |
| 298      | [BST-OPS-0005](tasks-197-233.md#bst-ops-0005) | [BATCH-129](execution.md#batch-129) | Installation Proxy completion                                                    | M11   | DRAFT          | BLOCKED    | 5                             |
| 299      | [BST-OPS-0016](tasks-197-233.md#bst-ops-0016) | [BATCH-129](execution.md#batch-129) | Delete app from device                                                           | M11   | DRAFT          | BLOCKED    | 5                             |
| 300      | [BST-OPS-0021](tasks-197-233.md#bst-ops-0021) | [BATCH-129](execution.md#batch-129) | Profile-only renewal                                                             | M11   | DRAFT          | BLOCKED    | 6                             |
| 301      | [BST-OPS-0006](tasks-197-233.md#bst-ops-0006) | [BATCH-130](execution.md#batch-130) | Source-based installation                                                        | M11   | DRAFT          | BLOCKED    | 9                             |
| 302      | [BST-OPS-0007](tasks-197-233.md#bst-ops-0007) | [BATCH-130](execution.md#batch-130) | Local IPA installation                                                           | M11   | DRAFT          | BLOCKED    | 8                             |
| 303      | [BST-OPS-0013](tasks-197-233.md#bst-ops-0013) | [BATCH-130](execution.md#batch-130) | Full resign                                                                      | M11   | DRAFT          | BLOCKED    | 4                             |
| 304      | [BST-OPS-0015](tasks-197-233.md#bst-ops-0015) | [BATCH-130](execution.md#batch-130) | Automatic open after install                                                     | M11   | DRAFT          | BLOCKED    | 3                             |
| 305      | [BST-OPS-0012](tasks-197-233.md#bst-ops-0012) | [BATCH-131](execution.md#batch-131) | Reinstall from cache or source                                                   | M11   | DRAFT          | BLOCKED    | 4                             |
| 306      | [BST-OPS-0014](tasks-197-233.md#bst-ops-0014) | [BATCH-131](execution.md#batch-131) | Self-install and self-update                                                     | M11   | DRAFT          | BLOCKED    | 5                             |
| 307      | [BST-OPS-0019](tasks-197-233.md#bst-ops-0019) | [BATCH-131](execution.md#batch-131) | Manual app refresh                                                               | M11   | DRAFT          | BLOCKED    | 4                             |
| 308      | [BST-OPS-0023](tasks-197-233.md#bst-ops-0023) | [BATCH-131](execution.md#batch-131) | Refresh timing/history                                                           | M11   | DRAFT          | BLOCKED    | 4                             |
| 309      | [BST-BAK-0008](tasks-234-273.md#bst-bak-0008) | [BATCH-132](execution.md#batch-132) | App-data manual backup                                                           | M12   | DRAFT          | BLOCKED    | 6                             |
| 310      | [BST-BAK-0011](tasks-234-273.md#bst-bak-0011) | [BATCH-132](execution.md#batch-132) | Manual app-data restore                                                          | M12   | DRAFT          | BLOCKED    | 5                             |
| 311      | [BST-BAK-0016](tasks-234-273.md#bst-bak-0016) | [BATCH-132](execution.md#batch-132) | Legacy deactivation/activation                                                   | M12   | DRAFT          | BLOCKED    | 3                             |
| 312      | [BST-BAK-0009](tasks-234-273.md#bst-bak-0009) | [BATCH-133](execution.md#batch-133) | Deactivation with backup                                                         | M12   | DRAFT          | BLOCKED    | 4                             |
| 313      | [BST-BAK-0010](tasks-234-273.md#bst-bak-0010) | [BATCH-133](execution.md#batch-133) | Activation with restore                                                          | M12   | DRAFT          | BLOCKED    | 3                             |
| 314      | [BST-BAK-0018](tasks-234-273.md#bst-bak-0018) | [BATCH-133](execution.md#batch-133) | Previous backup recovery and deletion                                            | M12   | DRAFT          | BLOCKED    | 4                             |
| 315      | [BST-OPS-0020](tasks-197-233.md#bst-ops-0020) | [BATCH-134](execution.md#batch-134) | Refresh all and partial results                                                  | M11   | DRAFT          | BLOCKED    | 3                             |
| 316      | [BST-OPS-0024](tasks-197-233.md#bst-ops-0024) | [BATCH-134](execution.md#batch-134) | Install IPA shortcut                                                             | M11   | DRAFT          | BLOCKED    | 3                             |
| 317      | [BST-BGD-0004](tasks-234-273.md#bst-bgd-0004) | [BATCH-135](execution.md#batch-135) | Automatic/background refresh trigger                                             | M14   | DRAFT          | BLOCKED    | 4                             |
| 318      | [BST-BGD-0005](tasks-234-273.md#bst-bgd-0005) | [BATCH-135](execution.md#batch-135) | Cellular refresh choreography                                                    | M14   | DRAFT          | BLOCKED    | 3                             |
| 319      | [BST-BGD-0009](tasks-234-273.md#bst-bgd-0009) | [BATCH-135](execution.md#batch-135) | Widget refresh routing                                                           | M14   | DRAFT          | BLOCKED    | 4                             |
| 320      | [BST-BGD-0010](tasks-234-273.md#bst-bgd-0010) | [BATCH-135](execution.md#batch-135) | Siri/Shortcuts refresh                                                           | M14   | DRAFT          | BLOCKED    | 3                             |
| 321      | [BST-VAL-0018](tasks-314-351.md#bst-val-0018) | [BATCH-136](execution.md#batch-136) | Install journal and unknown-effect recovery regressions                          | M11   | READY          | NOT_RUN    | 0                             |
| 322      | [BST-VAL-0019](tasks-314-351.md#bst-val-0019) | [BATCH-136](execution.md#batch-136) | Profile-only and full-resign separation regressions                              | M11   | READY          | NOT_RUN    | 0                             |
| 323      | [BST-VAL-0021](tasks-314-351.md#bst-val-0021) | [BATCH-136](execution.md#batch-136) | Backup/helper/restore and previous-generation regressions                        | M12   | READY          | NOT_RUN    | 0                             |
| 324      | [BST-VAL-0024](tasks-314-351.md#bst-val-0024) | [BATCH-136](execution.md#batch-136) | Widget, intent and independent UI regressions                                    | M16   | DRAFT          | NOT_RUN    | 1                             |
| 325      | [BST-BGD-0006](tasks-234-273.md#bst-bgd-0006) | [BATCH-137](execution.md#batch-137) | Background audio keepalive                                                       | M14   | DRAFT          | BLOCKED    | 3                             |
| 326      | [BST-BGD-0007](tasks-234-273.md#bst-bgd-0007) | [BATCH-137](execution.md#batch-137) | Background location keepalive                                                    | M14   | DRAFT          | BLOCKED    | 3                             |
| 327      | [BST-VAL-0003](tasks-274-313.md#bst-val-0003) | [BATCH-138](execution.md#batch-138) | Qualify exact Rust/native target and feature closure                             | M17   | DRAFT          | NOT_RUN    | 0                             |
| 328      | [BST-VAL-0005](tasks-274-313.md#bst-val-0005) | [BATCH-138](execution.md#batch-138) | Qualify all ten BIN records and selected artifact correspondences                | M17   | DRAFT          | NOT_RUN    | 0                             |
| 329      | [BST-PRV-0007](tasks-120-157.md#bst-prv-0007) | [BATCH-141](execution.md#batch-141) | Profile dump/install/remove                                                      | M07   | DRAFT          | BLOCKED    | 4                             |
| 330      | [BST-DIA-0009](tasks-274-313.md#bst-dia-0009) | [BATCH-142](execution.md#batch-142) | Profile diagnostics export                                                       | M18   | DRAFT          | BLOCKED    | 4                             |
| 331      | [BST-VAL-0023](tasks-314-351.md#bst-val-0023) | [BATCH-143](execution.md#batch-143) | Budget, cellular and notification regressions                                    | M14   | DRAFT          | NOT_RUN    | 0                             |
| 332      | [BST-APP-0033](tasks-001-038.md#bst-app-0033) | [BATCH-144](execution.md#batch-144) | Compose selected device and route production adapters                            | M01   | DRAFT          | NOT_RUN    | 22                            |
| 333      | [BST-VAL-0031](tasks-314-351.md#bst-val-0031) | [BATCH-145](execution.md#batch-145) | Qualify G05: Route and pairing                                                   | M10   | BLOCKED        | BLOCKED    | 1                             |
| 334      | [BST-VAL-0028](tasks-314-351.md#bst-val-0028) | [BATCH-146](execution.md#batch-146) | Qualify G02: Account/Apple services                                              | M03   | BLOCKED        | BLOCKED    | 1                             |
| 335      | [BST-VAL-0032](tasks-314-351.md#bst-val-0032) | [BATCH-146](execution.md#batch-146) | Qualify G06: Device backend                                                      | M10   | BLOCKED        | BLOCKED    | 1                             |
| 336      | [BST-VAL-0030](tasks-314-351.md#bst-val-0030) | [BATCH-147](execution.md#batch-147) | Qualify G04: Identity and output                                                 | M08   | BLOCKED        | BLOCKED    | 1                             |
| 337      | [BST-BAK-0004](tasks-197-233.md#bst-bak-0004) | [BATCH-148](execution.md#batch-148) | Qualify helper launch and container/group continuity                             | M12   | DRAFT          | NOT_RUN    | 2                             |
| 338      | [BST-APP-0034](tasks-001-038.md#bst-app-0034) | [BATCH-149](execution.md#batch-149) | Compose catalog, artifact and app-operation production paths                     | M01   | DRAFT          | NOT_RUN    | 45                            |
| 339      | [BST-APP-0035](tasks-001-038.md#bst-app-0035) | [BATCH-151](execution.md#batch-151) | Compose helper, developer, background, notification, widget and diagnostic paths | M01   | DRAFT          | NOT_RUN    | 58                            |
| 340      | [BST-VAL-0038](tasks-314-351.md#bst-val-0038) | [BATCH-153](execution.md#batch-153) | Qualify G12: Widgets and intents                                                 | M16   | BLOCKED        | BLOCKED    | 1                             |
| 341      | [BST-APP-0036](tasks-001-038.md#bst-app-0036) | [BATCH-155](execution.md#batch-155) | Bind separately qualified local and alternate native capabilities                | M01   | DRAFT          | NOT_RUN    | 9                             |
| 342      | [BST-VAL-0010](tasks-314-351.md#bst-val-0010) | [BATCH-139](execution.md#batch-139) | Assemble per-target notices, SBOM and corresponding source                       | M17   | DRAFT          | NOT_RUN    | 0                             |
| 343      | [BST-VAL-0041](tasks-314-351.md#bst-val-0041) | [BATCH-139](execution.md#batch-139) | Qualify main app, helper and widget as distinct release targets                  | M01   | DRAFT          | NOT_RUN    | 0                             |
| 344      | [BST-VAL-0027](tasks-314-351.md#bst-val-0027) | [BATCH-140](execution.md#batch-140) | Qualify G01: Platform/toolchain                                                  | M01   | BLOCKED        | BLOCKED    | 1                             |
| 345      | [BST-VAL-0040](tasks-314-351.md#bst-val-0040) | [BATCH-140](execution.md#batch-140) | Qualify G14: Distribution/compatibility                                          | M01   | BLOCKED        | BLOCKED    | 1                             |
| 346      | [BST-VAL-0033](tasks-314-351.md#bst-val-0033) | [BATCH-150](execution.md#batch-150) | Qualify G07: Refresh and expiration                                              | M11   | BLOCKED        | BLOCKED    | 1                             |
| 347      | [BST-VAL-0034](tasks-314-351.md#bst-val-0034) | [BATCH-150](execution.md#batch-150) | Qualify G08: Self-update/continuity                                              | M11   | BLOCKED        | BLOCKED    | 1                             |
| 348      | [BST-VAL-0035](tasks-314-351.md#bst-val-0035) | [BATCH-152](execution.md#batch-152) | Qualify G09: Backup and helper                                                   | M12   | BLOCKED        | BLOCKED    | 1                             |
| 349      | [BST-VAL-0036](tasks-314-351.md#bst-val-0036) | [BATCH-152](execution.md#batch-152) | Qualify G10: JIT/DDI                                                             | M13   | BLOCKED        | BLOCKED    | 1                             |
| 350      | [BST-VAL-0037](tasks-314-351.md#bst-val-0037) | [BATCH-152](execution.md#batch-152) | Qualify G11: Background/lifecycle                                                | M14   | BLOCKED        | BLOCKED    | 1                             |
| 351      | [BST-VAL-0042](tasks-314-351.md#bst-val-0042) | [BATCH-154](execution.md#batch-154) | Verify final IPA packaging and clean-install/update continuity                   | M01   | BLOCKED        | BLOCKED    | 0                             |
| 352      | [BST-VAL-0043](tasks-314-351.md#bst-val-0043) | [BATCH-156](execution.md#batch-156) | Demonstrate complete retained functionality and qualified distribution           | M01   | DRAFT          | NOT_RUN    | 0                             |

<!-- END ROADMAP SEQUENCE -->
