# byStore roadmap index

Read the files in the order listed below to follow the original roadmap. Use the batch table to follow execution order
and open the linked task definitions.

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

## Batch execution order

[Milestones](roadmap/execution.md#integration-milestones) · [All batches](roadmap/execution.md#recommended-implementation-batches) · [BATCH-001 execution and completion](roadmap/execution.md#batch-001-execution-and-completion)

- [Execution positions 001–020](roadmap/execution.md#batch-001)
- [Execution positions 021–040](roadmap/execution.md#batch-021)
- [Execution positions 041–060](roadmap/execution.md#batch-041)
- [Execution positions 061–080](roadmap/execution.md#batch-061)
- [Execution positions 081–100](roadmap/execution.md#batch-081)
- [Execution positions 101–120](roadmap/execution.md#batch-101)
- [Execution positions 121–140](roadmap/execution.md#batch-122)
- [Execution positions 141–156](roadmap/execution.md#batch-143)

## Current foundation status

- [BST-APP-0001](roadmap/tasks-001-038.md#bst-app-0001) is IMPLEMENTED; validation remains BLOCKED at its simulator gate.
- [BST-APP-0002](roadmap/tasks-001-038.md#bst-app-0002) is IMPLEMENTED; 12 package tests, cross-ID type checks and generic iOS/simulator builds passed. Its simulator test-plan execution remains BLOCKED because this host has no installed runtime.
- [BST-APP-0003](roadmap/tasks-001-038.md#bst-app-0003) is IMPLEMENTED; 10 focused Domain tests and generic iOS/simulator app and test-bundle builds passed. Its simulator test-plan execution remains BLOCKED because this host has no installed runtime.
- [BST-OPS-0001](roadmap/tasks-197-233.md#bst-ops-0001) is IMPLEMENTED; 18 reducer tests, all four package suites, generic iOS/simulator builds and simulator test-bundle compilation passed. Validation remains BLOCKED on the mandatory full T08 install/journal, T09 refresh and T15 persistence/security matrices, which require their M11/M17 owner integrations.
- [BST-APP-0004](roadmap/tasks-001-038.md#bst-app-0004) is IMPLEMENTED; all four package suites (40 tests), 10 deterministic operation cases in a temporary host-only runner, six generic scheme builds and simulator test-bundle compilation passed. Its simulator test-plan execution remains BLOCKED because no runtime is installed. BATCH-001 also retains the unchanged BST-OPS-0001 T08/T09/T15 integration blockers.

Per-task commands, evidence and blocker resolution are recorded in the linked specifications and [task index](roadmap/task-index.md).
