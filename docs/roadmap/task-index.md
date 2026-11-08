[Roadmap index](../ROADMAP.md) · [Previous](planning-and-rules.md) · [Next](execution.md) · [Execution batches](execution.md#recommended-implementation-batches)

## Task index and current counts

Actual catalog: **351 tasks**, **6 READY**, **319 DRAFT**, **21 BLOCKED**, **5 IMPLEMENTED**, zero IN_PROGRESS/DONE. The
graph has **351 nodes and 2,294 task edges**. BST-APP-0001 host package tests, generic target builds and XCTest
bundle compilation passed; its simulator execution remains BLOCKED because no runtime is installed. BST-APP-0002
has 12 passing package tests, passing cross-ID type checks and passing generic iOS/simulator builds; its required
simulator test remains BLOCKED by the same missing runtime. BST-APP-0003 has 10 focused Domain tests, passing package
suites and generic target/test-bundle builds; its simulator gate is BLOCKED by that missing runtime. BST-OPS-0001 has
18 focused reducer tests (37 Domain tests total); all four package suites passed (40 tests total), as did generic iOS
and simulator builds plus simulator test-bundle compilation. Its mandatory full T08/T09/T15 integration matrices
remain BLOCKED pending the M11 and M17 owner implementations. BST-APP-0004 is IMPLEMENTED; all four package suites
(40 tests) and its 10 deterministic operation cases in a temporary host runner passed; its generic scheme builds and
simulator test-bundle compilation passed. Its required simulator test-plan execution remains BLOCKED because no
runtime is installed. BATCH-001 also retains the unchanged BST-OPS-0001 T08/T09/T15 integration blockers. Other
task validation remains NOT_RUN or BLOCKED; no task has aggregate validation PASS.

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
| PST    | 9     | M17 — Persistence and security  |
| DIA    | 16    | M18 — Diagnostics               |
| VAL    | 44    | M01 — Qualification and release |

| Task                                          | Title                                                                            | Owner | Implementation | Validation |
|-----------------------------------------------|----------------------------------------------------------------------------------|-------|----------------|------------|
| [BST-APP-0001](tasks-001-038.md#bst-app-0001) | Create the independent app and four-package testable workspace                   | M01   | IMPLEMENTED    | BLOCKED    |
| [BST-APP-0002](tasks-001-038.md#bst-app-0002) | Introduce distinct identity and frozen-context values                            | M01   | IMPLEMENTED    | BLOCKED    |
| [BST-APP-0003](tasks-001-038.md#bst-app-0003) | Implement typed failures, deadlines and interaction decisions                    | M01   | IMPLEMENTED    | BLOCKED    |
| [BST-OPS-0001](tasks-197-233.md#bst-ops-0001) | Implement the complete operation reducer and effect model                        | M11   | IMPLEMENTED    | BLOCKED    |
| [BST-PST-0001](tasks-274-313.md#bst-pst-0001) | Open a private independent versioned Core Data store                             | M17   | DRAFT          | NOT_RUN    |
| [BST-PST-0002](tasks-274-313.md#bst-pst-0002) | Implement scoped system Security vault and borrow leases                         | M17   | DRAFT          | NOT_RUN    |
| [BST-PST-0003](tasks-274-313.md#bst-pst-0003) | Implement protected roots, file scopes and atomic promotion                      | M17   | DRAFT          | NOT_RUN    |
| [BST-PST-0004](tasks-274-313.md#bst-pst-0004) | Persist deduplication, locks and write-ahead effect receipts                     | M17   | DRAFT          | NOT_RUN    |
| [BST-PST-0005](tasks-274-313.md#bst-pst-0005) | Publish committed events with replay and acknowledgement                         | M17   | DRAFT          | NOT_RUN    |
| [BST-PST-0006](tasks-274-313.md#bst-pst-0006) | Migrate independent schema and recover staged vault/file references              | M17   | DRAFT          | NOT_RUN    |
| [BST-APP-0004](tasks-001-038.md#bst-app-0004) | Wire deterministic fixtures and fault-injection test plans                       | M01   | IMPLEMENTED    | BLOCKED    |
| [BST-CFG-0001](tasks-001-038.md#bst-cfg-0001) | Implement typed CFG-v1 schemas and accepted default overrides                    | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0002](tasks-001-038.md#bst-cfg-0002) | Apply scoped configuration change plans with drain and reprobe                   | M02   | DRAFT          | NOT_RUN    |
| [BST-APP-0005](tasks-001-038.md#bst-app-0005) | Compose scoped services and committed-event consumers                            | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0006](tasks-001-038.md#bst-app-0006) | Implement Application shell owner repository and lifecycle                       | M01   | DRAFT          | NOT_RUN    |
| [BST-ACC-0001](tasks-039-079.md#bst-acc-0001) | Implement Accounts owner repository and lifecycle                                | M03   | DRAFT          | NOT_RUN    |
| [BST-ANI-0001](tasks-039-079.md#bst-ani-0001) | Implement Anisette owner repository and lifecycle                                | M04   | DRAFT          | NOT_RUN    |
| [BST-DEV-0001](tasks-158-196.md#bst-dev-0001) | Implement Device connectivity owner repository and lifecycle                     | M10   | DRAFT          | NOT_RUN    |
| [BST-IDN-0001](tasks-080-119.md#bst-idn-0001) | Implement Signing identities owner repository and lifecycle                      | M06   | DRAFT          | NOT_RUN    |
| [BST-POR-0001](tasks-080-119.md#bst-por-0001) | Implement Developer Portal owner repository and lifecycle                        | M05   | DRAFT          | NOT_RUN    |
| [BST-PRV-0001](tasks-080-119.md#bst-prv-0001) | Implement Provisioning owner repository and lifecycle                            | M07   | DRAFT          | NOT_RUN    |
| [BST-ART-0001](tasks-120-157.md#bst-art-0001) | Implement Artifacts and signing owner repository and lifecycle                   | M08   | DRAFT          | NOT_RUN    |
| [BST-CAT-0001](tasks-120-157.md#bst-cat-0001) | Implement Sources and catalog owner repository and lifecycle                     | M09   | DRAFT          | NOT_RUN    |
| [BST-OPS-0002](tasks-197-233.md#bst-ops-0002) | Implement Application operations owner repository and lifecycle                  | M11   | DRAFT          | NOT_RUN    |
| [BST-BAK-0001](tasks-197-233.md#bst-bak-0001) | Implement Backup and recovery owner repository and lifecycle                     | M12   | DRAFT          | NOT_RUN    |
| [BST-JIT-0001](tasks-234-273.md#bst-jit-0001) | Implement Developer tools owner repository and lifecycle                         | M13   | DRAFT          | NOT_RUN    |
| [BST-BGD-0001](tasks-234-273.md#bst-bgd-0001) | Implement Background execution owner repository and lifecycle                    | M14   | DRAFT          | NOT_RUN    |
| [BST-NTF-0001](tasks-234-273.md#bst-ntf-0001) | Implement Notifications owner repository and lifecycle                           | M15   | DRAFT          | NOT_RUN    |
| [BST-CFG-0003](tasks-039-079.md#bst-cfg-0003) | Implement Configuration owner repository and lifecycle                           | M02   | DRAFT          | NOT_RUN    |
| [BST-WGT-0001](tasks-234-273.md#bst-wgt-0001) | Implement Widgets owner repository and lifecycle                                 | M16   | DRAFT          | NOT_RUN    |
| [BST-DIA-0001](tasks-274-313.md#bst-dia-0001) | Implement Diagnostics owner repository and lifecycle                             | M18   | DRAFT          | NOT_RUN    |
| [BST-DEV-0002](tasks-158-196.md#bst-dev-0002) | Qualify and build iOS15 IDevice artifacts                                        | M10   | READY          | NOT_RUN    |
| [BST-DEV-0003](tasks-158-196.md#bst-dev-0003) | Implement allocator-aware native owners and serial blocking execution            | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0004](tasks-158-196.md#bst-dev-0004) | Repair IDevice Lockdown and RP peer authentication                               | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0005](tasks-158-196.md#bst-dev-0005) | Expose installed-app and profile readback through exact FFI                      | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0006](tasks-158-196.md#bst-dev-0006) | Factor Minimuxer selected products and preserve capability gateway               | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0007](tasks-158-196.md#bst-dev-0007) | Repair and qualify explicit libimobiledevice backend                             | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0008](tasks-158-196.md#bst-dev-0008) | Repair and qualify RemotePairingKit native path                                  | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0009](tasks-158-196.md#bst-dev-0009) | Repair and qualify optional EMProxy product                                      | M10   | DRAFT          | NOT_RUN    |
| [BST-ACC-0002](tasks-039-079.md#bst-acc-0002) | Establish GSA/SRP proof and crypto baseline before account use                   | M03   | DRAFT          | NOT_RUN    |
| [BST-ANI-0002](tasks-039-079.md#bst-ani-0002) | Separate remote Anisette models/client from unconditional native products        | M04   | DRAFT          | NOT_RUN    |
| [BST-ANI-0003](tasks-039-079.md#bst-ani-0003) | Investigate local emulator capability and GPL combination evidence               | M04   | READY          | NOT_RUN    |
| [BST-ANI-0004](tasks-080-119.md#bst-ani-0004) | Build and qualify the legally selected iOS15 emulator path                       | M04   | BLOCKED        | BLOCKED    |
| [BST-ANI-0005](tasks-080-119.md#bst-ani-0005) | Investigate ADI provenance and use rights                                        | M04   | READY          | NOT_RUN    |
| [BST-ANI-0006](tasks-080-119.md#bst-ani-0006) | Integrate only qualified local/native and remoteODA execution                    | M04   | BLOCKED        | BLOCKED    |
| [BST-ART-0002](tasks-120-157.md#bst-art-0002) | Adapt ZIPFoundation with confined streaming archive policy                       | M08   | DRAFT          | NOT_RUN    |
| [BST-ART-0003](tasks-120-157.md#bst-art-0003) | Repair bounded Mach-O, FAT64 and signature-layout primitives                     | M08   | DRAFT          | NOT_RUN    |
| [BST-ART-0004](tasks-120-157.md#bst-art-0004) | Repair DER entitlement and designated-requirement encoding                       | M08   | DRAFT          | NOT_RUN    |
| [BST-ART-0005](tasks-120-157.md#bst-art-0005) | Repair contained nested resource signing and transactional output                | M08   | DRAFT          | NOT_RUN    |
| [BST-ART-0006](tasks-120-157.md#bst-art-0006) | Implement independent full signed-output verification                            | M08   | DRAFT          | NOT_RUN    |
| [BST-IDN-0002](tasks-080-119.md#bst-idn-0002) | Implement protected interoperable PKCS12 import/export                           | M06   | DRAFT          | NOT_RUN    |
| [BST-IDN-0003](tasks-080-119.md#bst-idn-0003) | Implement authenticated BSTX v1 protected transfer codec                         | M06   | DRAFT          | NOT_RUN    |
| [BST-BAK-0002](tasks-197-233.md#bst-bak-0002) | Stage and atomically publish owner-approved account transfers                    | M12   | DRAFT          | NOT_RUN    |
| [BST-BAK-0003](tasks-197-233.md#bst-bak-0003) | Create minimal separate backup helper target and scoped wire DTO                 | M12   | DRAFT          | NOT_RUN    |
| [BST-BAK-0004](tasks-197-233.md#bst-bak-0004) | Qualify helper launch and container/group continuity                             | M12   | DRAFT          | NOT_RUN    |
| [BST-BAK-0005](tasks-197-233.md#bst-bak-0005) | Implement streaming authenticated BSTB v1 backup portability                     | M12   | DRAFT          | NOT_RUN    |
| [BST-CFG-0004](tasks-039-079.md#bst-cfg-0004) | Implement m01 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0005](tasks-039-079.md#bst-cfg-0005) | Implement m03 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0006](tasks-039-079.md#bst-cfg-0006) | Implement provider setting schema, migration and owner delivery                  | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0007](tasks-039-079.md#bst-cfg-0007) | Implement m13 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0008](tasks-039-079.md#bst-cfg-0008) | Implement m14 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0009](tasks-039-079.md#bst-cfg-0009) | Implement m10 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0010](tasks-039-079.md#bst-cfg-0010) | Implement m11 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0011](tasks-039-079.md#bst-cfg-0011) | Implement m12 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0012](tasks-039-079.md#bst-cfg-0012) | Implement m18 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0013](tasks-039-079.md#bst-cfg-0013) | Implement m05 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0014](tasks-039-079.md#bst-cfg-0014) | Implement m09 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0015](tasks-039-079.md#bst-cfg-0015) | Implement m08 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0016](tasks-039-079.md#bst-cfg-0016) | Implement m07 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0017](tasks-039-079.md#bst-cfg-0017) | Implement m06 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0018](tasks-039-079.md#bst-cfg-0018) | Implement m17 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0019](tasks-039-079.md#bst-cfg-0019) | Implement m15 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0020](tasks-039-079.md#bst-cfg-0020) | Implement appleheaders setting schema, migration and owner delivery              | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0021](tasks-039-079.md#bst-cfg-0021) | Implement m16 setting schema, migration and owner delivery                       | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0022](tasks-039-079.md#bst-cfg-0022) | Implement logging setting schema, migration and owner delivery                   | M02   | DRAFT          | NOT_RUN    |
| [BST-CFG-0023](tasks-039-079.md#bst-cfg-0023) | Implement session setting schema, migration and owner delivery                   | M02   | DRAFT          | NOT_RUN    |
| [BST-APP-0007](tasks-001-038.md#bst-app-0007) | First-launch identity hygiene                                                    | M01   | DRAFT          | BLOCKED    |
| [BST-APP-0008](tasks-001-038.md#bst-app-0008) | Boot dependency initialization                                                   | M01   | DRAFT          | BLOCKED    |
| [BST-APP-0009](tasks-001-038.md#bst-app-0009) | Onboarding pages and replay                                                      | M01   | DRAFT          | BLOCKED    |
| [BST-OPS-0003](tasks-197-233.md#bst-ops-0003) | Foreground reconciliation                                                        | M11   | DRAFT          | BLOCKED    |
| [BST-BGD-0002](tasks-234-273.md#bst-bgd-0002) | Suspension and termination                                                       | M14   | DRAFT          | BLOCKED    |
| [BST-APP-0010](tasks-001-038.md#bst-app-0010) | Deep-link installation                                                           | M01   | DRAFT          | BLOCKED    |
| [BST-CAT-0002](tasks-120-157.md#bst-cat-0002) | Deep-link source addition                                                        | M09   | DRAFT          | BLOCKED    |
| [BST-DEV-0010](tasks-158-196.md#bst-dev-0010) | Pairing export callback                                                          | M10   | DRAFT          | BLOCKED    |
| [BST-IDN-0004](tasks-080-119.md#bst-idn-0004) | Certificate export callback                                                      | M06   | DRAFT          | BLOCKED    |
| [BST-BAK-0006](tasks-197-233.md#bst-bak-0006) | Backup result callback                                                           | M12   | DRAFT          | BLOCKED    |
| [BST-ART-0007](tasks-120-157.md#bst-art-0007) | Document and URL import                                                          | M08   | DRAFT          | BLOCKED    |
| [BST-DEV-0011](tasks-158-196.md#bst-dev-0011) | Pairing file import                                                              | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0012](tasks-158-196.md#bst-dev-0012) | Pairing protocol selection                                                       | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0013](tasks-158-196.md#bst-dev-0013) | Pairing inspection, edit and removal                                             | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0014](tasks-158-196.md#bst-dev-0014) | Wireless pairing client                                                          | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0015](tasks-158-196.md#bst-dev-0015) | Wireless pairing server                                                          | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0016](tasks-158-196.md#bst-dev-0016) | Bonjour service discovery                                                        | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0017](tasks-158-196.md#bst-dev-0017) | Device identity lookup                                                           | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0018](tasks-158-196.md#bst-dev-0018) | Device readiness                                                                 | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0019](tasks-158-196.md#bst-dev-0019) | External LocalDevVPN setup                                                       | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0020](tasks-158-196.md#bst-dev-0020) | Local route override                                                             | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0021](tasks-158-196.md#bst-dev-0021) | Remote-server mode                                                               | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0022](tasks-158-196.md#bst-dev-0022) | RP port override and retry                                                       | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0023](tasks-158-196.md#bst-dev-0023) | Backend selection                                                                | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0024](tasks-158-196.md#bst-dev-0024) | EMProxy WireGuard compatibility                                                  | M10   | DRAFT          | BLOCKED    |
| [BST-DEV-0025](tasks-158-196.md#bst-dev-0025) | Readiness recovery and reconnect                                                 | M10   | DRAFT          | BLOCKED    |
| [BST-ACC-0003](tasks-039-079.md#bst-acc-0003) | Apple credential sign-in                                                         | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0004](tasks-039-079.md#bst-acc-0004) | Two-factor methods                                                               | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0005](tasks-039-079.md#bst-acc-0005) | Account repair                                                                   | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0006](tasks-039-079.md#bst-acc-0006) | Team selection                                                                   | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0007](tasks-039-079.md#bst-acc-0007) | Session restore and expiry                                                       | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0008](tasks-039-079.md#bst-acc-0008) | Account switching                                                                | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0009](tasks-039-079.md#bst-acc-0009) | Logout retention                                                                 | M03   | DRAFT          | BLOCKED    |
| [BST-ANI-0007](tasks-080-119.md#bst-ani-0007) | Anisette remote acquisition                                                      | M04   | DRAFT          | BLOCKED    |
| [BST-ANI-0008](tasks-080-119.md#bst-ani-0008) | On-device anisette                                                               | M04   | DRAFT          | BLOCKED    |
| [BST-ANI-0009](tasks-080-119.md#bst-ani-0009) | Anisette registry and offline list                                               | M04   | DRAFT          | BLOCKED    |
| [BST-ANI-0010](tasks-080-119.md#bst-ani-0010) | Anisette header customization                                                    | M04   | DRAFT          | BLOCKED    |
| [BST-ANI-0011](tasks-080-119.md#bst-ani-0011) | ADI reset and retention                                                          | M04   | DRAFT          | BLOCKED    |
| [BST-ACC-0010](tasks-039-079.md#bst-acc-0010) | Apple client header customization                                                | M03   | DRAFT          | BLOCKED    |
| [BST-ACC-0011](tasks-039-079.md#bst-acc-0011) | Account configuration bootstrap                                                  | M03   | DRAFT          | BLOCKED    |
| [BST-BAK-0007](tasks-197-233.md#bst-bak-0007) | Account backup export/import                                                     | M12   | DRAFT          | BLOCKED    |
| [BST-DIA-0002](tasks-274-313.md#bst-dia-0002) | Debug account JSON transfer                                                      | M18   | DRAFT          | BLOCKED    |
| [BST-IDN-0005](tasks-080-119.md#bst-idn-0005) | Certificate discovery                                                            | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0006](tasks-080-119.md#bst-idn-0006) | Certificate creation                                                             | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0007](tasks-080-119.md#bst-idn-0007) | Certificate reuse                                                                | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0008](tasks-080-119.md#bst-idn-0008) | Certificate revocation                                                           | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0009](tasks-080-119.md#bst-idn-0009) | Certificate expiration/status                                                    | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0010](tasks-080-119.md#bst-idn-0010) | P12 identity import                                                              | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0011](tasks-080-119.md#bst-idn-0011) | P12 identity export                                                              | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0012](tasks-080-119.md#bst-idn-0012) | Private key inspection and editing                                               | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0013](tasks-080-119.md#bst-idn-0013) | Signing identity persistence                                                     | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0014](tasks-080-119.md#bst-idn-0014) | Running signature diagnostics                                                    | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0015](tasks-080-119.md#bst-idn-0015) | Embedded identity convention                                                     | M06   | DRAFT          | BLOCKED    |
| [BST-IDN-0016](tasks-080-119.md#bst-idn-0016) | Custom certificate assignment                                                    | M06   | DRAFT          | BLOCKED    |
| [BST-POR-0002](tasks-080-119.md#bst-por-0002) | Device registration                                                              | M05   | DRAFT          | BLOCKED    |
| [BST-PRV-0002](tasks-080-119.md#bst-prv-0002) | App ID creation and reuse                                                        | M07   | DRAFT          | BLOCKED    |
| [BST-PRV-0003](tasks-080-119.md#bst-prv-0003) | Entitlement capability registration                                              | M07   | DRAFT          | BLOCKED    |
| [BST-PRV-0004](tasks-080-119.md#bst-prv-0004) | App Group provisioning                                                           | M07   | DRAFT          | BLOCKED    |
| [BST-PRV-0005](tasks-080-119.md#bst-prv-0005) | Main and extension profiles                                                      | M07   | DRAFT          | BLOCKED    |
| [BST-PRV-0006](tasks-080-119.md#bst-prv-0006) | Manual profile assignment                                                        | M07   | DRAFT          | BLOCKED    |
| [BST-POR-0003](tasks-080-119.md#bst-por-0003) | Manual profile portal CRUD                                                       | M05   | DRAFT          | BLOCKED    |
| [BST-POR-0004](tasks-080-119.md#bst-por-0004) | Manual App ID management                                                         | M05   | DRAFT          | BLOCKED    |
| [BST-POR-0005](tasks-080-119.md#bst-por-0005) | Manual App Group management                                                      | M05   | DRAFT          | BLOCKED    |
| [BST-POR-0006](tasks-080-119.md#bst-por-0006) | Manual developer-device CRUD                                                     | M05   | DRAFT          | BLOCKED    |
| [BST-PRV-0007](tasks-120-157.md#bst-prv-0007) | Profile dump/install/remove                                                      | M07   | DRAFT          | BLOCKED    |
| [BST-ART-0008](tasks-120-157.md#bst-art-0008) | IPA and app-directory acquisition                                                | M08   | DRAFT          | BLOCKED    |
| [BST-CAT-0003](tasks-120-157.md#bst-cat-0003) | Source release selection                                                         | M09   | DRAFT          | BLOCKED    |
| [BST-ART-0009](tasks-120-157.md#bst-art-0009) | IPA declared dependency download                                                 | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0010](tasks-120-157.md#bst-art-0010) | Metadata inspection                                                              | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0011](tasks-120-157.md#bst-art-0011) | Source integrity verification                                                    | M08   | DRAFT          | BLOCKED    |
| [BST-OPS-0004](tasks-197-233.md#bst-ops-0004) | Permission review                                                                | M11   | DRAFT          | BLOCKED    |
| [BST-ART-0012](tasks-120-157.md#bst-art-0012) | Original payload cache                                                           | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0013](tasks-120-157.md#bst-art-0013) | Per-job staging and cleanup                                                      | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0014](tasks-120-157.md#bst-art-0014) | Info.plist customization                                                         | M08   | DRAFT          | BLOCKED    |
| [BST-PRV-0008](tasks-120-157.md#bst-prv-0008) | Bundle identifier customization                                                  | M07   | DRAFT          | BLOCKED    |
| [BST-PRV-0009](tasks-120-157.md#bst-prv-0009) | Entitlements customization                                                       | M07   | DRAFT          | BLOCKED    |
| [BST-ART-0015](tasks-120-157.md#bst-art-0015) | App extension policy                                                             | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0016](tasks-120-157.md#bst-art-0016) | Alternate application icon                                                       | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0017](tasks-120-157.md#bst-art-0017) | Local signing and nested code                                                    | M08   | DRAFT          | BLOCKED    |
| [BST-ART-0018](tasks-120-157.md#bst-art-0018) | IPA repackaging and export                                                       | M08   | DRAFT          | BLOCKED    |
| [BST-DEV-0026](tasks-158-196.md#bst-dev-0026) | AFC artifact upload                                                              | M10   | DRAFT          | BLOCKED    |
| [BST-OPS-0005](tasks-197-233.md#bst-ops-0005) | Installation Proxy completion                                                    | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0006](tasks-197-233.md#bst-ops-0006) | Source-based installation                                                        | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0007](tasks-197-233.md#bst-ops-0007) | Local IPA installation                                                           | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0008](tasks-197-233.md#bst-ops-0008) | Install progress and cancellation                                                | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0009](tasks-197-233.md#bst-ops-0009) | Installed app detection                                                          | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0010](tasks-197-233.md#bst-ops-0010) | Installed details and expiration                                                 | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0011](tasks-197-233.md#bst-ops-0011) | Update detection and UI                                                          | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0012](tasks-197-233.md#bst-ops-0012) | Reinstall from cache or source                                                   | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0013](tasks-197-233.md#bst-ops-0013) | Full resign                                                                      | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0014](tasks-197-233.md#bst-ops-0014) | Self-install and self-update                                                     | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0015](tasks-197-233.md#bst-ops-0015) | Automatic open after install                                                     | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0016](tasks-197-233.md#bst-ops-0016) | Delete app from device                                                           | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0017](tasks-197-233.md#bst-ops-0017) | Remove tracked record                                                            | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0018](tasks-197-233.md#bst-ops-0018) | Active app limits                                                                | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0019](tasks-197-233.md#bst-ops-0019) | Manual app refresh                                                               | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0020](tasks-197-233.md#bst-ops-0020) | Refresh all and partial results                                                  | M11   | DRAFT          | BLOCKED    |
| [BST-BGD-0003](tasks-234-273.md#bst-bgd-0003) | Background eligible-app selection                                                | M14   | DRAFT          | BLOCKED    |
| [BST-BGD-0004](tasks-234-273.md#bst-bgd-0004) | Automatic/background refresh trigger                                             | M14   | DRAFT          | BLOCKED    |
| [BST-OPS-0021](tasks-197-233.md#bst-ops-0021) | Profile-only renewal                                                             | M11   | DRAFT          | BLOCKED    |
| [BST-OPS-0022](tasks-197-233.md#bst-ops-0022) | Certificate validation before refresh                                            | M11   | DRAFT          | BLOCKED    |
| [BST-BGD-0005](tasks-234-273.md#bst-bgd-0005) | Cellular refresh choreography                                                    | M14   | DRAFT          | BLOCKED    |
| [BST-OPS-0023](tasks-197-233.md#bst-ops-0023) | Refresh timing/history                                                           | M11   | DRAFT          | BLOCKED    |
| [BST-BGD-0006](tasks-234-273.md#bst-bgd-0006) | Background audio keepalive                                                       | M14   | DRAFT          | BLOCKED    |
| [BST-BGD-0007](tasks-234-273.md#bst-bgd-0007) | Background location keepalive                                                    | M14   | DRAFT          | BLOCKED    |
| [BST-BGD-0008](tasks-234-273.md#bst-bgd-0008) | Idle-timer management                                                            | M14   | DRAFT          | BLOCKED    |
| [BST-CAT-0004](tasks-120-157.md#bst-cat-0004) | Source discovery registry                                                        | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0005](tasks-120-157.md#bst-cat-0005) | Source add validation                                                            | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0006](tasks-120-157.md#bst-cat-0006) | Source refresh and per-source errors                                             | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0007](tasks-120-157.md#bst-cat-0007) | Source removal                                                                   | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0008](tasks-120-157.md#bst-cat-0008) | Legacy and modern source formats                                                 | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0009](tasks-120-157.md#bst-cat-0009) | Catalog app metadata                                                             | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0010](tasks-120-157.md#bst-cat-0010) | Versions and release notes                                                       | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0011](tasks-120-157.md#bst-cat-0011) | Screenshots and preview                                                          | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0012](tasks-158-196.md#bst-cat-0012) | Search, category and sorting                                                     | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0013](tasks-158-196.md#bst-cat-0013) | Featured and recently updated                                                    | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0014](tasks-158-196.md#bst-cat-0014) | Source detail and external links                                                 | M09   | DRAFT          | BLOCKED    |
| [BST-CAT-0015](tasks-158-196.md#bst-cat-0015) | News and linked installation                                                     | M09   | DRAFT          | BLOCKED    |
| [BST-NTF-0002](tasks-234-273.md#bst-ntf-0002) | Update and news notifications                                                    | M15   | DRAFT          | BLOCKED    |
| [BST-CAT-0016](tasks-158-196.md#bst-cat-0016) | Source authentication and pledge heritage                                        | M09   | DRAFT          | BLOCKED    |
| [BST-ART-0019](tasks-120-157.md#bst-art-0019) | Catalog icon and Markdown cache                                                  | M08   | DRAFT          | BLOCKED    |
| [BST-BAK-0008](tasks-234-273.md#bst-bak-0008) | App-data manual backup                                                           | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0009](tasks-234-273.md#bst-bak-0009) | Deactivation with backup                                                         | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0010](tasks-234-273.md#bst-bak-0010) | Activation with restore                                                          | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0011](tasks-234-273.md#bst-bak-0011) | Manual app-data restore                                                          | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0012](tasks-234-273.md#bst-bak-0012) | Backup content semantics                                                         | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0013](tasks-234-273.md#bst-bak-0013) | Backup temporary promotion                                                       | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0014](tasks-234-273.md#bst-bak-0014) | Backup import/export                                                             | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0015](tasks-234-273.md#bst-bak-0015) | Helper callback and progress                                                     | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0016](tasks-234-273.md#bst-bak-0016) | Legacy deactivation/activation                                                   | M12   | DRAFT          | BLOCKED    |
| [BST-BAK-0017](tasks-234-273.md#bst-bak-0017) | Backup settings placeholders                                                     | M12   | DRAFT          | BLOCKED    |
| [BST-JIT-0002](tasks-234-273.md#bst-jit-0002) | Direct device JIT                                                                | M13   | DRAFT          | BLOCKED    |
| [BST-JIT-0003](tasks-234-273.md#bst-jit-0003) | JIT protocol selection                                                           | M13   | DRAFT          | BLOCKED    |
| [BST-JIT-0004](tasks-234-273.md#bst-jit-0004) | SideJITServer integration                                                        | M13   | DRAFT          | BLOCKED    |
| [BST-JIT-0005](tasks-234-273.md#bst-jit-0005) | DDI acquisition and mounting                                                     | M13   | DRAFT          | BLOCKED    |
| [BST-JIT-0006](tasks-234-273.md#bst-jit-0006) | Developer Mode and permissions                                                   | M13   | DRAFT          | BLOCKED    |
| [BST-NTF-0003](tasks-234-273.md#bst-ntf-0003) | JIT success/error reporting                                                      | M15   | DRAFT          | BLOCKED    |
| [BST-WGT-0002](tasks-274-313.md#bst-wgt-0002) | App detail widget                                                                | M16   | DRAFT          | BLOCKED    |
| [BST-WGT-0003](tasks-274-313.md#bst-wgt-0003) | Lock Screen widgets                                                              | M16   | DRAFT          | BLOCKED    |
| [BST-WGT-0004](tasks-274-313.md#bst-wgt-0004) | Active Apps widget                                                               | M16   | DRAFT          | BLOCKED    |
| [BST-WGT-0005](tasks-274-313.md#bst-wgt-0005) | Widget snapshot publication                                                      | M16   | DRAFT          | BLOCKED    |
| [BST-WGT-0006](tasks-274-313.md#bst-wgt-0006) | Widget timelines and reload                                                      | M16   | DRAFT          | BLOCKED    |
| [BST-WGT-0007](tasks-274-313.md#bst-wgt-0007) | Widget selection and pagination intents                                          | M16   | DRAFT          | BLOCKED    |
| [BST-BGD-0009](tasks-234-273.md#bst-bgd-0009) | Widget refresh routing                                                           | M14   | DRAFT          | BLOCKED    |
| [BST-BGD-0010](tasks-234-273.md#bst-bgd-0010) | Siri/Shortcuts refresh                                                           | M14   | DRAFT          | BLOCKED    |
| [BST-OPS-0024](tasks-197-233.md#bst-ops-0024) | Install IPA shortcut                                                             | M11   | DRAFT          | BLOCKED    |
| [BST-APP-0011](tasks-001-038.md#bst-app-0011) | View app and shortcut donation                                                   | M01   | DRAFT          | BLOCKED    |
| [BST-NTF-0004](tasks-234-273.md#bst-ntf-0004) | Notification authorization                                                       | M15   | DRAFT          | BLOCKED    |
| [BST-NTF-0005](tasks-234-273.md#bst-ntf-0005) | Expiration warning milestones                                                    | M15   | DRAFT          | BLOCKED    |
| [BST-NTF-0006](tasks-234-273.md#bst-ntf-0006) | Refresh result notifications                                                     | M15   | DRAFT          | BLOCKED    |
| [BST-NTF-0007](tasks-234-273.md#bst-ntf-0007) | Install/update results                                                           | M15   | DRAFT          | BLOCKED    |
| [BST-DIA-0003](tasks-274-313.md#bst-dia-0003) | Logging and rotation                                                             | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0004](tasks-274-313.md#bst-dia-0004) | Error history and refresh attempts                                               | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0005](tasks-274-313.md#bst-dia-0005) | Health diagnostics                                                               | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0006](tasks-274-313.md#bst-dia-0006) | Storage explorer and export                                                      | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0007](tasks-274-313.md#bst-dia-0007) | Bundle resource inspection                                                       | M18   | DRAFT          | BLOCKED    |
| [BST-ART-0020](tasks-120-157.md#bst-art-0020) | Cache maintenance                                                                | M08   | DRAFT          | BLOCKED    |
| [BST-DIA-0008](tasks-274-313.md#bst-dia-0008) | Database diagnostics and reset                                                   | M18   | DRAFT          | BLOCKED    |
| [BST-PST-0007](tasks-274-313.md#bst-pst-0007) | Keychain maintenance                                                             | M17   | DRAFT          | BLOCKED    |
| [BST-DIA-0009](tasks-274-313.md#bst-dia-0009) | Profile diagnostics export                                                       | M18   | DRAFT          | BLOCKED    |
| [BST-CFG-0024](tasks-039-079.md#bst-cfg-0024) | Configuration import/export/reset                                                | M02   | DRAFT          | BLOCKED    |
| [BST-DIA-0010](tasks-274-313.md#bst-dia-0010) | Diagnostic feature visibility                                                    | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0011](tasks-274-313.md#bst-dia-0011) | Per-operation logging controls                                                   | M18   | DRAFT          | BLOCKED    |
| [BST-APP-0012](tasks-001-038.md#bst-app-0012) | Themes and alternate byStore icon                                                | M01   | DRAFT          | BLOCKED    |
| [BST-APP-0013](tasks-001-038.md#bst-app-0013) | Support, feedback and licenses                                                   | M01   | DRAFT          | BLOCKED    |
| [BST-APP-0014](tasks-001-038.md#bst-app-0014) | Build variants and entitlements                                                  | M01   | DRAFT          | BLOCKED    |
| [BST-PST-0008](tasks-274-313.md#bst-pst-0008) | Persistent migrations and shared state                                           | M17   | DRAFT          | BLOCKED    |
| [BST-DEV-0027](tasks-158-196.md#bst-dev-0027) | tvOS file transfer                                                               | M10   | DRAFT          | BLOCKED    |
| [BST-WGT-0008](tasks-274-313.md#bst-wgt-0008) | tvOS Top Shelf                                                                   | M16   | DRAFT          | BLOCKED    |
| [BST-CFG-0025](tasks-039-079.md#bst-cfg-0025) | Unconsumed compatibility settings                                                | M02   | DRAFT          | BLOCKED    |
| [BST-JIT-0007](tasks-234-273.md#bst-jit-0007) | SideJIT diagnostics and response inspector                                       | M13   | DRAFT          | BLOCKED    |
| [BST-CAT-0017](tasks-158-196.md#bst-cat-0017) | Conditional source flavor validation                                             | M09   | DRAFT          | BLOCKED    |
| [BST-DIA-0012](tasks-274-313.md#bst-dia-0012) | Storage Explorer deletion                                                        | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0013](tasks-274-313.md#bst-dia-0013) | Storage Explorer renaming                                                        | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0014](tasks-274-313.md#bst-dia-0014) | Storage Explorer copy and paste                                                  | M18   | DRAFT          | BLOCKED    |
| [BST-DIA-0015](tasks-274-313.md#bst-dia-0015) | Console and widget log analysis                                                  | M18   | DRAFT          | BLOCKED    |
| [BST-BAK-0018](tasks-234-273.md#bst-bak-0018) | Previous backup recovery and deletion                                            | M12   | DRAFT          | BLOCKED    |
| [BST-ART-0021](tasks-120-157.md#bst-art-0021) | Cache item export and sharing                                                    | M08   | DRAFT          | BLOCKED    |
| [BST-CFG-0026](tasks-039-079.md#bst-cfg-0026) | Configuration editor presentation modes                                          | M02   | DRAFT          | BLOCKED    |
| [BST-APP-0015](tasks-001-038.md#bst-app-0015) | Build independent navigation and decision presentation                           | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0016](tasks-001-038.md#bst-app-0016) | Present account, challenge, repair and team workflows                            | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0017](tasks-001-038.md#bst-app-0017) | Present provider consent, registry and configuration editors                     | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0018](tasks-001-038.md#bst-app-0018) | Present certificates, keys and protected import/export                           | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0019](tasks-001-038.md#bst-app-0019) | Present Developer Portal resource tools                                          | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0020](tasks-001-038.md#bst-app-0020) | Present browse, search, categories and featured releases                         | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0021](tasks-001-038.md#bst-app-0021) | Present screenshots, release notes, news and outbound links                      | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0022](tasks-001-038.md#bst-app-0022) | Present installed slots, updates and operation outcomes                          | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0023](tasks-001-038.md#bst-app-0023) | Present per-bundle customization and profile editors                             | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0024](tasks-001-038.md#bst-app-0024) | Present pairing, route and backend readiness tools                               | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0025](tasks-001-038.md#bst-app-0025) | Present backup/restore, activation and transfer recovery                         | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0026](tasks-001-038.md#bst-app-0026) | Present JIT, DDI and server diagnostics                                          | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0027](tasks-001-038.md#bst-app-0027) | Present typed settings, compatibility and personalization                        | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0028](tasks-001-038.md#bst-app-0028) | Present health, logs, resources and scoped maintenance                           | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0029](tasks-001-038.md#bst-app-0029) | Qualify independent UI accessibility and localization                            | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0001](tasks-274-313.md#bst-val-0001) | Record final source/license and release profile                                  | M01   | BLOCKED        | BLOCKED    |
| [BST-VAL-0002](tasks-274-313.md#bst-val-0002) | Qualify exact copied/adapted grants and notices                                  | M01   | READY          | NOT_RUN    |
| [BST-VAL-0003](tasks-274-313.md#bst-val-0003) | Qualify exact Rust/native target and feature closure                             | M17   | DRAFT          | NOT_RUN    |
| [BST-VAL-0004](tasks-274-313.md#bst-val-0004) | Qualify optional C/OpenSSL licensing and relink deliverables                     | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0005](tasks-274-313.md#bst-val-0005) | Qualify all ten BIN records and selected artifact correspondences                | M17   | DRAFT          | NOT_RUN    |
| [BST-VAL-0006](tasks-274-313.md#bst-val-0006) | Qualify ADI rights and integrity evidence per mode                               | M01   | BLOCKED        | BLOCKED    |
| [BST-VAL-0007](tasks-314-351.md#bst-val-0007) | Qualify chosen distribution channel and installation terms                       | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0008](tasks-314-351.md#bst-val-0008) | Inventory planned assets, external apps and IPA handling                         | M01   | READY          | NOT_RUN    |
| [BST-VAL-0009](tasks-314-351.md#bst-val-0009) | Inventory and pin build tooling and generated inputs                             | M17   | READY          | NOT_RUN    |
| [BST-VAL-0010](tasks-314-351.md#bst-val-0010) | Assemble per-target notices, SBOM and corresponding source                       | M17   | DRAFT          | NOT_RUN    |
| [BST-VAL-0011](tasks-314-351.md#bst-val-0011) | Pure domain and operation invariants                                             | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0012](tasks-314-351.md#bst-val-0012) | Authentication proof, challenge and session regressions                          | M03   | DRAFT          | NOT_RUN    |
| [BST-VAL-0013](tasks-314-351.md#bst-val-0013) | Provider trust, state and mode regressions                                       | M04   | DRAFT          | NOT_RUN    |
| [BST-VAL-0014](tasks-314-351.md#bst-val-0014) | Identity, protected transfer and profile regressions                             | M06   | DRAFT          | NOT_RUN    |
| [BST-VAL-0015](tasks-314-351.md#bst-val-0015) | Archive, acquisition and path-confinement regressions                            | M08   | DRAFT          | NOT_RUN    |
| [BST-VAL-0016](tasks-314-351.md#bst-val-0016) | Independent signing equivalence corpus                                           | M08   | DRAFT          | NOT_RUN    |
| [BST-VAL-0017](tasks-314-351.md#bst-val-0017) | Native ABI, protocol and lifetime regressions                                    | M10   | DRAFT          | NOT_RUN    |
| [BST-VAL-0018](tasks-314-351.md#bst-val-0018) | Install journal and unknown-effect recovery regressions                          | M11   | DRAFT          | NOT_RUN    |
| [BST-VAL-0019](tasks-314-351.md#bst-val-0019) | Profile-only and full-resign separation regressions                              | M11   | DRAFT          | NOT_RUN    |
| [BST-VAL-0020](tasks-314-351.md#bst-val-0020) | Catalog schema, identity and update regressions                                  | M09   | DRAFT          | NOT_RUN    |
| [BST-VAL-0021](tasks-314-351.md#bst-val-0021) | Backup/helper/restore and previous-generation regressions                        | M12   | DRAFT          | NOT_RUN    |
| [BST-VAL-0022](tasks-314-351.md#bst-val-0022) | JIT/DDI and server protocol regressions                                          | M13   | DRAFT          | NOT_RUN    |
| [BST-VAL-0023](tasks-314-351.md#bst-val-0023) | Budget, cellular and notification regressions                                    | M14   | DRAFT          | NOT_RUN    |
| [BST-VAL-0024](tasks-314-351.md#bst-val-0024) | Widget, intent and independent UI regressions                                    | M16   | DRAFT          | NOT_RUN    |
| [BST-VAL-0025](tasks-314-351.md#bst-val-0025) | Persistence, security and redaction regressions                                  | M17   | DRAFT          | NOT_RUN    |
| [BST-VAL-0026](tasks-314-351.md#bst-val-0026) | Build, target and release compliance regressions                                 | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0027](tasks-314-351.md#bst-val-0027) | Qualify G01: Platform/toolchain                                                  | M01   | BLOCKED        | BLOCKED    |
| [BST-VAL-0028](tasks-314-351.md#bst-val-0028) | Qualify G02: Account/Apple services                                              | M03   | BLOCKED        | BLOCKED    |
| [BST-VAL-0029](tasks-314-351.md#bst-val-0029) | Qualify G03: Anisette                                                            | M04   | BLOCKED        | BLOCKED    |
| [BST-VAL-0030](tasks-314-351.md#bst-val-0030) | Qualify G04: Identity and output                                                 | M08   | BLOCKED        | BLOCKED    |
| [BST-VAL-0031](tasks-314-351.md#bst-val-0031) | Qualify G05: Route and pairing                                                   | M10   | BLOCKED        | BLOCKED    |
| [BST-VAL-0032](tasks-314-351.md#bst-val-0032) | Qualify G06: Device backend                                                      | M10   | BLOCKED        | BLOCKED    |
| [BST-VAL-0033](tasks-314-351.md#bst-val-0033) | Qualify G07: Refresh and expiration                                              | M11   | BLOCKED        | BLOCKED    |
| [BST-VAL-0034](tasks-314-351.md#bst-val-0034) | Qualify G08: Self-update/continuity                                              | M11   | BLOCKED        | BLOCKED    |
| [BST-VAL-0035](tasks-314-351.md#bst-val-0035) | Qualify G09: Backup and helper                                                   | M12   | BLOCKED        | BLOCKED    |
| [BST-VAL-0036](tasks-314-351.md#bst-val-0036) | Qualify G10: JIT/DDI                                                             | M13   | BLOCKED        | BLOCKED    |
| [BST-VAL-0037](tasks-314-351.md#bst-val-0037) | Qualify G11: Background/lifecycle                                                | M14   | BLOCKED        | BLOCKED    |
| [BST-VAL-0038](tasks-314-351.md#bst-val-0038) | Qualify G12: Widgets and intents                                                 | M16   | BLOCKED        | BLOCKED    |
| [BST-VAL-0039](tasks-314-351.md#bst-val-0039) | Qualify G13: Input/security                                                      | M17   | DRAFT          | NOT_RUN    |
| [BST-VAL-0040](tasks-314-351.md#bst-val-0040) | Qualify G14: Distribution/compatibility                                          | M01   | BLOCKED        | BLOCKED    |
| [BST-APP-0030](tasks-001-038.md#bst-app-0030) | Freeze deployable product, URL, Keychain and group namespaces                    | M01   | BLOCKED        | BLOCKED    |
| [BST-WGT-0009](tasks-274-313.md#bst-wgt-0009) | Implement and qualify separate tvOS Top Shelf target and app route               | M16   | BLOCKED        | BLOCKED    |
| [BST-VAL-0041](tasks-314-351.md#bst-val-0041) | Qualify main app, helper and widget as distinct release targets                  | M01   | DRAFT          | NOT_RUN    |
| [BST-VAL-0042](tasks-314-351.md#bst-val-0042) | Verify final IPA packaging and clean-install/update continuity                   | M01   | BLOCKED        | BLOCKED    |
| [BST-VAL-0043](tasks-314-351.md#bst-val-0043) | Demonstrate complete retained functionality and qualified distribution           | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0031](tasks-001-038.md#bst-app-0031) | Implement AppShell public values and ports                                       | M01   | DRAFT          | NOT_RUN    |
| [BST-CFG-0027](tasks-039-079.md#bst-cfg-0027) | Implement Configuration public values and ports                                  | M02   | DRAFT          | NOT_RUN    |
| [BST-ACC-0012](tasks-039-079.md#bst-acc-0012) | Implement Accounts public values and ports                                       | M03   | DRAFT          | NOT_RUN    |
| [BST-ANI-0012](tasks-080-119.md#bst-ani-0012) | Implement Anisette public values and ports                                       | M04   | DRAFT          | NOT_RUN    |
| [BST-POR-0007](tasks-080-119.md#bst-por-0007) | Implement Portal public values and ports                                         | M05   | DRAFT          | NOT_RUN    |
| [BST-IDN-0017](tasks-080-119.md#bst-idn-0017) | Implement Identities public values and ports                                     | M06   | DRAFT          | NOT_RUN    |
| [BST-PRV-0010](tasks-120-157.md#bst-prv-0010) | Implement Provisioning public values and ports                                   | M07   | DRAFT          | NOT_RUN    |
| [BST-ART-0022](tasks-120-157.md#bst-art-0022) | Implement Artifacts public values and ports                                      | M08   | DRAFT          | NOT_RUN    |
| [BST-CAT-0018](tasks-158-196.md#bst-cat-0018) | Implement Catalog public values and ports                                        | M09   | DRAFT          | NOT_RUN    |
| [BST-DEV-0028](tasks-158-196.md#bst-dev-0028) | Implement DeviceConnectivity public values and ports                             | M10   | DRAFT          | NOT_RUN    |
| [BST-OPS-0025](tasks-197-233.md#bst-ops-0025) | Implement AppManagement public values and ports                                  | M11   | DRAFT          | NOT_RUN    |
| [BST-BAK-0019](tasks-234-273.md#bst-bak-0019) | Implement Backups public values and ports                                        | M12   | DRAFT          | NOT_RUN    |
| [BST-JIT-0008](tasks-234-273.md#bst-jit-0008) | Implement DeveloperTools public values and ports                                 | M13   | DRAFT          | NOT_RUN    |
| [BST-BGD-0011](tasks-234-273.md#bst-bgd-0011) | Implement Background public values and ports                                     | M14   | DRAFT          | NOT_RUN    |
| [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008) | Implement Notifications public values and ports                                  | M15   | DRAFT          | NOT_RUN    |
| [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010) | Implement WidgetBridge public values and ports                                   | M16   | DRAFT          | NOT_RUN    |
| [BST-PST-0009](tasks-274-313.md#bst-pst-0009) | Implement PersistenceSecurity public values and ports                            | M17   | DRAFT          | NOT_RUN    |
| [BST-DIA-0016](tasks-274-313.md#bst-dia-0016) | Implement Diagnostics public values and ports                                    | M18   | DRAFT          | NOT_RUN    |
| [BST-DEV-0029](tasks-158-196.md#bst-dev-0029) | Repair RPK peer proof and pair-state completion                                  | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0030](tasks-158-196.md#bst-dev-0030) | Bound RPK packet, RSD and service parsing                                        | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0031](tasks-158-196.md#bst-dev-0031) | Repair RPK TLS negotiation, ABI errors and reader shutdown                       | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0032](tasks-158-196.md#bst-dev-0032) | Repair C backend peer trust and strict service completion                        | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0033](tasks-197-233.md#bst-dev-0033) | Repair C AFC/proxy errors, framing and lifetime                                  | M10   | DRAFT          | NOT_RUN    |
| [BST-ACC-0013](tasks-039-079.md#bst-acc-0013) | Qualify SRP arithmetic, canonical inputs and SPD integrity assumptions           | M03   | DRAFT          | NOT_RUN    |
| [BST-VAL-0044](tasks-314-351.md#bst-val-0044) | Qualify remote-only Anisette mode independently of local artifacts               | M04   | BLOCKED        | BLOCKED    |
| [BST-POR-0008](tasks-080-119.md#bst-por-0008) | Adapt scoped SideSign Developer Portal transport                                 | M05   | DRAFT          | NOT_RUN    |
| [BST-DEV-0034](tasks-197-233.md#bst-dev-0034) | Implement strict install, uninstall and profile device commands                  | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0035](tasks-197-233.md#bst-dev-0035) | Implement scoped app-container service capabilities                              | M10   | DRAFT          | NOT_RUN    |
| [BST-DEV-0036](tasks-197-233.md#bst-dev-0036) | Implement bounded device diagnostics and heartbeat leases                        | M10   | DRAFT          | NOT_RUN    |
| [BST-ART-0023](tasks-120-157.md#bst-art-0023) | Implement durable standalone signing/export operations                           | M08   | DRAFT          | NOT_RUN    |
| [BST-APP-0032](tasks-001-038.md#bst-app-0032) | Compose remote account and Portal production adapters                            | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0033](tasks-001-038.md#bst-app-0033) | Compose selected device and route production adapters                            | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0034](tasks-001-038.md#bst-app-0034) | Compose catalog, artifact and app-operation production paths                     | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0035](tasks-001-038.md#bst-app-0035) | Compose helper, developer, background, notification, widget and diagnostic paths | M01   | DRAFT          | NOT_RUN    |
| [BST-APP-0036](tasks-001-038.md#bst-app-0036) | Bind separately qualified local and alternate native capabilities                | M01   | DRAFT          | NOT_RUN    |
| [BST-DEV-0037](tasks-197-233.md#bst-dev-0037) | Produce the final repaired IDevice source/artifact/ABI bundle                    | M10   | DRAFT          | NOT_RUN    |
