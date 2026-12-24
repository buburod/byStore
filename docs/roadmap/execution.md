[Roadmap index](../ROADMAP.md) · [Previous](task-index.md) · [Next](dependency-graph.md)


## Review checkpoints

The [canonical task index](task-index.md#formal-review-checkpoints) derives the schedule from the existing task
cards. Each card names its criterion, mandatory evidence cells and producer outputs. Exercise scoped composition
through the existing app root and original owners. Record the observed paths, exact sources and results, compare
against the pinned reference and review architecture, authority and accumulated debt. Resolve a confirmed defect
within scope or identify its exact blocking owner and task before completing the checkpoint.

Use the existing staged lifecycle. A verified scoped implementation can supply later local work while its
separate live or release qualification remains open. Broad architecture or product reviews present material
decisions for owner approval before corrective changes. Release checkpoints require separate owner authorization
and exact candidate qualification.

## Integration milestones

Milestones group acceptance evidence. Their labels and table positions do not gate the start of code work.
Each milestone requires current DONE evidence for its listed tasks and the transitive prerequisites at the applicable
stage. A blocked mandatory task or gate prevents that milestone from completing. For example, G04 in MS-04 uses G06
transport evidence from MS-05 and signing outputs allocated to MS-06. The legal and tool inventories in MS-11 can
start while MS-01 still awaits its simulator receipt.

| Milestone                                                                  | Required tasks                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | Capability / required evidence                                                                                                                                  | Remaining restrictions                                                                                          |
|----------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------|
| <a id="ms-01"></a>MS-01 — Independent testable foundations                 | [BST-APP-0001](tasks-001-038.md#bst-app-0001), [BST-APP-0002](tasks-001-038.md#bst-app-0002), [BST-APP-0003](tasks-001-038.md#bst-app-0003), [BST-OPS-0001](tasks-197-233.md#bst-ops-0001), [BST-APP-0004](tasks-001-038.md#bst-app-0004), [BST-APP-0031](tasks-001-038.md#bst-app-0031), [BST-PST-0010](tasks-274-313.md#bst-pst-0010), [BST-CFG-0027](tasks-039-079.md#bst-cfg-0027), [BST-ACC-0012](tasks-039-079.md#bst-acc-0012), [BST-ANI-0012](tasks-080-119.md#bst-ani-0012), [BST-POR-0007](tasks-080-119.md#bst-por-0007), [BST-IDN-0017](tasks-080-119.md#bst-idn-0017), [BST-PRV-0010](tasks-120-157.md#bst-prv-0010), [BST-ART-0022](tasks-120-157.md#bst-art-0022), [BST-CAT-0018](tasks-158-196.md#bst-cat-0018), [BST-DEV-0028](tasks-158-196.md#bst-dev-0028), [BST-OPS-0025](tasks-197-233.md#bst-ops-0025), [BST-BAK-0019](tasks-234-273.md#bst-bak-0019), [BST-JIT-0008](tasks-234-273.md#bst-jit-0008), [BST-BGD-0011](tasks-234-273.md#bst-bgd-0011), [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008), [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010), [BST-PST-0009](tasks-274-313.md#bst-pst-0009), [BST-DIA-0016](tasks-274-313.md#bst-dia-0016)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | Unsigned device/simulator compiles, host package suites, local simulator XCTest, typed contract/fault fixtures and import checks pass.                          | Simulator execution requires an installed runtime. Device/services and release remain unqualified.              |
| <a id="ms-02"></a>MS-02 — Durable secure state                             | [BST-PST-0001](tasks-274-313.md#bst-pst-0001), [BST-PST-0002](tasks-274-313.md#bst-pst-0002), [BST-PST-0003](tasks-274-313.md#bst-pst-0003), [BST-PST-0004](tasks-274-313.md#bst-pst-0004), [BST-PST-0005](tasks-274-313.md#bst-pst-0005), [BST-PST-0006](tasks-274-313.md#bst-pst-0006), [BST-CFG-0001](tasks-001-038.md#bst-cfg-0001), [BST-CFG-0002](tasks-001-038.md#bst-cfg-0002), [BST-APP-0006](tasks-001-038.md#bst-app-0006), [BST-ACC-0001](tasks-039-079.md#bst-acc-0001), [BST-ANI-0001](tasks-039-079.md#bst-ani-0001), [BST-DEV-0001](tasks-158-196.md#bst-dev-0001), [BST-IDN-0001](tasks-080-119.md#bst-idn-0001), [BST-POR-0001](tasks-080-119.md#bst-por-0001), [BST-PRV-0001](tasks-080-119.md#bst-prv-0001), [BST-ART-0001](tasks-120-157.md#bst-art-0001), [BST-CAT-0001](tasks-120-157.md#bst-cat-0001), [BST-OPS-0002](tasks-197-233.md#bst-ops-0002), [BST-BAK-0001](tasks-197-233.md#bst-bak-0001), [BST-JIT-0001](tasks-234-273.md#bst-jit-0001), [BST-BGD-0001](tasks-234-273.md#bst-bgd-0001), [BST-NTF-0001](tasks-234-273.md#bst-ntf-0001), [BST-CFG-0003](tasks-039-079.md#bst-cfg-0003), [BST-WGT-0001](tasks-234-273.md#bst-wgt-0001), [BST-DIA-0001](tasks-274-313.md#bst-dia-0001), [BST-CFG-0004](tasks-039-079.md#bst-cfg-0004), [BST-CFG-0005](tasks-039-079.md#bst-cfg-0005), [BST-CFG-0006](tasks-039-079.md#bst-cfg-0006), [BST-CFG-0007](tasks-039-079.md#bst-cfg-0007), [BST-CFG-0008](tasks-039-079.md#bst-cfg-0008), [BST-CFG-0009](tasks-039-079.md#bst-cfg-0009), [BST-CFG-0010](tasks-039-079.md#bst-cfg-0010), [BST-CFG-0011](tasks-039-079.md#bst-cfg-0011), [BST-CFG-0012](tasks-039-079.md#bst-cfg-0012), [BST-CFG-0013](tasks-039-079.md#bst-cfg-0013), [BST-CFG-0014](tasks-039-079.md#bst-cfg-0014), [BST-CFG-0015](tasks-039-079.md#bst-cfg-0015), [BST-CFG-0016](tasks-039-079.md#bst-cfg-0016), [BST-CFG-0017](tasks-039-079.md#bst-cfg-0017), [BST-CFG-0018](tasks-039-079.md#bst-cfg-0018), [BST-CFG-0019](tasks-039-079.md#bst-cfg-0019), [BST-CFG-0020](tasks-039-079.md#bst-cfg-0020), [BST-CFG-0021](tasks-039-079.md#bst-cfg-0021), [BST-CFG-0022](tasks-039-079.md#bst-cfg-0022), [BST-CFG-0023](tasks-039-079.md#bst-cfg-0023), [BST-CFG-0027](tasks-039-079.md#bst-cfg-0027)                                                                                                                                                                                                                                                                                           | Owner-scoped lifecycle/config/migration/unknown-effect tests pass with synthetic inputs.                                                                        | Native/Apple/platform execution and release still gated.                                                        |
| <a id="ms-03"></a>MS-03 — Safe catalog and artifact acquisition            | [BST-ART-0002](tasks-120-157.md#bst-art-0002), [BST-ART-0007](tasks-120-157.md#bst-art-0007), [BST-ART-0008](tasks-120-157.md#bst-art-0008), [BST-CAT-0003](tasks-120-157.md#bst-cat-0003), [BST-ART-0009](tasks-120-157.md#bst-art-0009), [BST-ART-0010](tasks-120-157.md#bst-art-0010), [BST-ART-0011](tasks-120-157.md#bst-art-0011), [BST-ART-0012](tasks-120-157.md#bst-art-0012), [BST-ART-0013](tasks-120-157.md#bst-art-0013), [BST-CAT-0004](tasks-120-157.md#bst-cat-0004), [BST-CAT-0005](tasks-120-157.md#bst-cat-0005), [BST-CAT-0006](tasks-120-157.md#bst-cat-0006), [BST-CAT-0007](tasks-120-157.md#bst-cat-0007), [BST-CAT-0008](tasks-120-157.md#bst-cat-0008), [BST-CAT-0009](tasks-120-157.md#bst-cat-0009), [BST-CAT-0010](tasks-120-157.md#bst-cat-0010), [BST-CAT-0011](tasks-120-157.md#bst-cat-0011), [BST-CAT-0012](tasks-158-196.md#bst-cat-0012), [BST-CAT-0013](tasks-158-196.md#bst-cat-0013), [BST-CAT-0014](tasks-158-196.md#bst-cat-0014), [BST-CAT-0015](tasks-158-196.md#bst-cat-0015), [BST-CAT-0016](tasks-158-196.md#bst-cat-0016), [BST-ART-0019](tasks-120-157.md#bst-art-0019), [BST-CAT-0017](tasks-158-196.md#bst-cat-0017), [BST-VAL-0015](tasks-314-351.md#bst-val-0015), [BST-VAL-0020](tasks-314-351.md#bst-val-0020)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Legacy/current source corpus and hostile acquisition fixtures pass; selected release/immutable input remains stable under update/removal.                       | Signed install/local ADI/device effects remain unqualified.                                                     |
| <a id="ms-04"></a>MS-04 — Remote account and Portal identity path          | [BST-ANI-0002](tasks-039-079.md#bst-ani-0002), [BST-ACC-0002](tasks-039-079.md#bst-acc-0002), [BST-ACC-0013](tasks-039-079.md#bst-acc-0013), [BST-IDN-0002](tasks-080-119.md#bst-idn-0002), [BST-IDN-0003](tasks-080-119.md#bst-idn-0003), [BST-BAK-0002](tasks-197-233.md#bst-bak-0002), [BST-VAL-0044](tasks-314-351.md#bst-val-0044), [BST-ACC-0003](tasks-039-079.md#bst-acc-0003), [BST-ACC-0004](tasks-039-079.md#bst-acc-0004), [BST-ACC-0005](tasks-039-079.md#bst-acc-0005), [BST-ACC-0006](tasks-039-079.md#bst-acc-0006), [BST-ACC-0007](tasks-039-079.md#bst-acc-0007), [BST-ACC-0008](tasks-039-079.md#bst-acc-0008), [BST-ACC-0009](tasks-039-079.md#bst-acc-0009), [BST-ANI-0007](tasks-080-119.md#bst-ani-0007), [BST-ANI-0009](tasks-080-119.md#bst-ani-0009), [BST-ANI-0010](tasks-080-119.md#bst-ani-0010), [BST-ANI-0011](tasks-080-119.md#bst-ani-0011), [BST-ACC-0010](tasks-039-079.md#bst-acc-0010), [BST-ACC-0011](tasks-039-079.md#bst-acc-0011), [BST-BAK-0007](tasks-197-233.md#bst-bak-0007), [BST-DIA-0002](tasks-274-313.md#bst-dia-0002), [BST-IDN-0005](tasks-080-119.md#bst-idn-0005), [BST-IDN-0006](tasks-080-119.md#bst-idn-0006), [BST-IDN-0007](tasks-080-119.md#bst-idn-0007), [BST-IDN-0008](tasks-080-119.md#bst-idn-0008), [BST-IDN-0009](tasks-080-119.md#bst-idn-0009), [BST-IDN-0010](tasks-080-119.md#bst-idn-0010), [BST-IDN-0011](tasks-080-119.md#bst-idn-0011), [BST-IDN-0012](tasks-080-119.md#bst-idn-0012), [BST-IDN-0013](tasks-080-119.md#bst-idn-0013), [BST-IDN-0014](tasks-080-119.md#bst-idn-0014), [BST-IDN-0015](tasks-080-119.md#bst-idn-0015), [BST-IDN-0016](tasks-080-119.md#bst-idn-0016), [BST-POR-0002](tasks-080-119.md#bst-por-0002), [BST-PRV-0002](tasks-080-119.md#bst-prv-0002), [BST-PRV-0003](tasks-080-119.md#bst-prv-0003), [BST-PRV-0004](tasks-080-119.md#bst-prv-0004), [BST-PRV-0005](tasks-080-119.md#bst-prv-0005), [BST-PRV-0006](tasks-080-119.md#bst-prv-0006), [BST-POR-0003](tasks-080-119.md#bst-por-0003), [BST-POR-0004](tasks-080-119.md#bst-por-0004), [BST-POR-0005](tasks-080-119.md#bst-por-0005), [BST-POR-0006](tasks-080-119.md#bst-por-0006), [BST-VAL-0028](tasks-314-351.md#bst-val-0028), [BST-VAL-0030](tasks-314-351.md#bst-val-0030)                                                                                                                                                                                                                                                                                           | Authorized login/2FA/repair/session, exact identities/profiles and independent output evidence pass.                                                            | Local ADI/Unicorn, helper and alternate native cells can remain blocked; this milestone is not full G03/parity. |
| <a id="ms-05"></a>MS-05 — Qualified selected device gateway                | [BST-DEV-0002](tasks-158-196.md#bst-dev-0002), [BST-DEV-0003](tasks-158-196.md#bst-dev-0003), [BST-DEV-0004](tasks-158-196.md#bst-dev-0004), [BST-DEV-0005](tasks-158-196.md#bst-dev-0005), [BST-DEV-0006](tasks-158-196.md#bst-dev-0006), [BST-DEV-0011](tasks-158-196.md#bst-dev-0011), [BST-DEV-0012](tasks-158-196.md#bst-dev-0012), [BST-DEV-0013](tasks-158-196.md#bst-dev-0013), [BST-DEV-0014](tasks-158-196.md#bst-dev-0014), [BST-DEV-0015](tasks-158-196.md#bst-dev-0015), [BST-DEV-0016](tasks-158-196.md#bst-dev-0016), [BST-DEV-0017](tasks-158-196.md#bst-dev-0017), [BST-DEV-0018](tasks-158-196.md#bst-dev-0018), [BST-DEV-0019](tasks-158-196.md#bst-dev-0019), [BST-DEV-0020](tasks-158-196.md#bst-dev-0020), [BST-DEV-0021](tasks-158-196.md#bst-dev-0021), [BST-DEV-0022](tasks-158-196.md#bst-dev-0022), [BST-DEV-0023](tasks-158-196.md#bst-dev-0023), [BST-DEV-0025](tasks-158-196.md#bst-dev-0025), [BST-VAL-0031](tasks-314-351.md#bst-val-0031), [BST-VAL-0032](tasks-314-351.md#bst-val-0032)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | iOS15-compatible bytes, peer rejection, service/ABI ownership and installed/profile readback demonstrated on named cells.                                       | Unqualified C/RPK/EMProxy and other OS cells remain explicit.                                                   |
| <a id="ms-06"></a>MS-06 — Install, renewal and continuity                  | [BST-ART-0003](tasks-120-157.md#bst-art-0003), [BST-ART-0004](tasks-120-157.md#bst-art-0004), [BST-ART-0005](tasks-120-157.md#bst-art-0005), [BST-ART-0006](tasks-120-157.md#bst-art-0006), [BST-ART-0014](tasks-120-157.md#bst-art-0014), [BST-PRV-0008](tasks-120-157.md#bst-prv-0008), [BST-PRV-0009](tasks-120-157.md#bst-prv-0009), [BST-ART-0015](tasks-120-157.md#bst-art-0015), [BST-ART-0016](tasks-120-157.md#bst-art-0016), [BST-ART-0017](tasks-120-157.md#bst-art-0017), [BST-ART-0018](tasks-120-157.md#bst-art-0018), [BST-DEV-0026](tasks-158-196.md#bst-dev-0026), [BST-OPS-0005](tasks-197-233.md#bst-ops-0005), [BST-OPS-0006](tasks-197-233.md#bst-ops-0006), [BST-OPS-0007](tasks-197-233.md#bst-ops-0007), [BST-OPS-0008](tasks-197-233.md#bst-ops-0008), [BST-OPS-0009](tasks-197-233.md#bst-ops-0009), [BST-OPS-0010](tasks-197-233.md#bst-ops-0010), [BST-OPS-0011](tasks-197-233.md#bst-ops-0011), [BST-OPS-0012](tasks-197-233.md#bst-ops-0012), [BST-OPS-0013](tasks-197-233.md#bst-ops-0013), [BST-OPS-0014](tasks-197-233.md#bst-ops-0014), [BST-OPS-0015](tasks-197-233.md#bst-ops-0015), [BST-OPS-0016](tasks-197-233.md#bst-ops-0016), [BST-OPS-0017](tasks-197-233.md#bst-ops-0017), [BST-OPS-0018](tasks-197-233.md#bst-ops-0018), [BST-OPS-0019](tasks-197-233.md#bst-ops-0019), [BST-OPS-0020](tasks-197-233.md#bst-ops-0020), [BST-OPS-0021](tasks-197-233.md#bst-ops-0021), [BST-OPS-0022](tasks-197-233.md#bst-ops-0022), [BST-OPS-0023](tasks-197-233.md#bst-ops-0023), [BST-VAL-0030](tasks-314-351.md#bst-val-0030), [BST-VAL-0033](tasks-314-351.md#bst-val-0033), [BST-VAL-0034](tasks-314-351.md#bst-val-0034), [BST-ART-0023](tasks-120-157.md#bst-art-0023)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | Independent signed output, exact installed slot, profile-only no-signer path, partial/unknown recovery and self-update continuity pass.                         | Backup/deactivation/local native/background/JIT/widget final parity still gated.                                |
| <a id="ms-07"></a>MS-07 — Data-preserving helper and transfers             | [BST-BAK-0003](tasks-197-233.md#bst-bak-0003), [BST-BAK-0004](tasks-197-233.md#bst-bak-0004), [BST-BAK-0005](tasks-197-233.md#bst-bak-0005), [BST-BAK-0002](tasks-197-233.md#bst-bak-0002), [BST-BAK-0008](tasks-234-273.md#bst-bak-0008), [BST-BAK-0009](tasks-234-273.md#bst-bak-0009), [BST-BAK-0010](tasks-234-273.md#bst-bak-0010), [BST-BAK-0011](tasks-234-273.md#bst-bak-0011), [BST-BAK-0012](tasks-234-273.md#bst-bak-0012), [BST-BAK-0013](tasks-234-273.md#bst-bak-0013), [BST-BAK-0014](tasks-234-273.md#bst-bak-0014), [BST-BAK-0015](tasks-234-273.md#bst-bak-0015), [BST-BAK-0016](tasks-234-273.md#bst-bak-0016), [BST-BAK-0017](tasks-234-273.md#bst-bak-0017), [BST-BAK-0018](tasks-234-273.md#bst-bak-0018), [BST-VAL-0035](tasks-314-351.md#bst-val-0035)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | Helper/original replacement and manifest/data/group continuity demonstrated; omissions and previous backup recovery safe.                                       | No whole-device/Keychain backup claim; other capabilities retained.                                             |
| <a id="ms-08"></a>MS-08 — Advanced and optional native modes               | [BST-DEV-0007](tasks-158-196.md#bst-dev-0007), [BST-DEV-0008](tasks-158-196.md#bst-dev-0008), [BST-DEV-0009](tasks-158-196.md#bst-dev-0009), [BST-ANI-0003](tasks-039-079.md#bst-ani-0003), [BST-ANI-0004](tasks-080-119.md#bst-ani-0004), [BST-ANI-0005](tasks-080-119.md#bst-ani-0005), [BST-ANI-0006](tasks-080-119.md#bst-ani-0006), [BST-ANI-0008](tasks-080-119.md#bst-ani-0008), [BST-JIT-0002](tasks-234-273.md#bst-jit-0002), [BST-JIT-0003](tasks-234-273.md#bst-jit-0003), [BST-JIT-0004](tasks-234-273.md#bst-jit-0004), [BST-JIT-0005](tasks-234-273.md#bst-jit-0005), [BST-JIT-0006](tasks-234-273.md#bst-jit-0006), [BST-JIT-0007](tasks-234-273.md#bst-jit-0007), [BST-VAL-0029](tasks-314-351.md#bst-val-0029), [BST-VAL-0036](tasks-314-351.md#bst-val-0036)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | Local/remote Anisette, alternate/proxy paths and real target JIT/DDI evidence pass after exact rights/runtime/security checks.                                  | Any unresolved required grant or compatibility cell prevents this milestone.                                    |
| <a id="ms-09"></a>MS-09 — System integrations and independent presentation | [BST-APP-0015](tasks-001-038.md#bst-app-0015), [BST-APP-0016](tasks-001-038.md#bst-app-0016), [BST-APP-0017](tasks-001-038.md#bst-app-0017), [BST-APP-0018](tasks-001-038.md#bst-app-0018), [BST-APP-0019](tasks-001-038.md#bst-app-0019), [BST-APP-0020](tasks-001-038.md#bst-app-0020), [BST-APP-0021](tasks-001-038.md#bst-app-0021), [BST-APP-0022](tasks-001-038.md#bst-app-0022), [BST-APP-0023](tasks-001-038.md#bst-app-0023), [BST-APP-0024](tasks-001-038.md#bst-app-0024), [BST-APP-0025](tasks-001-038.md#bst-app-0025), [BST-APP-0026](tasks-001-038.md#bst-app-0026), [BST-APP-0027](tasks-001-038.md#bst-app-0027), [BST-APP-0028](tasks-001-038.md#bst-app-0028), [BST-APP-0029](tasks-001-038.md#bst-app-0029), [BST-BGD-0002](tasks-234-273.md#bst-bgd-0002), [BST-BGD-0003](tasks-234-273.md#bst-bgd-0003), [BST-BGD-0004](tasks-234-273.md#bst-bgd-0004), [BST-BGD-0005](tasks-234-273.md#bst-bgd-0005), [BST-BGD-0006](tasks-234-273.md#bst-bgd-0006), [BST-BGD-0007](tasks-234-273.md#bst-bgd-0007), [BST-BGD-0008](tasks-234-273.md#bst-bgd-0008), [BST-WGT-0002](tasks-274-313.md#bst-wgt-0002), [BST-WGT-0003](tasks-274-313.md#bst-wgt-0003), [BST-WGT-0004](tasks-274-313.md#bst-wgt-0004), [BST-WGT-0005](tasks-274-313.md#bst-wgt-0005), [BST-WGT-0006](tasks-274-313.md#bst-wgt-0006), [BST-WGT-0007](tasks-274-313.md#bst-wgt-0007), [BST-BGD-0009](tasks-234-273.md#bst-bgd-0009), [BST-BGD-0010](tasks-234-273.md#bst-bgd-0010), [BST-OPS-0024](tasks-197-233.md#bst-ops-0024), [BST-APP-0011](tasks-001-038.md#bst-app-0011), [BST-NTF-0004](tasks-234-273.md#bst-ntf-0004), [BST-NTF-0005](tasks-234-273.md#bst-ntf-0005), [BST-NTF-0006](tasks-234-273.md#bst-ntf-0006), [BST-NTF-0007](tasks-234-273.md#bst-ntf-0007), [BST-DIA-0003](tasks-274-313.md#bst-dia-0003), [BST-DIA-0004](tasks-274-313.md#bst-dia-0004), [BST-DIA-0005](tasks-274-313.md#bst-dia-0005), [BST-DIA-0006](tasks-274-313.md#bst-dia-0006), [BST-DIA-0007](tasks-274-313.md#bst-dia-0007), [BST-ART-0020](tasks-120-157.md#bst-art-0020), [BST-DIA-0008](tasks-274-313.md#bst-dia-0008), [BST-PST-0007](tasks-274-313.md#bst-pst-0007), [BST-DIA-0009](tasks-274-313.md#bst-dia-0009), [BST-CFG-0024](tasks-039-079.md#bst-cfg-0024), [BST-DIA-0010](tasks-274-313.md#bst-dia-0010), [BST-DIA-0011](tasks-274-313.md#bst-dia-0011), [BST-APP-0012](tasks-001-038.md#bst-app-0012), [BST-APP-0013](tasks-001-038.md#bst-app-0013), [BST-VAL-0037](tasks-314-351.md#bst-val-0037), [BST-VAL-0038](tasks-314-351.md#bst-val-0038) | Budget/permission/continuation/notification/widget/intent and independent accessible/localized screens pass with honest states.                                 | OS scheduling remains opportunistic; no indefinite execution promise.                                           |
| <a id="ms-10"></a>MS-10 — Platform and target delivery                     | [BST-APP-0030](tasks-001-038.md#bst-app-0030), [BST-APP-0014](tasks-001-038.md#bst-app-0014), [BST-DEV-0027](tasks-158-196.md#bst-dev-0027), [BST-WGT-0008](tasks-274-313.md#bst-wgt-0008), [BST-WGT-0009](tasks-274-313.md#bst-wgt-0009), [BST-VAL-0041](tasks-314-351.md#bst-val-0041), [BST-VAL-0027](tasks-314-351.md#bst-val-0027), [BST-VAL-0040](tasks-314-351.md#bst-val-0040)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | Actual main/helper/widget and justified TopShelf availability/grants/route packaging qualification documented.                                                  | No unsupported platform promise or invisible feature omission.                                                  |
| <a id="ms-11"></a>MS-11 — Compliance and final IPA                         | [BST-VAL-0001](tasks-274-313.md#bst-val-0001), [BST-VAL-0002](tasks-274-313.md#bst-val-0002), [BST-VAL-0003](tasks-274-313.md#bst-val-0003), [BST-VAL-0004](tasks-274-313.md#bst-val-0004), [BST-VAL-0005](tasks-274-313.md#bst-val-0005), [BST-VAL-0006](tasks-274-313.md#bst-val-0006), [BST-VAL-0007](tasks-314-351.md#bst-val-0007), [BST-VAL-0008](tasks-314-351.md#bst-val-0008), [BST-VAL-0009](tasks-314-351.md#bst-val-0009), [BST-VAL-0010](tasks-314-351.md#bst-val-0010), [BST-VAL-0042](tasks-314-351.md#bst-val-0042)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | Exact per-target qualification and signed IPA hash with corresponding source, notices, SBOM, channel/relink and final clean-install/update continuity receipts. | Any applicable unresolved DG gate blocks distribution.                                                          |
| <a id="ms-12"></a>MS-12 — Demonstrated full parity and qualified release   | [BST-VAL-0043](tasks-314-351.md#bst-val-0043)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Every retained requirement and mandatory task/gate has current evidence for exact final matrix; no blocked required capability or unknown legal/artifact input. | None accepted as silently omitted; owner-authorized equivalent compatibility treatment must retain trace.       |

### First Personal Team installation and renewal observation

The first composed, offline demonstration is position 358 [BST-APP-0034](tasks-001-038.md#bst-app-0034). Use the actual M11 command and M17 state
with controlled external effects. Follow acquisition, scoped identity and provisioning, verified signer output,
installed-slot readback, same-signer profile-only renewal and recovery of an uncertain attempt. This satisfies
only the composed fixture assertions.

For the first authorized device case, use an original payload owned by the operator, a permitted Personal Team
account and device, the independently qualified remote provider from [BST-VAL-0044](tasks-314-351.md#bst-val-0044), and the selected paired route
and backend. The installed LocalDevVPN case remains available when independently supported. For a new user, use the
explicit WireGuard Wi-Fi route after position 372 [BST-APP-0047](tasks-001-038.md#bst-app-0047) delivers the repaired composition. Establish the exact
G05, G02 and G06 evidence in positions 373–375 [BST-VAL-0031](tasks-314-351.md#bst-val-0031), [BST-VAL-0028](tasks-314-351.md#bst-val-0028) and [BST-VAL-0032](tasks-314-351.md#bst-val-0032) before using those
authorities in the controlled identity, signing and installation case at position 376 [BST-VAL-0030](tasks-314-351.md#bst-val-0030). Admission still
requires exact actor, account, endpoint, application, configuration, target and applicable authorization. Preserve
the original journal and owner reconciliation for any uncertain effect.

Collect same-slot foreground renewal as an exact case of the existing G07 suite at position 386 [BST-VAL-0033](tasks-314-351.md#bst-val-0033) as
soon as those selected-case prerequisites and device authorization are established. Retain the full G05, G02, G06,
G04 and G07 predicates for their receipts. Optional cellular, developer, paid-account, local Anisette and
distribution cases retain their own dispositions. The full recovery acceptance at 380 and exact release acceptance
at 398 remain separate checkpoints.


## Recommended implementation batches

The [canonical index](task-index.md#canonical-execution-sequence) gives the active sequence. Each run below groups
a contiguous span of that sequence. The committed prefix retains its original batch IDs. Earlier pending batch labels
resolve through the historical reference table. The dependency graph gives each edge's stage.
Start implementation when its own required inputs and scoped checks are available. Require the named receipts before
real use, qualification or distribution. A batch supplies planning context and still requires a scoped execution
request.

<!-- BEGIN ROADMAP BATCHES -->
| Group | Positions | Tasks in sequence |
| --- | --- | --- |
| <a id="batch-001"></a>BATCH-001 | 001–005 | [BST-APP-0001](tasks-001-038.md#bst-app-0001), [BST-APP-0002](tasks-001-038.md#bst-app-0002), [BST-APP-0003](tasks-001-038.md#bst-app-0003), [BST-OPS-0001](tasks-197-233.md#bst-ops-0001), [BST-APP-0004](tasks-001-038.md#bst-app-0004) |
| <a id="batch-002"></a>BATCH-002 | 006–008 | [BST-VAL-0002](tasks-274-313.md#bst-val-0002), [BST-VAL-0008](tasks-314-351.md#bst-val-0008), [BST-VAL-0009](tasks-314-351.md#bst-val-0009) |
| <a id="batch-003"></a>BATCH-003 | 009–012 | [BST-APP-0031](tasks-001-038.md#bst-app-0031), [BST-PST-0010](tasks-274-313.md#bst-pst-0010), [BST-ACC-0012](tasks-039-079.md#bst-acc-0012), [BST-ANI-0012](tasks-080-119.md#bst-ani-0012) |
| <a id="batch-004"></a>BATCH-004 | 013–017 | [BST-POR-0007](tasks-080-119.md#bst-por-0007), [BST-IDN-0017](tasks-080-119.md#bst-idn-0017), [BST-PRV-0010](tasks-120-157.md#bst-prv-0010), [BST-ART-0022](tasks-120-157.md#bst-art-0022), [BST-CFG-0027](tasks-039-079.md#bst-cfg-0027) |
| <a id="batch-005"></a>BATCH-005 | 018–021 | [BST-CAT-0018](tasks-158-196.md#bst-cat-0018), [BST-DEV-0028](tasks-158-196.md#bst-dev-0028), [BST-OPS-0025](tasks-197-233.md#bst-ops-0025), [BST-BAK-0019](tasks-234-273.md#bst-bak-0019) |
| <a id="batch-006"></a>BATCH-006 | 022–025 | [BST-JIT-0008](tasks-234-273.md#bst-jit-0008), [BST-BGD-0011](tasks-234-273.md#bst-bgd-0011), [BST-NTF-0008](tasks-234-273.md#bst-ntf-0008), [BST-WGT-0010](tasks-274-313.md#bst-wgt-0010) |
| <a id="batch-008"></a>BATCH-008 | 026–027 | [BST-DEV-0002](tasks-158-196.md#bst-dev-0002), [BST-DEV-0003](tasks-158-196.md#bst-dev-0003) |
| <a id="batch-009"></a>BATCH-009 | 028–031 | [BST-DEV-0029](tasks-158-196.md#bst-dev-0029), [BST-DEV-0030](tasks-158-196.md#bst-dev-0030), [BST-DEV-0031](tasks-158-196.md#bst-dev-0031), [BST-DEV-0032](tasks-158-196.md#bst-dev-0032) |
| <a id="batch-010"></a>BATCH-010 | 032–033 | [BST-ANI-0003](tasks-039-079.md#bst-ani-0003), [BST-ANI-0005](tasks-080-119.md#bst-ani-0005) |
| <a id="batch-011"></a>BATCH-011 | 034–035 | [BST-VAL-0001](tasks-274-313.md#bst-val-0001), [BST-VAL-0006](tasks-274-313.md#bst-val-0006) |
| <a id="batch-012"></a>BATCH-012 | 036–037 | [BST-PST-0009](tasks-274-313.md#bst-pst-0009), [BST-DIA-0016](tasks-274-313.md#bst-dia-0016) |
| <a id="batch-007"></a>BATCH-007 | 038–040 | [BST-PST-0001](tasks-274-313.md#bst-pst-0001), [BST-PST-0002](tasks-274-313.md#bst-pst-0002), [BST-PST-0003](tasks-274-313.md#bst-pst-0003) |
| <a id="batch-013"></a>BATCH-013 | 041–041 | [BST-PST-0004](tasks-274-313.md#bst-pst-0004) |
| <a id="batch-014"></a>BATCH-014 | 042–042 | [BST-PST-0005](tasks-274-313.md#bst-pst-0005) |
| <a id="run-001"></a>RUN-001 | 043–043 | [BST-PST-0006](tasks-274-313.md#bst-pst-0006) |
| <a id="run-002"></a>RUN-002 | 044–049 | [BST-PST-0011](tasks-274-313.md#bst-pst-0011), [BST-PST-0012](tasks-274-313.md#bst-pst-0012), [BST-PST-0013](tasks-274-313.md#bst-pst-0013), [BST-PST-0014](tasks-274-313.md#bst-pst-0014), [BST-PST-0015](tasks-274-313.md#bst-pst-0015), [BST-PST-0016](tasks-274-313.md#bst-pst-0016) |
| <a id="run-003"></a>RUN-003 | 050–050 | [BST-VAL-0050](tasks-314-351.md#bst-val-0050) |
| <a id="run-004"></a>RUN-004 | 051–052 | [BST-CFG-0001](tasks-001-038.md#bst-cfg-0001), [BST-CFG-0003](tasks-039-079.md#bst-cfg-0003) |
| <a id="run-005"></a>RUN-005 | 053–053 | [BST-CFG-0002](tasks-001-038.md#bst-cfg-0002) |
| <a id="run-006"></a>RUN-006 | 054–057 | [BST-CFG-0004](tasks-039-079.md#bst-cfg-0004), [BST-CFG-0005](tasks-039-079.md#bst-cfg-0005), [BST-CFG-0006](tasks-039-079.md#bst-cfg-0006), [BST-CFG-0007](tasks-039-079.md#bst-cfg-0007) |
| <a id="run-007"></a>RUN-007 | 058–061 | [BST-CFG-0008](tasks-039-079.md#bst-cfg-0008), [BST-CFG-0009](tasks-039-079.md#bst-cfg-0009), [BST-CFG-0010](tasks-039-079.md#bst-cfg-0010), [BST-CFG-0011](tasks-039-079.md#bst-cfg-0011) |
| <a id="run-008"></a>RUN-008 | 062–063 | [BST-CFG-0012](tasks-039-079.md#bst-cfg-0012), [BST-CFG-0013](tasks-039-079.md#bst-cfg-0013) |
| <a id="run-009"></a>RUN-009 | 064–064 | [BST-CFG-0025](tasks-039-079.md#bst-cfg-0025) |
| <a id="run-010"></a>RUN-010 | 065–066 | [BST-CFG-0014](tasks-039-079.md#bst-cfg-0014), [BST-CFG-0015](tasks-039-079.md#bst-cfg-0015) |
| <a id="run-011"></a>RUN-011 | 067–070 | [BST-CFG-0016](tasks-039-079.md#bst-cfg-0016), [BST-CFG-0017](tasks-039-079.md#bst-cfg-0017), [BST-CFG-0018](tasks-039-079.md#bst-cfg-0018), [BST-CFG-0019](tasks-039-079.md#bst-cfg-0019) |
| <a id="run-012"></a>RUN-012 | 071–074 | [BST-CFG-0020](tasks-039-079.md#bst-cfg-0020), [BST-CFG-0021](tasks-039-079.md#bst-cfg-0021), [BST-CFG-0022](tasks-039-079.md#bst-cfg-0022), [BST-CFG-0023](tasks-039-079.md#bst-cfg-0023) |
| <a id="run-013"></a>RUN-013 | 075–075 | [BST-CFG-0026](tasks-039-079.md#bst-cfg-0026) |
| <a id="run-014"></a>RUN-014 | 076–076 | [BST-APP-0005](tasks-001-038.md#bst-app-0005) |
| <a id="run-015"></a>RUN-015 | 077–077 | [BST-APP-0038](tasks-001-038.md#bst-app-0038) |
| <a id="run-016"></a>RUN-016 | 078–078 | [BST-APP-0006](tasks-001-038.md#bst-app-0006) |
| <a id="run-017"></a>RUN-017 | 079–080 | [BST-PST-0017](tasks-274-313.md#bst-pst-0017), [BST-PST-0018](tasks-274-313.md#bst-pst-0018) |
| <a id="run-018"></a>RUN-018 | 081–083 | [BST-APP-0015](tasks-001-038.md#bst-app-0015), [BST-APP-0016](tasks-001-038.md#bst-app-0016), [BST-APP-0017](tasks-001-038.md#bst-app-0017) |
| <a id="run-188"></a>RUN-188 | 084–084 | [BST-IDN-0001](tasks-080-119.md#bst-idn-0001) |
| <a id="run-189"></a>RUN-189 | 085–085 | [BST-IDN-0005](tasks-080-119.md#bst-idn-0005) |
| <a id="run-190"></a>RUN-190 | 086–086 | [BST-IDN-0009](tasks-080-119.md#bst-idn-0009) |
| <a id="run-191"></a>RUN-191 | 087–087 | [BST-IDN-0002](tasks-080-119.md#bst-idn-0002) |
| <a id="run-192"></a>RUN-192 | 088–088 | [BST-IDN-0010](tasks-080-119.md#bst-idn-0010) |
| <a id="run-193"></a>RUN-193 | 089–089 | [BST-IDN-0011](tasks-080-119.md#bst-idn-0011) |
| <a id="run-194"></a>RUN-194 | 090–090 | [BST-IDN-0012](tasks-080-119.md#bst-idn-0012) |
| <a id="run-195"></a>RUN-195 | 091–091 | [BST-POR-0001](tasks-080-119.md#bst-por-0001) |
| <a id="run-200"></a>RUN-200 | 092–092 | [BST-POR-0009](tasks-080-119.md#bst-por-0009) |
| <a id="run-196"></a>RUN-196 | 093–093 | [BST-POR-0008](tasks-080-119.md#bst-por-0008) |
| <a id="run-197"></a>RUN-197 | 094–094 | [BST-IDN-0008](tasks-080-119.md#bst-idn-0008) |
| <a id="run-198"></a>RUN-198 | 095–095 | [BST-APP-0018](tasks-001-038.md#bst-app-0018) |
| <a id="run-199"></a>RUN-199 | 096–096 | [BST-APP-0019](tasks-001-038.md#bst-app-0019) |
| <a id="run-019"></a>RUN-019 | 097–099 | [BST-APP-0020](tasks-001-038.md#bst-app-0020), [BST-APP-0021](tasks-001-038.md#bst-app-0021), [BST-APP-0022](tasks-001-038.md#bst-app-0022) |
| <a id="run-020"></a>RUN-020 | 100–101 | [BST-APP-0007](tasks-001-038.md#bst-app-0007), [BST-APP-0008](tasks-001-038.md#bst-app-0008) |
| <a id="run-021"></a>RUN-021 | 102–102 | [BST-APP-0037](tasks-001-038.md#bst-app-0037) |
| <a id="run-022"></a>RUN-022 | 103–104 | [BST-APP-0009](tasks-001-038.md#bst-app-0009), [BST-APP-0010](tasks-001-038.md#bst-app-0010) |
| <a id="run-023"></a>RUN-023 | 105–108 | [BST-APP-0023](tasks-001-038.md#bst-app-0023), [BST-APP-0024](tasks-001-038.md#bst-app-0024), [BST-APP-0025](tasks-001-038.md#bst-app-0025), [BST-APP-0026](tasks-001-038.md#bst-app-0026) |
| <a id="run-024"></a>RUN-024 | 109–112 | [BST-APP-0011](tasks-001-038.md#bst-app-0011), [BST-APP-0012](tasks-001-038.md#bst-app-0012), [BST-APP-0013](tasks-001-038.md#bst-app-0013), [BST-APP-0014](tasks-001-038.md#bst-app-0014) |
| <a id="run-025"></a>RUN-025 | 113–113 | [BST-VAL-0048](tasks-314-351.md#bst-val-0048) |
| <a id="run-026"></a>RUN-026 | 114–114 | [BST-APP-0027](tasks-001-038.md#bst-app-0027) |
| <a id="run-027"></a>RUN-027 | 115–115 | [BST-VAL-0049](tasks-314-351.md#bst-val-0049) |
| <a id="run-028"></a>RUN-028 | 116–117 | [BST-APP-0028](tasks-001-038.md#bst-app-0028), [BST-APP-0029](tasks-001-038.md#bst-app-0029) |
| <a id="run-029"></a>RUN-029 | 118–119 | [BST-PST-0007](tasks-274-313.md#bst-pst-0007), [BST-PST-0008](tasks-274-313.md#bst-pst-0008) |
| <a id="run-030"></a>RUN-030 | 120–121 | [BST-VAL-0011](tasks-314-351.md#bst-val-0011), [BST-VAL-0026](tasks-314-351.md#bst-val-0026) |
| <a id="run-031"></a>RUN-031 | 122–122 | [BST-ACC-0001](tasks-039-079.md#bst-acc-0001) |
| <a id="run-032"></a>RUN-032 | 123–125 | [BST-ACC-0008](tasks-039-079.md#bst-acc-0008), [BST-ACC-0009](tasks-039-079.md#bst-acc-0009), [BST-ACC-0010](tasks-039-079.md#bst-acc-0010) |
| <a id="run-033"></a>RUN-033 | 126–126 | [BST-ANI-0001](tasks-039-079.md#bst-ani-0001) |
| <a id="run-034"></a>RUN-034 | 127–129 | [BST-ANI-0009](tasks-080-119.md#bst-ani-0009), [BST-ANI-0010](tasks-080-119.md#bst-ani-0010), [BST-ANI-0011](tasks-080-119.md#bst-ani-0011) |
| <a id="run-035"></a>RUN-035 | 130–131 | [BST-ANI-0002](tasks-039-079.md#bst-ani-0002), [BST-ANI-0004](tasks-080-119.md#bst-ani-0004) |
| <a id="run-036"></a>RUN-036 | 132–132 | [BST-DEV-0001](tasks-158-196.md#bst-dev-0001) |
| <a id="run-037"></a>RUN-037 | 133–136 | [BST-DEV-0011](tasks-158-196.md#bst-dev-0011), [BST-DEV-0012](tasks-158-196.md#bst-dev-0012), [BST-DEV-0014](tasks-158-196.md#bst-dev-0014), [BST-DEV-0015](tasks-158-196.md#bst-dev-0015) |
| <a id="run-038"></a>RUN-038 | 137–140 | [BST-DEV-0013](tasks-158-196.md#bst-dev-0013), [BST-DEV-0016](tasks-158-196.md#bst-dev-0016), [BST-DEV-0018](tasks-158-196.md#bst-dev-0018), [BST-DEV-0020](tasks-158-196.md#bst-dev-0020) |
| <a id="run-039"></a>RUN-039 | 141–144 | [BST-DEV-0004](tasks-158-196.md#bst-dev-0004), [BST-DEV-0005](tasks-158-196.md#bst-dev-0005), [BST-DEV-0008](tasks-158-196.md#bst-dev-0008), [BST-DEV-0009](tasks-158-196.md#bst-dev-0009) |
| <a id="run-040"></a>RUN-040 | 145–148 | [BST-DEV-0017](tasks-158-196.md#bst-dev-0017), [BST-DEV-0019](tasks-158-196.md#bst-dev-0019), [BST-DEV-0021](tasks-158-196.md#bst-dev-0021), [BST-DEV-0022](tasks-158-196.md#bst-dev-0022) |
| <a id="run-041"></a>RUN-041 | 149–151 | [BST-DEV-0024](tasks-158-196.md#bst-dev-0024), [BST-DEV-0025](tasks-158-196.md#bst-dev-0025), [BST-DEV-0026](tasks-158-196.md#bst-dev-0026) |
| <a id="run-043"></a>RUN-043 | 152–152 | [BST-IDN-0007](tasks-080-119.md#bst-idn-0007) |
| <a id="run-044"></a>RUN-044 | 153–153 | [BST-IDN-0003](tasks-080-119.md#bst-idn-0003) |
| <a id="run-045"></a>RUN-045 | 154–154 | [BST-IDN-0004](tasks-080-119.md#bst-idn-0004) |
| <a id="run-046"></a>RUN-046 | 155–155 | [BST-DEV-0010](tasks-158-196.md#bst-dev-0010) |
| <a id="run-047"></a>RUN-047 | 156–157 | [BST-IDN-0013](tasks-080-119.md#bst-idn-0013), [BST-IDN-0015](tasks-080-119.md#bst-idn-0015) |
| <a id="run-049"></a>RUN-049 | 158–158 | [BST-PRV-0001](tasks-080-119.md#bst-prv-0001) |
| <a id="run-050"></a>RUN-050 | 159–159 | [BST-ART-0001](tasks-120-157.md#bst-art-0001) |
| <a id="run-051"></a>RUN-051 | 160–163 | [BST-ART-0012](tasks-120-157.md#bst-art-0012), [BST-ART-0013](tasks-120-157.md#bst-art-0013), [BST-ART-0019](tasks-120-157.md#bst-art-0019), [BST-ART-0020](tasks-120-157.md#bst-art-0020) |
| <a id="run-052"></a>RUN-052 | 164–166 | [BST-ART-0002](tasks-120-157.md#bst-art-0002), [BST-ART-0003](tasks-120-157.md#bst-art-0003), [BST-ART-0004](tasks-120-157.md#bst-art-0004) |
| <a id="run-053"></a>RUN-053 | 167–170 | [BST-ART-0007](tasks-120-157.md#bst-art-0007), [BST-ART-0008](tasks-120-157.md#bst-art-0008), [BST-ART-0009](tasks-120-157.md#bst-art-0009), [BST-ART-0010](tasks-120-157.md#bst-art-0010) |
| <a id="run-054"></a>RUN-054 | 171–174 | [BST-ART-0011](tasks-120-157.md#bst-art-0011), [BST-ART-0014](tasks-120-157.md#bst-art-0014), [BST-ART-0015](tasks-120-157.md#bst-art-0015), [BST-ART-0016](tasks-120-157.md#bst-art-0016) |
| <a id="run-055"></a>RUN-055 | 175–176 | [BST-ART-0006](tasks-120-157.md#bst-art-0006), [BST-ART-0005](tasks-120-157.md#bst-art-0005) |
| <a id="run-056"></a>RUN-056 | 177–177 | [BST-CAT-0001](tasks-120-157.md#bst-cat-0001) |
| <a id="run-057"></a>RUN-057 | 178–178 | [BST-APP-0057](tasks-001-038.md#bst-app-0057) |
| <a id="run-058"></a>RUN-058 | 179–179 | [BST-VAL-0045](tasks-314-351.md#bst-val-0045) |
| <a id="run-059"></a>RUN-059 | 180–182 | [BST-CAT-0004](tasks-120-157.md#bst-cat-0004), [BST-CAT-0008](tasks-120-157.md#bst-cat-0008), [BST-CAT-0011](tasks-120-157.md#bst-cat-0011) |
| <a id="run-060"></a>RUN-060 | 183–186 | [BST-CAT-0005](tasks-120-157.md#bst-cat-0005), [BST-CAT-0009](tasks-120-157.md#bst-cat-0009), [BST-CAT-0010](tasks-120-157.md#bst-cat-0010), [BST-CAT-0016](tasks-158-196.md#bst-cat-0016) |
| <a id="run-061"></a>RUN-061 | 187–190 | [BST-CAT-0002](tasks-120-157.md#bst-cat-0002), [BST-CAT-0003](tasks-120-157.md#bst-cat-0003), [BST-CAT-0006](tasks-120-157.md#bst-cat-0006), [BST-CAT-0012](tasks-158-196.md#bst-cat-0012) |
| <a id="run-062"></a>RUN-062 | 191–194 | [BST-CAT-0007](tasks-120-157.md#bst-cat-0007), [BST-CAT-0013](tasks-158-196.md#bst-cat-0013), [BST-CAT-0014](tasks-158-196.md#bst-cat-0014), [BST-CAT-0015](tasks-158-196.md#bst-cat-0015) |
| <a id="run-063"></a>RUN-063 | 195–195 | [BST-OPS-0002](tasks-197-233.md#bst-ops-0002) |
| <a id="run-064"></a>RUN-064 | 196–199 | [BST-OPS-0003](tasks-197-233.md#bst-ops-0003), [BST-OPS-0004](tasks-197-233.md#bst-ops-0004), [BST-OPS-0008](tasks-197-233.md#bst-ops-0008), [BST-OPS-0009](tasks-197-233.md#bst-ops-0009) |
| <a id="run-065"></a>RUN-065 | 200–203 | [BST-OPS-0010](tasks-197-233.md#bst-ops-0010), [BST-OPS-0011](tasks-197-233.md#bst-ops-0011), [BST-OPS-0017](tasks-197-233.md#bst-ops-0017), [BST-OPS-0018](tasks-197-233.md#bst-ops-0018) |
| <a id="run-066"></a>RUN-066 | 204–204 | [BST-BAK-0001](tasks-197-233.md#bst-bak-0001) |
| <a id="run-067"></a>RUN-067 | 205–206 | [BST-BAK-0002](tasks-197-233.md#bst-bak-0002), [BST-BAK-0003](tasks-197-233.md#bst-bak-0003) |
| <a id="run-068"></a>RUN-068 | 207–207 | [BST-BAK-0020](tasks-197-233.md#bst-bak-0020) |
| <a id="run-069"></a>RUN-069 | 208–208 | [BST-BAK-0005](tasks-197-233.md#bst-bak-0005) |
| <a id="run-070"></a>RUN-070 | 209–212 | [BST-BAK-0006](tasks-197-233.md#bst-bak-0006), [BST-BAK-0007](tasks-197-233.md#bst-bak-0007), [BST-BAK-0012](tasks-234-273.md#bst-bak-0012), [BST-BAK-0013](tasks-234-273.md#bst-bak-0013) |
| <a id="run-071"></a>RUN-071 | 213–215 | [BST-BAK-0014](tasks-234-273.md#bst-bak-0014), [BST-BAK-0015](tasks-234-273.md#bst-bak-0015), [BST-BAK-0017](tasks-234-273.md#bst-bak-0017) |
| <a id="run-072"></a>RUN-072 | 216–217 | [BST-ACC-0006](tasks-039-079.md#bst-acc-0006), [BST-ACC-0011](tasks-039-079.md#bst-acc-0011) |
| <a id="run-073"></a>RUN-073 | 218–218 | [BST-JIT-0001](tasks-234-273.md#bst-jit-0001) |
| <a id="run-074"></a>RUN-074 | 219–220 | [BST-JIT-0004](tasks-234-273.md#bst-jit-0004), [BST-JIT-0005](tasks-234-273.md#bst-jit-0005) |
| <a id="run-075"></a>RUN-075 | 221–221 | [BST-JIT-0007](tasks-234-273.md#bst-jit-0007) |
| <a id="run-076"></a>RUN-076 | 222–222 | [BST-BGD-0001](tasks-234-273.md#bst-bgd-0001) |
| <a id="run-077"></a>RUN-077 | 223–225 | [BST-BGD-0002](tasks-234-273.md#bst-bgd-0002), [BST-BGD-0003](tasks-234-273.md#bst-bgd-0003), [BST-BGD-0008](tasks-234-273.md#bst-bgd-0008) |
| <a id="run-078"></a>RUN-078 | 226–226 | [BST-NTF-0001](tasks-234-273.md#bst-ntf-0001) |
| <a id="run-079"></a>RUN-079 | 227–230 | [BST-NTF-0002](tasks-234-273.md#bst-ntf-0002), [BST-NTF-0003](tasks-234-273.md#bst-ntf-0003), [BST-NTF-0004](tasks-234-273.md#bst-ntf-0004), [BST-NTF-0007](tasks-234-273.md#bst-ntf-0007) |
| <a id="run-080"></a>RUN-080 | 231–232 | [BST-NTF-0005](tasks-234-273.md#bst-ntf-0005), [BST-NTF-0006](tasks-234-273.md#bst-ntf-0006) |
| <a id="run-081"></a>RUN-081 | 233–233 | [BST-WGT-0001](tasks-234-273.md#bst-wgt-0001) |
| <a id="run-082"></a>RUN-082 | 234–234 | [BST-DIA-0001](tasks-274-313.md#bst-dia-0001) |
| <a id="run-083"></a>RUN-083 | 235–238 | [BST-DIA-0002](tasks-274-313.md#bst-dia-0002), [BST-DIA-0003](tasks-274-313.md#bst-dia-0003), [BST-DIA-0004](tasks-274-313.md#bst-dia-0004), [BST-DIA-0005](tasks-274-313.md#bst-dia-0005) |
| <a id="run-084"></a>RUN-084 | 239–242 | [BST-DIA-0006](tasks-274-313.md#bst-dia-0006), [BST-DIA-0007](tasks-274-313.md#bst-dia-0007), [BST-DIA-0008](tasks-274-313.md#bst-dia-0008), [BST-DIA-0010](tasks-274-313.md#bst-dia-0010) |
| <a id="run-085"></a>RUN-085 | 243–246 | [BST-DIA-0011](tasks-274-313.md#bst-dia-0011), [BST-DIA-0012](tasks-274-313.md#bst-dia-0012), [BST-DIA-0013](tasks-274-313.md#bst-dia-0013), [BST-DIA-0014](tasks-274-313.md#bst-dia-0014) |
| <a id="run-086"></a>RUN-086 | 247–247 | [BST-ACC-0002](tasks-039-079.md#bst-acc-0002) |
| <a id="run-087"></a>RUN-087 | 248–248 | [BST-ANI-0013](tasks-080-119.md#bst-ani-0013) |
| <a id="run-088"></a>RUN-088 | 249–249 | [BST-ANI-0006](tasks-080-119.md#bst-ani-0006) |
| <a id="run-089"></a>RUN-089 | 250–250 | [BST-ANI-0007](tasks-080-119.md#bst-ani-0007) |
| <a id="run-090"></a>RUN-090 | 251–252 | [BST-ACC-0003](tasks-039-079.md#bst-acc-0003), [BST-ACC-0007](tasks-039-079.md#bst-acc-0007) |
| <a id="run-091"></a>RUN-091 | 253–254 | [BST-ACC-0004](tasks-039-079.md#bst-acc-0004), [BST-ACC-0005](tasks-039-079.md#bst-acc-0005) |
| <a id="run-092"></a>RUN-092 | 255–255 | [BST-VAL-0012](tasks-314-351.md#bst-val-0012) |
| <a id="run-093"></a>RUN-093 | 256–256 | [BST-ANI-0008](tasks-080-119.md#bst-ani-0008) |
| <a id="run-094"></a>RUN-094 | 257–257 | [BST-IDN-0014](tasks-080-119.md#bst-idn-0014) |
| <a id="run-095"></a>RUN-095 | 258–258 | [BST-PRV-0008](tasks-120-157.md#bst-prv-0008) |
| <a id="run-096"></a>RUN-096 | 259–259 | [BST-OPS-0022](tasks-197-233.md#bst-ops-0022) |
| <a id="run-097"></a>RUN-097 | 260–260 | [BST-WGT-0005](tasks-274-313.md#bst-wgt-0005) |
| <a id="run-098"></a>RUN-098 | 261–264 | [BST-WGT-0002](tasks-274-313.md#bst-wgt-0002), [BST-WGT-0003](tasks-274-313.md#bst-wgt-0003), [BST-WGT-0004](tasks-274-313.md#bst-wgt-0004), [BST-WGT-0006](tasks-274-313.md#bst-wgt-0006) |
| <a id="run-099"></a>RUN-099 | 265–266 | [BST-WGT-0007](tasks-274-313.md#bst-wgt-0007), [BST-WGT-0008](tasks-274-313.md#bst-wgt-0008) |
| <a id="run-100"></a>RUN-100 | 267–267 | [BST-CFG-0024](tasks-039-079.md#bst-cfg-0024) |
| <a id="run-101"></a>RUN-101 | 268–268 | [BST-DEV-0027](tasks-158-196.md#bst-dev-0027) |
| <a id="run-102"></a>RUN-102 | 269–269 | [BST-CAT-0017](tasks-158-196.md#bst-cat-0017) |
| <a id="run-103"></a>RUN-103 | 270–271 | [BST-VAL-0013](tasks-314-351.md#bst-val-0013), [BST-VAL-0020](tasks-314-351.md#bst-val-0020) |
| <a id="run-104"></a>RUN-104 | 272–272 | [BST-DIA-0015](tasks-274-313.md#bst-dia-0015) |
| <a id="run-105"></a>RUN-105 | 273–273 | [BST-VAL-0007](tasks-314-351.md#bst-val-0007) |
| <a id="run-106"></a>RUN-106 | 274–274 | [BST-APP-0030](tasks-001-038.md#bst-app-0030) |
| <a id="run-107"></a>RUN-107 | 275–275 | [BST-APP-0048](tasks-001-038.md#bst-app-0048) |
| <a id="run-108"></a>RUN-108 | 276–276 | [BST-WGT-0009](tasks-274-313.md#bst-wgt-0009) |
| <a id="run-109"></a>RUN-109 | 277–277 | [BST-DEV-0033](tasks-197-233.md#bst-dev-0033) |
| <a id="run-110"></a>RUN-110 | 278–278 | [BST-DEV-0007](tasks-158-196.md#bst-dev-0007) |
| <a id="run-111"></a>RUN-111 | 279–279 | [BST-VAL-0004](tasks-274-313.md#bst-val-0004) |
| <a id="run-112"></a>RUN-112 | 280–280 | [BST-ACC-0013](tasks-039-079.md#bst-acc-0013) |
| <a id="run-201"></a>RUN-201 | 281–281 | [BST-POR-0010](tasks-080-119.md#bst-por-0010) |
| <a id="run-115"></a>RUN-115 | 282–285 | [BST-POR-0002](tasks-080-119.md#bst-por-0002), [BST-POR-0003](tasks-080-119.md#bst-por-0003), [BST-POR-0004](tasks-080-119.md#bst-por-0004), [BST-POR-0005](tasks-080-119.md#bst-por-0005) |
| <a id="run-116"></a>RUN-116 | 286–288 | [BST-PRV-0002](tasks-080-119.md#bst-prv-0002), [BST-PRV-0003](tasks-080-119.md#bst-prv-0003), [BST-PRV-0004](tasks-080-119.md#bst-prv-0004) |
| <a id="run-117"></a>RUN-117 | 289–289 | [BST-IDN-0006](tasks-080-119.md#bst-idn-0006) |
| <a id="run-118"></a>RUN-118 | 290–290 | [BST-PRV-0005](tasks-080-119.md#bst-prv-0005) |
| <a id="run-119"></a>RUN-119 | 291–292 | [BST-PRV-0006](tasks-080-119.md#bst-prv-0006), [BST-PRV-0009](tasks-120-157.md#bst-prv-0009) |
| <a id="run-120"></a>RUN-120 | 293–293 | [BST-IDN-0016](tasks-080-119.md#bst-idn-0016) |
| <a id="run-121"></a>RUN-121 | 294–294 | [BST-POR-0006](tasks-080-119.md#bst-por-0006) |
| <a id="run-122"></a>RUN-122 | 295–295 | [BST-ART-0017](tasks-120-157.md#bst-art-0017) |
| <a id="run-123"></a>RUN-123 | 296–297 | [BST-VAL-0014](tasks-314-351.md#bst-val-0014), [BST-VAL-0016](tasks-314-351.md#bst-val-0016) |
| <a id="run-124"></a>RUN-124 | 298–298 | [BST-ART-0018](tasks-120-157.md#bst-art-0018) |
| <a id="run-125"></a>RUN-125 | 299–299 | [BST-ART-0021](tasks-120-157.md#bst-art-0021) |
| <a id="run-126"></a>RUN-126 | 300–300 | [BST-VAL-0015](tasks-314-351.md#bst-val-0015) |
| <a id="run-127"></a>RUN-127 | 301–301 | [BST-ART-0023](tasks-120-157.md#bst-art-0023) |
| <a id="run-128"></a>RUN-128 | 302–303 | [BST-APP-0040](tasks-001-038.md#bst-app-0040), [BST-APP-0052](tasks-001-038.md#bst-app-0052) |
| <a id="run-129"></a>RUN-129 | 304–304 | [BST-APP-0032](tasks-001-038.md#bst-app-0032) |
| <a id="run-130"></a>RUN-130 | 305–305 | [BST-VAL-0044](tasks-314-351.md#bst-val-0044) |
| <a id="run-131"></a>RUN-131 | 306–307 | [BST-APP-0039](tasks-001-038.md#bst-app-0039), [BST-APP-0051](tasks-001-038.md#bst-app-0051) |
| <a id="run-132"></a>RUN-132 | 308–308 | [BST-DEV-0037](tasks-197-233.md#bst-dev-0037) |
| <a id="run-133"></a>RUN-133 | 309–309 | [BST-DEV-0006](tasks-158-196.md#bst-dev-0006) |
| <a id="run-134"></a>RUN-134 | 310–310 | [BST-DEV-0035](tasks-197-233.md#bst-dev-0035) |
| <a id="run-135"></a>RUN-135 | 311–311 | [BST-DEV-0036](tasks-197-233.md#bst-dev-0036) |
| <a id="run-136"></a>RUN-136 | 312–312 | [BST-JIT-0006](tasks-234-273.md#bst-jit-0006) |
| <a id="run-137"></a>RUN-137 | 313–313 | [BST-VAL-0017](tasks-314-351.md#bst-val-0017) |
| <a id="run-138"></a>RUN-138 | 314–315 | [BST-DEV-0023](tasks-158-196.md#bst-dev-0023), [BST-DEV-0034](tasks-197-233.md#bst-dev-0034) |
| <a id="run-139"></a>RUN-139 | 316–317 | [BST-DEV-0038](tasks-197-233.md#bst-dev-0038), [BST-DEV-0039](tasks-197-233.md#bst-dev-0039) |
| <a id="run-140"></a>RUN-140 | 318–318 | [BST-OPS-0005](tasks-197-233.md#bst-ops-0005) |
| <a id="run-141"></a>RUN-141 | 319–319 | [BST-JIT-0009](tasks-234-273.md#bst-jit-0009) |
| <a id="run-142"></a>RUN-142 | 320–320 | [BST-JIT-0002](tasks-234-273.md#bst-jit-0002) |
| <a id="run-143"></a>RUN-143 | 321–321 | [BST-JIT-0003](tasks-234-273.md#bst-jit-0003) |
| <a id="run-144"></a>RUN-144 | 322–322 | [BST-VAL-0022](tasks-314-351.md#bst-val-0022) |
| <a id="run-145"></a>RUN-145 | 323–324 | [BST-OPS-0016](tasks-197-233.md#bst-ops-0016), [BST-OPS-0021](tasks-197-233.md#bst-ops-0021) |
| <a id="run-146"></a>RUN-146 | 325–328 | [BST-OPS-0006](tasks-197-233.md#bst-ops-0006), [BST-OPS-0007](tasks-197-233.md#bst-ops-0007), [BST-OPS-0013](tasks-197-233.md#bst-ops-0013), [BST-OPS-0015](tasks-197-233.md#bst-ops-0015) |
| <a id="run-147"></a>RUN-147 | 329–332 | [BST-OPS-0012](tasks-197-233.md#bst-ops-0012), [BST-OPS-0014](tasks-197-233.md#bst-ops-0014), [BST-OPS-0019](tasks-197-233.md#bst-ops-0019), [BST-OPS-0023](tasks-197-233.md#bst-ops-0023) |
| <a id="run-148"></a>RUN-148 | 333–333 | [BST-BAK-0016](tasks-234-273.md#bst-bak-0016) |
| <a id="run-149"></a>RUN-149 | 334–335 | [BST-OPS-0020](tasks-197-233.md#bst-ops-0020), [BST-OPS-0024](tasks-197-233.md#bst-ops-0024) |
| <a id="run-150"></a>RUN-150 | 336–339 | [BST-BGD-0004](tasks-234-273.md#bst-bgd-0004), [BST-BGD-0005](tasks-234-273.md#bst-bgd-0005), [BST-BGD-0009](tasks-234-273.md#bst-bgd-0009), [BST-BGD-0010](tasks-234-273.md#bst-bgd-0010) |
| <a id="run-151"></a>RUN-151 | 340–342 | [BST-VAL-0018](tasks-314-351.md#bst-val-0018), [BST-VAL-0019](tasks-314-351.md#bst-val-0019), [BST-VAL-0024](tasks-314-351.md#bst-val-0024) |
| <a id="run-152"></a>RUN-152 | 343–344 | [BST-BGD-0006](tasks-234-273.md#bst-bgd-0006), [BST-BGD-0007](tasks-234-273.md#bst-bgd-0007) |
| <a id="run-153"></a>RUN-153 | 345–346 | [BST-VAL-0003](tasks-274-313.md#bst-val-0003), [BST-VAL-0005](tasks-274-313.md#bst-val-0005) |
| <a id="run-154"></a>RUN-154 | 347–347 | [BST-PRV-0007](tasks-120-157.md#bst-prv-0007) |
| <a id="run-155"></a>RUN-155 | 348–348 | [BST-DIA-0009](tasks-274-313.md#bst-dia-0009) |
| <a id="run-156"></a>RUN-156 | 349–349 | [BST-VAL-0023](tasks-314-351.md#bst-val-0023) |
| <a id="run-157"></a>RUN-157 | 350–350 | [BST-APP-0033](tasks-001-038.md#bst-app-0033) |
| <a id="run-158"></a>RUN-158 | 351–351 | [BST-BAK-0004](tasks-197-233.md#bst-bak-0004) |
| <a id="run-159"></a>RUN-159 | 352–353 | [BST-BAK-0008](tasks-234-273.md#bst-bak-0008), [BST-BAK-0011](tasks-234-273.md#bst-bak-0011) |
| <a id="run-160"></a>RUN-160 | 354–356 | [BST-BAK-0009](tasks-234-273.md#bst-bak-0009), [BST-BAK-0010](tasks-234-273.md#bst-bak-0010), [BST-BAK-0018](tasks-234-273.md#bst-bak-0018) |
| <a id="run-161"></a>RUN-161 | 357–357 | [BST-VAL-0021](tasks-314-351.md#bst-val-0021) |
| <a id="run-162"></a>RUN-162 | 358–358 | [BST-APP-0034](tasks-001-038.md#bst-app-0034) |
| <a id="run-163"></a>RUN-163 | 359–365 | [BST-APP-0041](tasks-001-038.md#bst-app-0041), [BST-APP-0042](tasks-001-038.md#bst-app-0042), [BST-APP-0053](tasks-001-038.md#bst-app-0053), [BST-APP-0043](tasks-001-038.md#bst-app-0043), [BST-APP-0054](tasks-001-038.md#bst-app-0054), [BST-APP-0044](tasks-001-038.md#bst-app-0044), [BST-APP-0055](tasks-001-038.md#bst-app-0055) |
| <a id="run-164"></a>RUN-164 | 366–366 | [BST-APP-0035](tasks-001-038.md#bst-app-0035) |
| <a id="run-165"></a>RUN-165 | 367–367 | [BST-VAL-0038](tasks-314-351.md#bst-val-0038) |
| <a id="run-166"></a>RUN-166 | 368–368 | [BST-APP-0036](tasks-001-038.md#bst-app-0036) |
| <a id="run-167"></a>RUN-167 | 369–369 | [BST-VAL-0029](tasks-314-351.md#bst-val-0029) |
| <a id="run-168"></a>RUN-168 | 370–372 | [BST-APP-0045](tasks-001-038.md#bst-app-0045), [BST-APP-0046](tasks-001-038.md#bst-app-0046), [BST-APP-0047](tasks-001-038.md#bst-app-0047) |
| <a id="run-169"></a>RUN-169 | 373–373 | [BST-VAL-0031](tasks-314-351.md#bst-val-0031) |
| <a id="run-170"></a>RUN-170 | 374–375 | [BST-VAL-0028](tasks-314-351.md#bst-val-0028), [BST-VAL-0032](tasks-314-351.md#bst-val-0032) |
| <a id="run-171"></a>RUN-171 | 376–376 | [BST-VAL-0030](tasks-314-351.md#bst-val-0030) |
| <a id="run-172"></a>RUN-172 | 377–379 | [BST-APP-0049](tasks-001-038.md#bst-app-0049), [BST-APP-0050](tasks-001-038.md#bst-app-0050), [BST-APP-0056](tasks-001-038.md#bst-app-0056) |
| <a id="run-173"></a>RUN-173 | 380–380 | [BST-VAL-0053](tasks-314-351.md#bst-val-0053) |
| <a id="run-174"></a>RUN-174 | 381–381 | [BST-VAL-0010](tasks-314-351.md#bst-val-0010) |
| <a id="run-175"></a>RUN-175 | 382–382 | [BST-VAL-0052](tasks-314-351.md#bst-val-0052) |
| <a id="run-176"></a>RUN-176 | 383–383 | [BST-VAL-0041](tasks-314-351.md#bst-val-0041) |
| <a id="run-177"></a>RUN-177 | 384–385 | [BST-VAL-0027](tasks-314-351.md#bst-val-0027), [BST-VAL-0040](tasks-314-351.md#bst-val-0040) |
| <a id="run-178"></a>RUN-178 | 386–386 | [BST-VAL-0033](tasks-314-351.md#bst-val-0033) |
| <a id="run-179"></a>RUN-179 | 387–387 | [BST-VAL-0046](tasks-314-351.md#bst-val-0046) |
| <a id="run-180"></a>RUN-180 | 388–388 | [BST-VAL-0025](tasks-314-351.md#bst-val-0025) |
| <a id="run-181"></a>RUN-181 | 389–389 | [BST-VAL-0039](tasks-314-351.md#bst-val-0039) |
| <a id="run-182"></a>RUN-182 | 390–390 | [BST-VAL-0054](tasks-314-351.md#bst-val-0054) |
| <a id="run-183"></a>RUN-183 | 391–391 | [BST-VAL-0034](tasks-314-351.md#bst-val-0034) |
| <a id="run-184"></a>RUN-184 | 392–394 | [BST-VAL-0035](tasks-314-351.md#bst-val-0035), [BST-VAL-0036](tasks-314-351.md#bst-val-0036), [BST-VAL-0037](tasks-314-351.md#bst-val-0037) |
| <a id="run-185"></a>RUN-185 | 395–396 | [BST-VAL-0047](tasks-314-351.md#bst-val-0047), [BST-VAL-0051](tasks-314-351.md#bst-val-0051) |
| <a id="run-186"></a>RUN-186 | 397–397 | [BST-VAL-0042](tasks-314-351.md#bst-val-0042) |
| <a id="run-187"></a>RUN-187 | 398–398 | [BST-VAL-0043](tasks-314-351.md#bst-val-0043) |
<!-- END ROADMAP BATCHES -->

### Historical batch references

<!-- BEGIN ROADMAP LEGACY BATCHES -->
| Former group | Active run positions |
| --- | --- |
| <a id="batch-015"></a>BATCH-015 | [RUN-004](#run-004) |
| <a id="batch-016"></a>BATCH-016 | [RUN-005](#run-005), [RUN-009](#run-009), [RUN-013](#run-013) |
| <a id="batch-017"></a>BATCH-017 | [RUN-006](#run-006) |
| <a id="batch-018"></a>BATCH-018 | [RUN-007](#run-007) |
| <a id="batch-019"></a>BATCH-019 | [RUN-008](#run-008), [RUN-010](#run-010) |
| <a id="batch-020"></a>BATCH-020 | [RUN-011](#run-011) |
| <a id="batch-021"></a>BATCH-021 | [RUN-012](#run-012) |
| <a id="batch-022"></a>BATCH-022 | [RUN-014](#run-014), [RUN-016](#run-016) |
| <a id="batch-023"></a>BATCH-023 | [RUN-018](#run-018), [RUN-198](#run-198) |
| <a id="batch-024"></a>BATCH-024 | [RUN-199](#run-199), [RUN-019](#run-019) |
| <a id="batch-025"></a>BATCH-025 | [RUN-020](#run-020), [RUN-022](#run-022) |
| <a id="batch-026"></a>BATCH-026 | [RUN-023](#run-023) |
| <a id="batch-027"></a>BATCH-027 | [RUN-024](#run-024) |
| <a id="batch-028"></a>BATCH-028 | [RUN-026](#run-026), [RUN-028](#run-028) |
| <a id="batch-029"></a>BATCH-029 | [RUN-029](#run-029) |
| <a id="batch-030"></a>BATCH-030 | [RUN-030](#run-030) |
| <a id="batch-031"></a>BATCH-031 | [RUN-031](#run-031) |
| <a id="batch-032"></a>BATCH-032 | [RUN-032](#run-032) |
| <a id="batch-033"></a>BATCH-033 | [RUN-033](#run-033) |
| <a id="batch-034"></a>BATCH-034 | [RUN-034](#run-034) |
| <a id="batch-035"></a>BATCH-035 | [RUN-035](#run-035) |
| <a id="batch-036"></a>BATCH-036 | [RUN-036](#run-036) |
| <a id="batch-037"></a>BATCH-037 | [RUN-037](#run-037) |
| <a id="batch-038"></a>BATCH-038 | [RUN-038](#run-038) |
| <a id="batch-039"></a>BATCH-039 | [RUN-039](#run-039) |
| <a id="batch-040"></a>BATCH-040 | [RUN-040](#run-040) |
| <a id="batch-041"></a>BATCH-041 | [RUN-041](#run-041), [RUN-134](#run-134) |
| <a id="batch-042"></a>BATCH-042 | [RUN-188](#run-188) |
| <a id="batch-043"></a>BATCH-043 | [RUN-189](#run-189), [RUN-190](#run-190), [RUN-197](#run-197), [RUN-043](#run-043) |
| <a id="batch-044"></a>BATCH-044 | [RUN-191](#run-191), [RUN-044](#run-044) |
| <a id="batch-045"></a>BATCH-045 | [RUN-192](#run-192), [RUN-193](#run-193), [RUN-194](#run-194), [RUN-045](#run-045) |
| <a id="batch-046"></a>BATCH-046 | [RUN-046](#run-046), [RUN-135](#run-135) |
| <a id="batch-047"></a>BATCH-047 | [RUN-047](#run-047) |
| <a id="batch-048"></a>BATCH-048 | [RUN-195](#run-195) |
| <a id="batch-049"></a>BATCH-049 | [RUN-049](#run-049) |
| <a id="batch-050"></a>BATCH-050 | [RUN-050](#run-050) |
| <a id="batch-051"></a>BATCH-051 | [RUN-051](#run-051) |
| <a id="batch-052"></a>BATCH-052 | [RUN-052](#run-052) |
| <a id="batch-053"></a>BATCH-053 | [RUN-053](#run-053) |
| <a id="batch-054"></a>BATCH-054 | [RUN-054](#run-054) |
| <a id="batch-055"></a>BATCH-055 | [RUN-055](#run-055) |
| <a id="batch-056"></a>BATCH-056 | [RUN-056](#run-056) |
| <a id="batch-057"></a>BATCH-057 | [RUN-059](#run-059) |
| <a id="batch-058"></a>BATCH-058 | [RUN-060](#run-060) |
| <a id="batch-059"></a>BATCH-059 | [RUN-061](#run-061) |
| <a id="batch-060"></a>BATCH-060 | [RUN-062](#run-062) |
| <a id="batch-061"></a>BATCH-061 | [RUN-063](#run-063) |
| <a id="batch-062"></a>BATCH-062 | [RUN-064](#run-064) |
| <a id="batch-063"></a>BATCH-063 | [RUN-065](#run-065) |
| <a id="batch-064"></a>BATCH-064 | [RUN-066](#run-066) |
| <a id="batch-065"></a>BATCH-065 | [RUN-067](#run-067), [RUN-069](#run-069) |
| <a id="batch-066"></a>BATCH-066 | [RUN-070](#run-070) |
| <a id="batch-067"></a>BATCH-067 | [RUN-071](#run-071) |
| <a id="batch-068"></a>BATCH-068 | [RUN-072](#run-072) |
| <a id="batch-069"></a>BATCH-069 | [RUN-073](#run-073) |
| <a id="batch-070"></a>BATCH-070 | [RUN-074](#run-074), [RUN-136](#run-136), [RUN-142](#run-142) |
| <a id="batch-071"></a>BATCH-071 | [RUN-075](#run-075), [RUN-143](#run-143) |
| <a id="batch-072"></a>BATCH-072 | [RUN-076](#run-076) |
| <a id="batch-073"></a>BATCH-073 | [RUN-077](#run-077) |
| <a id="batch-074"></a>BATCH-074 | [RUN-078](#run-078) |
| <a id="batch-075"></a>BATCH-075 | [RUN-079](#run-079) |
| <a id="batch-076"></a>BATCH-076 | [RUN-080](#run-080) |
| <a id="batch-077"></a>BATCH-077 | [RUN-081](#run-081) |
| <a id="batch-078"></a>BATCH-078 | [RUN-082](#run-082) |
| <a id="batch-079"></a>BATCH-079 | [RUN-083](#run-083) |
| <a id="batch-080"></a>BATCH-080 | [RUN-084](#run-084) |
| <a id="batch-081"></a>BATCH-081 | [RUN-085](#run-085) |
| <a id="batch-082"></a>BATCH-082 | [RUN-086](#run-086) |
| <a id="batch-083"></a>BATCH-083 | [RUN-090](#run-090) |
| <a id="batch-084"></a>BATCH-084 | [RUN-091](#run-091) |
| <a id="batch-085"></a>BATCH-085 | [RUN-092](#run-092), [RUN-144](#run-144) |
| <a id="batch-086"></a>BATCH-086 | [RUN-088](#run-088) |
| <a id="batch-087"></a>BATCH-087 | [RUN-089](#run-089), [RUN-093](#run-093) |
| <a id="batch-088"></a>BATCH-088 | [RUN-094](#run-094) |
| <a id="batch-089"></a>BATCH-089 | [RUN-095](#run-095) |
| <a id="batch-090"></a>BATCH-090 | [RUN-096](#run-096) |
| <a id="batch-091"></a>BATCH-091 | [RUN-097](#run-097) |
| <a id="batch-092"></a>BATCH-092 | [RUN-098](#run-098) |
| <a id="batch-093"></a>BATCH-093 | [RUN-099](#run-099) |
| <a id="batch-094"></a>BATCH-094 | [RUN-100](#run-100) |
| <a id="batch-095"></a>BATCH-095 | [RUN-101](#run-101) |
| <a id="batch-096"></a>BATCH-096 | [RUN-102](#run-102) |
| <a id="batch-097"></a>BATCH-097 | [RUN-103](#run-103) |
| <a id="batch-098"></a>BATCH-098 | [RUN-104](#run-104) |
| <a id="batch-099"></a>BATCH-099 | [RUN-105](#run-105) |
| <a id="batch-100"></a>BATCH-100 | [RUN-180](#run-180) |
| <a id="batch-101"></a>BATCH-101 | [RUN-106](#run-106) |
| <a id="batch-102"></a>BATCH-102 | [RUN-108](#run-108) |
| <a id="batch-103"></a>BATCH-103 | [RUN-109](#run-109) |
| <a id="batch-104"></a>BATCH-104 | [RUN-110](#run-110) |
| <a id="batch-105"></a>BATCH-105 | [RUN-111](#run-111) |
| <a id="batch-106"></a>BATCH-106 | [RUN-137](#run-137) |
| <a id="batch-107"></a>BATCH-107 | [RUN-112](#run-112) |
| <a id="batch-108"></a>BATCH-108 | [RUN-130](#run-130) |
| <a id="batch-109"></a>BATCH-109 | [RUN-167](#run-167) |
| <a id="batch-110"></a>BATCH-110 | [RUN-196](#run-196) |
| <a id="batch-111"></a>BATCH-111 | [RUN-115](#run-115) |
| <a id="batch-112"></a>BATCH-112 | [RUN-116](#run-116) |
| <a id="batch-113"></a>BATCH-113 | [RUN-117](#run-117) |
| <a id="batch-114"></a>BATCH-114 | [RUN-118](#run-118) |
| <a id="batch-115"></a>BATCH-115 | [RUN-119](#run-119) |
| <a id="batch-116"></a>BATCH-116 | [RUN-120](#run-120) |
| <a id="batch-117"></a>BATCH-117 | [RUN-121](#run-121) |
| <a id="batch-118"></a>BATCH-118 | [RUN-122](#run-122) |
| <a id="batch-119"></a>BATCH-119 | [RUN-123](#run-123) |
| <a id="batch-120"></a>BATCH-120 | [RUN-124](#run-124) |
| <a id="batch-121"></a>BATCH-121 | [RUN-125](#run-125) |
| <a id="batch-122"></a>BATCH-122 | [RUN-126](#run-126) |
| <a id="batch-123"></a>BATCH-123 | [RUN-181](#run-181) |
| <a id="batch-124"></a>BATCH-124 | [RUN-127](#run-127) |
| <a id="batch-125"></a>BATCH-125 | [RUN-129](#run-129) |
| <a id="batch-126"></a>BATCH-126 | [RUN-132](#run-132) |
| <a id="batch-127"></a>BATCH-127 | [RUN-133](#run-133) |
| <a id="batch-128"></a>BATCH-128 | [RUN-138](#run-138) |
| <a id="batch-129"></a>BATCH-129 | [RUN-140](#run-140), [RUN-145](#run-145) |
| <a id="batch-130"></a>BATCH-130 | [RUN-146](#run-146) |
| <a id="batch-131"></a>BATCH-131 | [RUN-147](#run-147) |
| <a id="batch-132"></a>BATCH-132 | [RUN-148](#run-148), [RUN-159](#run-159) |
| <a id="batch-133"></a>BATCH-133 | [RUN-160](#run-160) |
| <a id="batch-134"></a>BATCH-134 | [RUN-149](#run-149) |
| <a id="batch-135"></a>BATCH-135 | [RUN-150](#run-150) |
| <a id="batch-136"></a>BATCH-136 | [RUN-151](#run-151), [RUN-161](#run-161) |
| <a id="batch-137"></a>BATCH-137 | [RUN-152](#run-152) |
| <a id="batch-138"></a>BATCH-138 | [RUN-153](#run-153) |
| <a id="batch-139"></a>BATCH-139 | [RUN-174](#run-174), [RUN-176](#run-176) |
| <a id="batch-140"></a>BATCH-140 | [RUN-177](#run-177) |
| <a id="batch-141"></a>BATCH-141 | [RUN-154](#run-154) |
| <a id="batch-142"></a>BATCH-142 | [RUN-155](#run-155) |
| <a id="batch-143"></a>BATCH-143 | [RUN-156](#run-156) |
| <a id="batch-144"></a>BATCH-144 | [RUN-157](#run-157) |
| <a id="batch-145"></a>BATCH-145 | [RUN-169](#run-169) |
| <a id="batch-146"></a>BATCH-146 | [RUN-170](#run-170) |
| <a id="batch-147"></a>BATCH-147 | [RUN-171](#run-171) |
| <a id="batch-148"></a>BATCH-148 | [RUN-158](#run-158) |
| <a id="batch-149"></a>BATCH-149 | [RUN-162](#run-162) |
| <a id="batch-150"></a>BATCH-150 | [RUN-178](#run-178), [RUN-183](#run-183) |
| <a id="batch-151"></a>BATCH-151 | [RUN-164](#run-164) |
| <a id="batch-152"></a>BATCH-152 | [RUN-184](#run-184) |
| <a id="batch-153"></a>BATCH-153 | [RUN-165](#run-165) |
| <a id="batch-154"></a>BATCH-154 | [RUN-186](#run-186) |
| <a id="batch-155"></a>BATCH-155 | [RUN-166](#run-166) |
| <a id="batch-156"></a>BATCH-156 | [RUN-187](#run-187) |
<!-- END ROADMAP LEGACY BATCHES -->

## Phase 2.5 execution readiness

Historical planning and validation record. Use the canonical index for current positions, readiness and ordering.

### BATCH-001 execution and completion

The first batch can start with [BST-APP-0001](tasks-001-038.md#bst-app-0001) under a separate implementation request.
No native artifact, Apple account, team grant, external service, VPN, signing identity or physical device is an input
to this batch. Build configuration uses fixture IDs. No package uses a remote dependency in the first batch.

| In order                                      | Output and prerequisite                                                                                                                                                                                                       | Required evidence                                                                                                                                            |
|-----------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------|
| [BST-APP-0001](tasks-001-038.md#bst-app-0001) | Independent Swift 6 project, four local package manifests with buildable Sources/Tests, three target entry points, fixture IDs, shared schemes and the local test plan. Uses accepted ADR-010 and a compatible SDK/toolchain. | Host package smoke tests, effective settings/import graph, unsigned iOS and simulator builds of app, helper and widget, and local XCTest target compilation. |
| [BST-APP-0002](tasks-001-038.md#bst-app-0002) | Scope, frozen context and identities in the Domain target. Requires the workspace. Shared keys cover the 26 record contracts, with record implementations delegated to their owners.                                          | Domain type and scope fixtures, including distinct device/source keys, scoped teams and digest types.                                                        |
| [BST-APP-0003](tasks-001-038.md#bst-app-0003) | Failure, deadlines and single-use decision validation. Requires the typed scope and operation identities.                                                                                                                     | Domain fixtures with controlled time, malformed/stale/duplicate decisions and redacted error receipts.                                                       |
| [BST-OPS-0001](tasks-197-233.md#bst-ops-0001) | Pure ten-state reducer with typed guard/effect values. Requires IDs and Failure.                                                                                                                                              | Complete allowed/denied transition table, terminal/cancellation/interruption/unknown-effect cases and equal-input replay.                                    |
| [BST-APP-0004](tasks-001-038.md#bst-app-0004) | Test plan and repeatable fault probes. Requires the workspace, IDs, failures and reducer.                                                                                                                                     | Package tests plus actual simulator XCTest execution with before/after-submit, acknowledgement, save and cleanup faults and fixture secret checks.           |

From the byStore checkout, after the corresponding files exist, record `xcodebuild -version`, `swift --version`,
`xcodebuild -showsdks`, and `xcrun simctl list runtimes`. Run the following on a compatible Mac. Retain
command lines, effective settings, discovered/ran test counts and pass/fail diagnostics. Use a new scratch directory
per execution. The package tests use the host macOS SDK and never substitute for iOS builds or simulator execution.

```sh
export BYSTORE_RECOVERY_SNAPSHOT_ROOT="${BYSTORE_RECOVERY_SNAPSHOT_ROOT:?Set the canonical recovery snapshot root}"
export BYSTORE_EVIDENCE_ROOT="${BYSTORE_EVIDENCE_ROOT:?Set the canonical evidence root}"
export BYSTORE_TASK_TMP_ROOT="${BYSTORE_TASK_TMP_ROOT:?Set the approved external task temporary root}"
export TMPDIR="$BYSTORE_TASK_TMP_ROOT"
workspace_record=$(python3 scripts/task_workspace.py create --task-id "${TASK_ID:?Set the current BST task id}") || exit 1
batch_scratch=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["workspace"])' <<<"$workspace_record")
for package in ByStoreDomain ByStoreWorkflows ByStoreInfrastructure ByStoreWidgetShared; do
  swift test --package-path "Packages/$package" \
    --scratch-path "$batch_scratch/$package" --disable-automatic-resolution || exit 1
done
for scheme in ByStoreLocal ByStoreBackupHelper ByStoreWidgets; do
  for destination in 'generic/platform=iOS' 'generic/platform=iOS Simulator'; do
    xcodebuild -project ByStore.xcodeproj -scheme "$scheme" -configuration Debug \
      -destination "$destination" -derivedDataPath "$batch_scratch/xcode" \
      -disableAutomaticPackageResolution -showBuildSettings CODE_SIGNING_ALLOWED=NO || exit 1
    xcodebuild -project ByStore.xcodeproj -scheme "$scheme" -configuration Debug \
      -destination "$destination" -derivedDataPath "$batch_scratch/xcode" \
      -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO build || exit 1
  done
done
xcodebuild -project ByStore.xcodeproj -scheme ByStoreLocal -testPlan ByStoreLocal \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$batch_scratch/xcode" -disableAutomaticPackageResolution \
  CODE_SIGNING_ALLOWED=NO build-for-testing
```

Run the local XCTest plan on a simulator selected from `xcrun simctl list devices available`. Set
`bystore_simulator_id` to the exact simulator UDID before running this command. The local test plan uses
simulator-only signing, with no team or provisioning profile.

```sh
xcodebuild -project ByStore.xcodeproj -scheme ByStoreLocal -testPlan ByStoreLocal \
  -configuration Debug -destination "platform=iOS Simulator,id=$bystore_simulator_id" \
  -derivedDataPath "$batch_scratch/xcode" -disableAutomaticPackageResolution test
```

After the test command has exited, collect its logs, publish and verify the required evidence, regenerate the roadmap,
and confirm affected receipts and qualification artifacts are current or explicitly preserved. Then seal and audit the
workspace. The following is the successful-task example; for a failed or cancelled run, record the corresponding
`--outcome` and retain any diagnostics that are not yet preserved elsewhere. A blocked runtime gate must remain
recorded as blocked even though the validation attempt is complete.

```sh
python3 scripts/task_workspace.py seal --workspace "$batch_scratch" --outcome completed \
  --validation-complete --logs-collected --evidence-published --evidence-verified \
  --roadmap-regenerated --receipts-current --required-artifacts-preserved \
  --reference-audit-complete --no-active-processes
# If the manifest retains diagnostics, run this only after external preservation and verification:
python3 scripts/task_workspace.py release-retained --workspace "$batch_scratch" \
  --validation-complete --logs-collected --evidence-published --evidence-verified \
  --roadmap-regenerated --receipts-current --required-artifacts-preserved \
  --reference-audit-complete --no-active-processes
# Audit first; inspect the report and use --apply only after every check passes.
python3 scripts/task_workspace.py cleanup --workspace "$batch_scratch"
python3 scripts/task_workspace.py cleanup --workspace "$batch_scratch" --apply
```

Before workspace implementation, Phase 2.5 observed Xcode 27.2, Apple Swift 6.4.2, iOS and simulator SDK 27.2
with deployment floor 15.0, and no installed simulator runtime. Current implementation and test receipts live in the
five task records. If a runtime is unavailable, the simulator execution gate stays open until an actual run.
Physical deployment and availability qualification remain G01.

### First executable sequence and parallel work

The five BATCH-001 implementations are recorded as delivered. Simulator execution and the OPS-0001 integration
matrices remain open. A consumer of the compiled Domain models, reducer or deterministic fixtures checks those outputs
and its applicable local evidence. A task that consumes simulator results still needs the runtime receipt.

BATCH-002 contains independent source-grant, resource and build-tool inventories. Source and strategy review for
the selected and optional native paths can also proceed within the named task scope. Actual builds and real use
require the specified source, toolchain, rights, artifact and cell evidence.

BST-PST-0010 provides shared protected values in BATCH-003 ahead of the owner ports and the full BST-PST-0009
contract. BST-PST-0009 consumes those owner approval DTOs and the common journal values. The M17 contract precedes
the concrete store, vault and file adapters. Those three adapters can proceed independently once their typed inputs
are available. The journal then consumes the store and reducer outputs. The configuration
schema and owner repository supply the scoped configuration change service. Use the index for the exact sequence
and the graph to identify work that can run in parallel.

The durable standalone signing/export coordinator is part of MS-06. MS-01 retains the pure M08 contract and its
testable foundations, including the shared observation and recovery declarations. The coordinator consumes the later
signing, export and committed journal implementations.

BST-APP-0014 delivers the device XCTest host and plan. The corresponding suite tasks consume those build inputs.
Signed hardware, release and service cells have independent evidence requirements. See the
[device validation contract](execution-contract-and-validation.md#physical-device-validation).

### Scope of the technical audit

The prior audit reconciled 351 task records. The stabilization adds one Domain foundation, giving 352 tasks in 156
batches and 12 milestones. The existing task, batch, milestone and accepted requirement IDs are preserved.
Structural checks verify references and scheduling. Pinned source inspection verifies source paths and selected
branches across the 19 domains. Actual contract behavior, adapter/device results, linked artifact rights,
operating-system compatibility and release eligibility require their own evidence.
Native/Apple/service qualification tasks need named authorization. Public free distribution still needs an
owner-selected source-license/profile and channel under DG-001.
