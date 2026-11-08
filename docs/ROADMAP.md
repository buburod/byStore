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

The first unfinished task with recorded READY status is [BST-VAL-0002](roadmap/tasks-274-313.md#bst-val-0002).
Its source grant and notice inventory has no undelivered implementation inputs. Use the
[task index](roadmap/task-index.md#task-index-and-current-counts) for current counts and readiness.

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
- [BST-PST-0001](roadmap/tasks-274-313.md#bst-pst-0001) is BLOCKED before implementation because its hard
  dependency [BST-PST-0009](roadmap/tasks-274-313.md#bst-pst-0009) remains DRAFT/NOT_RUN and the required Domain-owned
  CON-M17 types are absent. Existing package tests and ByStoreLocal generic iOS/simulator builds passed as baseline
  only; no Core Data implementation or task tests were added.

Per-task commands, evidence and blocker resolution are recorded in the linked specifications
and [task index](roadmap/task-index.md).
