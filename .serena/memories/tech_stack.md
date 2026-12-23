# byStore tech stack

- Swift 6 strict concurrency; minimum iOS deployment target 15.0.
- Four local Swift packages: Packages/ByStoreDomain, ByStoreWorkflows, ByStoreInfrastructure, ByStoreWidgetShared.
- Use `scripts/tools.py --check --json` to verify the current canonical toolchain and build inputs.
- Project Xcode scheme used for generic app builds: ByStoreLocal, with signing disabled for generic CI-style builds.
- Exact accepted dependencies, tool inputs and configuration are maintained in the roadmap and project manifests, not inferred from the reference repository.
