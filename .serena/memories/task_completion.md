# byStore task completion

- Before implementation, read the full task record, direct dependencies and exact outputs, canonical sequence, dependency graph, execution/validation contract, relevant CON/ENT/P/EV/ADR records, and existing owner Domain types.
- Confirm direct dependencies have delivered outputs and scoped checks; do not infer readiness from labels alone.
- Run focused tests and all applicable four-package tests/builds. Run generic iOS and simulator builds plus simulator build-for-testing when requested; distinguish compilation from runtime execution.
- Run `python3 scripts/tools.py --check --json` and `git diff --check`; record exact results.
- Update implementation_status, validation_status, each mandatory validation gate and derived_done independently in the task record. A contract implementation can be IMPLEMENTED while qualification stays BLOCKED; never claim tests not run.
- Recalculate task-index pending implementation counts for direct consumers and remove stale blocker references to the delivered output. Promote a consumer only when all actual readiness criteria are met.
- Synchronize task-index counts/sequence and docs/ROADMAP.md; preserve unrelated task statuses, existing evidence and user worktree changes.
- Keep pinned reference repositories read-only. Do not commit or push unless expressly requested.
