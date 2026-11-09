# byStore core

- Independent Swift iOS app pursuing SideStore functional parity; references are read-only inputs, never edit their repositories.
- Four package boundaries: ByStoreDomain owns immutable values and ports; ByStoreWorkflows coordinates; ByStoreInfrastructure performs external effects; WidgetShared is a minimal independent wire boundary. Application composes dependencies.
- Preserve the iOS 15 floor and Swift 6 strict concurrency.
- Read task-local accepted contracts and dependency evidence before implementation; status alone does not prove a prerequisite output.
- For build/toolchain details read `mem:tech_stack`; for Domain and test conventions read `mem:conventions`; for validation and roadmap updates read `mem:task_completion` and `mem:suggested_commands`.
- Normative sources: `docs/ARCHITECTURE.md`, `docs/STRUCTURE.md`, `docs/DECISIONS.md`, canonical task records/index/graph under `docs/roadmap/`.
