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

The task records declare exact deliverables and prerequisites. Regenerate the index, groups and graph together under
the [dependency integrity rules](roadmap/execution-contract-and-validation.md#dependency-integrity-audit).
A later qualification gate can remain open after its implementation output is available.

## Active production sequence

<!-- BEGIN ROADMAP OVERVIEW -->
The active sequence retains committed positions 001–042 and enrolls 394 issues.

The first post-prefix issue is [BST-PST-0006](roadmap/tasks-274-313.md#bst-pst-0006) at 043, IMPLEMENTED / PASS. The first separately READY entry is [BST-DEV-0023](roadmap/tasks-158-196.md#bst-dev-0023) at 314.

Terminal acceptance [BST-VAL-0043](roadmap/tasks-314-351.md#bst-val-0043) reaches all 393 preceding issues. The graph tracks exact deliverables and scope independently of execution, device, rights and release evidence.
<!-- END ROADMAP OVERVIEW -->

### Portal architecture reconciliation

Positions 001–091 retain their checkpoints. [BST-POR-0009](roadmap/tasks-080-119.md#bst-por-0009) adds the scoped
observation and cache foundation under [ADR-031](DECISIONS.md#adr-031) and [ADR-032](DECISIONS.md#adr-032).
[BST-POR-0008](roadmap/tasks-080-119.md#bst-por-0008) retains bounded read transport and the certificate-only local
admission and transport work. [BST-POR-0010](roadmap/tasks-080-119.md#bst-por-0010) retains every other mutation
and its qualification cells. The certificate exception applies only to revocation and no external action is qualified
by a local fixture. The task index supplies the current positions and lifecycle.

The [product decisions](DECISIONS.md#adr-015) of 2026-12-24 separate synthetic loading at 249 from real
ADI admission. Position 274 uses the approved logical namespace. The four [operation policies](DECISIONS.md#adr-032)
are decided for 281. Position 306 still needs actual wire evidence. The Wi-Fi composition (BST-APP-0047)
moves from 376 to 372 to supply its G05 test at 373. The other three checks follow in their original order.
All seven review positions remain fixed. Implementation can resume at 124 while 123 still awaits G02.

[Production task allocations](roadmap/dependency-graph.md#adr-027-production-sequence) ·
[Working-tree reconciliation](roadmap/audit-ledger.md#production-restructuring-and-worktree-reconciliation) ·
[Readiness and closure rules](roadmap/planning-and-rules.md#production-readiness-and-evidence)

## Qualification and review

The [owner-approved release policy](DECISIONS.md#bst-val-0050-release-policy) sets first-party terms.
[Third-party notices](../THIRD_PARTY_NOTICES.md) identify applicable component terms. Channel rights, exact
candidate signing, source delivery and independent install/update require their own qualification.

The [formal review checkpoints](roadmap/task-index.md#formal-review-checkpoints) verify earlier cross-owner
composition, parity and release readiness. The [execution contract](roadmap/execution-contract-and-validation.md)
defines how to record tested sources and evidence. Historical validation results remain in their exact task
records and immutable receipts. Use the generated index for the current result.
