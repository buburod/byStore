# byStore suggested commands

- Package tests: `swift test --package-path Packages/ByStoreDomain`, and repeat for ByStoreWorkflows, ByStoreInfrastructure, and ByStoreWidgetShared.
- Focused Domain test: use `swift test --package-path Packages/ByStoreDomain --filter <TestCaseName>`.
- Generic app builds: `xcodebuild -project ByStore.xcodeproj -scheme ByStoreLocal -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`; repeat with `generic/platform=iOS Simulator`.
- Compile app-hosted simulator tests with the generic iOS Simulator destination and `build-for-testing CODE_SIGNING_ALLOWED=NO`.
- Roadmap/build-input integrity: `python3 scripts/tools.py --check --json`; whitespace check: `git diff --check`.
- Check simulator availability with `xcrun simctl list runtimes`; an empty list means app-hosted test execution is unavailable, even if build-for-testing compiles.
