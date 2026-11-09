# byStore tech stack

- Swift 6 strict concurrency; minimum iOS deployment target 15.0.
- Four local Swift packages: Packages/ByStoreDomain, ByStoreWorkflows, ByStoreInfrastructure, ByStoreWidgetShared.
- Current recorded host pin is Xcode 27.2 / Swift 6.4.2; confirm against `docs/roadmap/tasks-314-351.md` and `scripts/tools.py --check --json` because toolchain state may change.
- Project Xcode scheme used for generic app builds: ByStoreLocal, with signing disabled for generic CI-style builds.
- Exact accepted dependencies, tool inputs and configuration are maintained in the roadmap and project manifests, not inferred from the reference repository.
