# SideStore ecosystem reference

## 1. Metadata and scope

- **Purpose:** dependency and runtime map for the independent byStore design. Detailed execution traces are
  in [SIDESTORE.md](ref/SIDESTORE.md).
- **Audit date:** 2026-11-04, Europe/Lisbon; SideSign, CodeSignKit, Minimuxer, IDevice and
  RemotePairingKit source follow-ups on 2026-11-05.
- **Cross-document consistency review:** Complete on 2026-11-06 across the 14 existing audit documents. Corrections
  update the dependency index, clarify source/runtime boundaries and reconcile affected diagrams and security wording;
  no build, test, network, Apple-service or device validation was performed.
- **Primary source:** [SideStore/SideStore](https://github.com/SideStore/SideStore), branch `develop`, commit
  `cd260851ae99bf1fc946b123db24e89c8cd21dc6`.
- **SideSign submodule:** `752d1ef602aa792a432ffa1e71646dc1ecf7363c`.
- **Minimuxer submodule:** `12be70dc2627307a16bfd2dc7a009080d5bec909`.
- **Scope:** static inspection of the application, local package integration, critical implementation paths, manifests,
  lockfiles, entitlements, persistence, tests and workflows. External primary sources supplement platform and VPN
  findings. No source revisions, Apple authentication, device operations or runtime tests were performed. No application
  build was run. Semantic tooling automatically resolved packages and created native indexing caches; its generated
  repository-local files were removed before final verification (see the validation record in SIDESTORE.md).
- **Verification status:** source-grounded architecture map, with the dependency-specific static audits indexed below
  complete for their stated scopes. Remaining unaudited transitive code, released-binary provenance and runtime/device
  acceptance remain open. Source capability does not establish operational success on a physical device.

**Evidence vocabulary:** **Verified** means inspected code/configuration supports the statement; **Inferred** means a
conclusion drawn from that evidence; **Unverified** requires missing source, service access or execution; **Not found**
means a targeted search found no implementation. These labels concern evidence, not product quality.

Priority labels P0–P3 in individual audits are local adoption or validation priorities, not a shared vulnerability score
or proof of exploitability. Compare each finding's evidence, preconditions, impact and runtime status; do not compare
its
priority number alone across documents.

Source paths in this document are relative to the official SideStore repository unless explicitly prefixed with another
project. [SIDESTORE.md §34](ref/SIDESTORE.md#34-source-reference-index) maps evidence IDs to exact paths and symbols.
AltSideStore was checked for integrity but was not used as evidence of official behavior.

## 2. Ecosystem overview

SideStore brings the signing and device-service client into an iOS application. Its UIKit/SwiftUI interface calls an
asynchronous operation pipeline; SideSign handles Apple authentication, Developer Portal operations, IPA parsing and
signing. Minimuxer connects those workflows to iOS device services through a VPN-enabled device-local network path or an
explicitly configured remote endpoint. A previously established pairing identity supplies trust for the device-service
session. Apple remains responsible for accepting account authentication, authorizing certificates, devices, App IDs,
capabilities and provisioning
profiles. [E02, E06–E18, E24–E30 in SIDESTORE.md](ref/SIDESTORE.md#34-source-reference-index).

A usable **signing identity** contains both a certificate and its matching private key. A portal certificate alone is
insufficient. Provisioning profiles authorize a device, identifier, team, entitlements and certificates; they do not
replace the private key. Normal profile-only refresh and full re-sign/reinstall are distinct paths in this revision.
`PipelineStepDefinition.refresh` contains no signing, IPA creation or AFC upload step; `RefreshAppOperation` installs
renewed profiles through Minimuxer. See [installation](ref/SIDESTORE.md#18-complete-application-installation-flow)
and [refresh](ref/SIDESTORE.md#19-complete-application-refresh-flow).

Initial installation is outside the running application: a bootstrap installer must deliver a signed, provisioned
SideStore app. Pairing setup and VPN setup are additional prerequisites. Normal installation/refresh can then execute
from the iPhone, subject to valid trust, entitlements, Apple service access and execution time. This audit does not
establish the future byServer bootstrap
contract. [SIDESTORE.md §§7,14–19,32](ref/SIDESTORE.md#7-complete-onboarding-flow).

## 3. Dependency inventory and count rules

The **eight direct package dependencies** below are the two local packages and six distinct remote package references in
`AltStore.xcodeproj/project.pbxproj`. These are declaration edges; an import alone is not a separate package
declaration. The **twelve important transitive projects/artifacts** are the distinct additional dependencies reached
through the inspected package manifests/lockfiles. CodeSignKit is direct and also reached through SideSign, so it is
counted once as direct. Unicorn and the OpenSSL XCFramework were additionally verified from remotely read manifests at
the recorded upstream revisions; they are included in the twelve. Artifact release tags identify wrappers/archives, not
independently verified internal source builds.

The inventory additionally covers system frameworks, protocols, internal components and tooling. Those rows are excluded
from the package counts. There are **two separate application alternatives** and **nine external service classes** in
§7; these are architectural roles rather than a count of distinct hosts. AnisetteKit is imported directly by SideStore
source but is supplied through SideSign's package graph, so it remains transitive in the declaration count.

### 3.1 Direct package declarations

| Dependency      | Category                      | Purpose                                                                                          | Used By                                                                         | Source URL                                                                                | Version / Revision                                            | Integration                                                                      | Status                                                                                                              |
|-----------------|-------------------------------|--------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------|---------------------------------------------------------------|----------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------|
| SideSign        | Git submodule / Swift package | Apple authentication/portal, identity/profile models, ZIP helpers and local signing coordinator  | Auth, provisioning, signing, app metadata                                       | [SideStore/SideSign](https://github.com/SideStore/SideSign)                               | `752d1ef602aa792a432ffa1e71646dc1ecf7363c`                    | Local static SwiftPM library, `Dependencies/SideSign`                            | [Detailed source audit complete](ref/SIDESIGN.md); runtime and delegated algorithm assurance remain unverified      |
| Minimuxer       | Git submodule / Swift package | Pairing-aware network/device gateway, service operations, transport and optional WireGuard proxy | Boot, device readiness, install, refresh, backup/JIT                            | [SideStore/minimuxer](https://github.com/SideStore/minimuxer)                             | `12be70dc2627307a16bfd2dc7a009080d5bec909`                    | Local SwiftPM library, `Dependencies/minimuxer`                                  | Complete static audit: [MINIMUXER.md](ref/MINIMUXER.md); runtime/native assurance open                              |
| CodeSignKit     | Swift package                 | Mach-O/certificate inspection and signing primitives                                             | SideBackup/widget link phase; app resource/certificate code through SideSign    | [mahee96/CodeSignKit](https://github.com/mahee96/CodeSignKit)                             | `d0c67710fda9a2646b9e829cb2cf443892728371`, declared `main`   | Xcode product linked by helper/widget; main app also reaches it through SideSign | Complete static source/integration audit; see [CODESIGNKIT.md](ref/CODESIGNKIT.md); runtime assurance open          |
| KeychainAccess  | Swift package                 | Typed access to keychain strings/data with accessibility and synchronization options             | `Keychain`                                                                      | [kishikawakatsumi/KeychainAccess](https://github.com/kishikawakatsumi/KeychainAccess)     | `e0c7eebc5a4465a3c4680764f26b7a61f567cdaf`, declared `master` | SwiftPM                                                                          | Verified                                                                                                            |
| Nuke            | Swift package                 | Image loading/caching for source/app cards and screenshots                                       | `AppDelegate.prepareImageCache`, image views                                    | [kean/Nuke](https://github.com/kean/Nuke)                                                 | `13.2.0`, `30f7a7e72e0607d304fbf69c799474bd5fb6d1ce`          | SwiftPM                                                                          | Verified                                                                                                            |
| MarkdownKit     | Swift package                 | Render source/app Markdown text into attributed UI content                                       | `CollapsingMarkdownView`                                                        | [bmoliveira/MarkdownKit](https://github.com/bmoliveira/MarkdownKit)                       | `1.7.3`, `39ea7a3fc7e65bcafe55152592b834859be574a5`           | SwiftPM                                                                          | Verified                                                                                                            |
| SemanticVersion | Swift package                 | Parse and compare app versions for update eligibility, beta ordering and version display         | `InstalledApp.updateAvailable`, `StoreApp.betaReleases`, `MyAppsViewController` | [SwiftPackageIndex/SemanticVersion](https://github.com/SwiftPackageIndex/SemanticVersion) | `0.4.0`, `ea8eea9d89842a29af1b8e6c7677f1c86e72fa42`           | SwiftPM                                                                          | Verified functional use                                                                                             |
| Starscream      | Swift package                 | WebSocket-capable product retained in project dependencies                                       | Xcode main target declaration                                                   | [daltoniam/Starscream](https://github.com/daltoniam/Starscream)                           | `4.0.8`, `c6bfd1af48efcc9a9ad203665db12375ba6b145a`           | SwiftPM product                                                                  | Verified declaration; no active Swift import found in app/SideSign/Minimuxer source search; runtime need unverified |

Evidence: `AltStore.xcodeproj/project.pbxproj`;
`AltStore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`; imports in `AltStore/`, `SideStore/`,
`Shared/`; package manifests below. A branch constraint is mutable upstream; the recorded lockfile revision is the
analyzed resolution.

### 3.2 Important transitive dependencies

The [SideSign source audit](ref/SIDESIGN.md) connects these contracts to official SideStore usage: account/portal APIs,
identity conversion, app/profile inspection, archive helpers and `AppBundleSigner`. Its five direct dependencies are
CodeSignKit, GSACryptoKit, AnisetteKit, the SideStore libdeflate fork and swift-crypto; swift-asn1 and native
ODA/Unicorn
boundaries are transitive. Important findings include ineffective P12 export passwords in the pinned builder,
first-profile fallback, extension-first entitlement routing, ZIP containment/size limits and advisory ODA checksums.
See [the findings and minimal subset](ref/SIDESIGN.md#25-bystore-architecture-recommendations) before reusing those
paths.
The [CodeSignKit source audit](ref/CODESIGNKIT.md) is now complete at the same pin. It traces the full
Mach-O/CodeDirectory/CMS/resource pipeline and every SideSign/SideStore consumer boundary. Verified limitations include
P12 MAC/key-certificate validation gaps, incomplete special-slot/trust verification, FAT64 verifier/removal layout
mismatches, DER TRUE and active requirements constants, permissive resource-read behavior and nontransactional writes.
Malformed-input/path/concurrency exploitability and Apple/device acceptance remain unverified. Initial reuse requires
an explicit identity/profile policy, confined staging, supported target graph and independent output verification.
The [GSACryptoKit source and integration audit](ref/GSACRYPTOKIT.md) now traces its SRP implementation, crypto wrappers,
SideSign call path, and dependency/backend selection; build, timing, memory, and Apple service validation remain open.
Broader swift-crypto/swift-asn1 internals remain future work.
The [archive source and integration audit](ref/ARCHIVES.md)
now covers the pinned libdeflate, ZIPFoundation, SideSign, Minimuxer, SideStore and AltSideStore archive paths. Static
coverage is complete; path-safety, resource-limit, signing/reconstruction and runtime/device validation remain open.
The [ADI audit](ref/ADI.md) covers the pinned anisette/native source boundaries and ODA archive path; released native
artifacts, their provenance and licenses, and runtime validation remain open. Completing the CodeSignKit audit does
not close those dependencies or
its [validation gates](ref/CODESIGNKIT.md#19-existing-tests-unresolved-questions-and-proposed-validation).

| Dependency                   | Category                               | Purpose                                                                                                               | Used By                                                      | Source URL                                                                                          | Version / Revision                                                                       | Integration                                     | Status                                                                                                                                                                                                                                                                                                                                        |
|------------------------------|----------------------------------------|-----------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------|-----------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------|-------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| AnisetteKit                  | Swift package                          | Anisette provider and request-header configuration, local ADI-related provider integration                            | SideSign; `OnDeviceAnisetteManager`, `AnisetteConfigManager` | [mahee96/AnisetteKit](https://github.com/mahee96/AnisetteKit)                                       | `db8b41022697b6c19be8a5f01a1ce834145a2a26` (`main`)                                      | SideSign package dependency; app imports module | [Static source/integration audit](ref/ANISSETTEKIT.md); shipped native artifact and runtime remain unverified                                                                                                                                                                                                                                 |
| GSACryptoKit                 | Swift package                          | SRP and authentication cryptography used by GrandSlam                                                                 | SideSign Developer Portal authentication                     | [mahee96/GSACryptoKit](https://github.com/mahee96/GSACryptoKit)                                     | `eae2590eaf17fe98ce9c76b3ec2bd42b780eb123` (`main`)                                      | SideSign SwiftPM                                | [Static source/integration audit](ref/GSACRYPTOKIT.md); build, runtime, binary and Apple-auth validation remain open                                                                                                                                                                                                                          |
| libdeflate                   | Native library / Swift package wrapper | Raw DEFLATE and CRC-32 primitives for SideSign's custom ZIP32 reader/writer; no ZIP container management              | SideSign archiver                                            | [SideStore/libdeflate](https://github.com/SideStore/libdeflate)                                     | `da6c7dae03b78dc71af973664575e4209786fbfe` (`master`)                                    | SideSign package product                        | [Static archive audit](ref/ARCHIVES.md); runtime and security validation remain open                                                                                                                                                                                                                                                          |
| swift-crypto                 | Swift package                          | `Crypto` primitives consumed by SideSign                                                                              | Authentication/crypto dependencies                           | [apple/swift-crypto](https://github.com/apple/swift-crypto)                                         | exact `4.3.1`, `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84`                                | SideSign SwiftPM product                        | Verified declaration                                                                                                                                                                                                                                                                                                                          |
| swift-asn1                   | Swift package                          | ASN.1 support in resolved cryptography/signing graph                                                                  | Transitive crypto stack                                      | [apple/swift-asn1](https://github.com/apple/swift-asn1)                                             | `1.6.0`, `9f542610331815e29cc3821d3b6f488db8715517`                                      | CodeSignKit SwiftPM dependency                  | Verified pinned remote manifest and local resolution                                                                                                                                                                                                                                                                                          |
| ZIPFoundation                | Swift package                          | Pre-iOS-17 DDI ZIP extraction and provisioning-profile dump ZIP creation; not the app IPA path                        | Minimuxer                                                    | [weichsel/ZIPFoundation](https://github.com/weichsel/ZIPFoundation)                                 | `0.9.20`, `22787ffb59de99e5dc1fbfe80b19c97a904ad48d`; constraint next major from `0.9.0` | SwiftPM                                         | [Static archive audit](ref/ARCHIVES.md); runtime and security validation remain open                                                                                                                                                                                                                                                          |
| RemotePairingKit             | Swift package                          | Source implementation of Remote Pairing/RSD for the optional libimobiledevice gateway                                 | `LibimobiledeviceGateway`                                    | [mahee96/RemotePairingKit](https://github.com/mahee96/RemotePairingKit)                             | `e3f70d16c0c551540a533a39d540e78e5b0a60a8` (`main`)                                      | `DeviceGateway` nested package                  | Static integration is documented in [REMOTEPAIRINGKIT.md §20](ref/REMOTEPAIRINGKIT.md#20-exact-minimuxer-integration) and [MINIMUXER.md §9](ref/MINIMUXER.md#9-gateway-implementations-and-compatibility-matrix): ordinary RP hits the façade UDID startup gate; later RP calls hit the private cached-UDID guard; runtime remains unverified |
| EMProxy                      | Native binary XCFramework              | Optional in-app WireGuard UDP endpoint and IPv4 address reflector; not a VPN provider or TCP/service proxy            | Minimuxer, EMProxyWrapper                                    | [SideStore/em_proxy](https://github.com/SideStore/em_proxy)                                         | artifact v0.9.3                                                                          | SwiftPM binary target                           | [Static source/integration/security audit](ref/EMPROXY.md); runtime behavior and release-artifact correspondence remain unverified                                                                                                                                                                                                            |
| idevice / IDevice            | Native binary XCFramework / Rust FFI   | Device-service implementation for `IdeviceGateway`, including Lockdown and Remote Pairing APIs                        | Minimuxer device gateway                                     | [SideStore/idevice](https://github.com/SideStore/idevice)                                           | artifact `v0.1.68-ss-3e55c84`                                                            | SwiftPM binary target `IDevice`                 | [Complete static architecture/API/protocol/FFI audit](ref/IDEVICE.md); binary correspondence and device acceptance open                                                                                                                                                                                                                       |
| libimobiledevice XCFramework | Native binary artifact                 | Alternate C device-service backend; source includes an RPK/RSD path blocked by the façade UDID and cached-UDID guards | `LibimobiledeviceGateway`                                    | [SideStore/libimobiledevice-xcframework](https://github.com/SideStore/libimobiledevice-xcframework) | artifact `1.4.0-ss-0f88f7b`                                                              | SwiftPM binary target                           | [LIBIMOBILEDEVICE.md](ref/LIBIMOBILEDEVICE.md) and [MINIMUXER.md §9](ref/MINIMUXER.md#9-gateway-implementations-and-compatibility-matrix); artifact provenance, build/runtime and device acceptance remain open                                                                                                                               |
| Unicorn                      | Native emulator XCFramework            | Executes supplied ADI-related provider code through AnisetteKit's native layer                                        | AnisetteKit `anisette_core`                                  | [mahee96/unicorn](https://github.com/mahee96/unicorn)                                               | artifact `2.1.4-xcf-a53ddc9`                                                             | Conditional Darwin binary target                | Pinned source/API and wrapper integration inspected in [ADI.md](ref/ADI.md); full engine internals, release-artifact provenance and runtime remain unverified                                                                                                                                                                                 |
| OpenSSL XCFramework          | Native crypto artifact                 | TLS/crypto for RemotePairingKit; separately declared only for tests in CodeSignKit/GSACryptoKit                       | RPPairing runtime; crypto package tests                      | [krzyzanowskim/OpenSSL](https://github.com/krzyzanowskim/OpenSSL)                                   | wrapper artifact `3.6.2000`                                                              | SwiftPM binary target                           | Verified pinned remote manifests; bundled build provenance/license unverified                                                                                                                                                                                                                                                                 |

Manifest authority: `Dependencies/SideSign/Package.swift`; `Dependencies/minimuxer/Package.swift`;
`Dependencies/minimuxer/Common/Package.swift`; `Dependencies/minimuxer/DeviceGateway/Package.swift`. Exact pins are
recorded in each package's `Package.resolved` and the Xcode lockfile. No explicit package-resolution command was
invoked; automatic semantic indexing resolution occurred
during this audit.

Binary SHA-256 checksums declared by SwiftPM:

- EMProxy: `3998789c38d09b55e488d46e31897affc7bbcb9c244d7a9d5b2d5cf6afd916c3`.
- IDevice: `445702d53942597deb4cdec2c4122d16a3f4ac124ce26cd75b68dab3dad92416`.
- libimobiledevice: `7ccbdd56b074807461fc43d2e32ba92f20df2501a6c14cf9f64a917e7f3fe6e7`.

Additional pinned remote manifest checksums: Unicorn `52e4ac9e2d704c4941adc2c381df8706aabf673dc843611a90b33ad349d562db`;
OpenSSL `37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e`.

These identify expected archive bytes; they do not establish license completeness, reproducibility or correctness of
bundled binaries.

### 3.3 Platform, internal and operational components

| Dependency                                               | Category                                  | Purpose                                                                                                                            | Used By                           | Source URL                                                                                                                     | Version / Revision                                                 | Integration                                                              | Status                                                                                                                                                                                   |
|----------------------------------------------------------|-------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------|--------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------|--------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| UIKit / SwiftUI / Combine                                | System frameworks                         | Application lifecycle, storyboard controllers, settings/onboarding views and observable state                                      | Main app                          | [Apple documentation](https://developer.apple.com/documentation/)                                                              | Deployment target iOS 15; SDK chosen by build                      | System API                                                               | Verified imports/project                                                                                                                                                                 |
| Core Data                                                | System framework                          | Sources, app/version records, accounts/teams, refresh/error history and migrations                                                 | `DatabaseManager`, managed models | [Core Data](https://developer.apple.com/documentation/coredata)                                                                | OS API                                                             | PersistentContainer in App Group                                         | Verified                                                                                                                                                                                 |
| Security / Keychain                                      | System service                            | Credentials, token, ADI and signing identity persistence                                                                           | `Keychain` via KeychainAccess     | [Security](https://developer.apple.com/documentation/security)                                                                 | OS API                                                             | Keychain service scoped by bundle identity                               | Verified                                                                                                                                                                                 |
| Foundation URLSession / Network / Darwin sockets         | System APIs                               | HTTP traffic, Bonjour/interface state, TCP probes and local device transport                                                       | Source/IPA clients, Minimuxer     | [Network](https://developer.apple.com/documentation/network)                                                                   | OS API                                                             | HTTP, NWPath/NWConnection and socket calls                               | Verified                                                                                                                                                                                 |
| App Groups                                               | Entitlement / shared container            | Database and widget snapshots; backup/self-reinstall coordination                                                                  | App, widget, SideBackup           | [Configuring app groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)                               | Profile/team-dependent                                             | Matching signed entitlements and identifiers                             | Verified requirement                                                                                                                                                                     |
| WidgetKit / AppIntents / Intents                         | System frameworks                         | Installed-app status widgets and refresh shortcuts                                                                                 | AltWidget, refresh intents        | [WidgetKit](https://developer.apple.com/documentation/widgetkit)                                                               | Availability guarded in source                                     | App extension / system intents                                           | Verified                                                                                                                                                                                 |
| AVFoundation / CoreLocation / UserNotifications          | System frameworks                         | Optional audio/location runtime support; progress/expiration/background notifications                                              | Background services, AppDelegate  | [Background strategies](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app) | OS scheduling dependent                                            | System APIs / Info.plist background modes                                | Verified implementation; delivery timing unverified                                                                                                                                      |
| Lockdown, usbmux, AFC, Installation Proxy, misagent, RSD | Protocols / device services               | Paired service sessions; upload/install; profile injection                                                                         | Minimuxer gateways                | Gateway source in pinned Minimuxer                                                                                             | Private/implementation-dependent protocols                         | Binary FFI plus Swift service framing                                    | Verified calls; protocol stability unverified                                                                                                                                            |
| ADI / `adi.pb`                                           | Authentication state / provider component | Reusable Anisette-provider state, distinct from Apple account, team and device-pairing identities; not a standalone app dependency | Anisette managers                 | AnisetteKit and SideSign provider paths above                                                                                  | Provider and external library versions unresolved                  | Keychain blob + provider-specific files                                  | [ANISSETTEKIT.md](ref/ANISSETTEKIT.md) and [ADI.md](ref/ADI.md) static source/integration audits complete; supplied ADI libraries, release provenance, licensing and runtime remain open |
| AltStore heritage / `AltStore/Core`                      | Internal inherited code                   | UI, Core Data models, source format, migrations and naming compatibility                                                           | Main app                          | [altstoreio/AltStore](https://github.com/altstoreio/AltStore)                                                                  | Local history at SideStore SHA; exact upstream revision unverified | Compiled source, not a current independent `AltStoreCore` package target | [ALTSTORE.md](ref/ALTSTORE.md) verifies local ancestry and project targets; exact upstream attribution remains unverified                                                                |
| SideBackup                                               | Internal application target               | Temporarily signed helper for backup/restore/deactivate flows                                                                      | Backup pipeline operations        | SideStore repository                                                                                                           | Same commit                                                        | Bundled helper IPA built from target                                     | Verified target/pipeline                                                                                                                                                                 |
| Xcode / Swift / SDK                                      | Build dependencies                        | Compile application, helper and widget                                                                                             | Xcode project                     | [Xcode](https://developer.apple.com/xcode/)                                                                                    | Swift 6 / target-specific Swift 5 settings; iOS 15 deployment      | Build-time                                                               | Verified settings; build not run                                                                                                                                                         |
| make / Python 3 / ldid / xcbeautify / GitHub Actions     | Build/release tooling                     | Archive orchestration, helper packaging, ad-hoc signature preparation, CI artifacts                                                | Makefile, scripts/ci, workflows   | Declared in repository build files                                                                                             | Action versions in workflow files; tools not uniformly pinned      | Build-time                                                               | Verified declarations; historical Fastlane references also remain                                                                                                                        |

No `Cargo.toml` or `Cargo.lock` was found in the app or its pinned submodule trees. Current Minimuxer orchestration is
Swift. The native reference checkouts listed below include the Rust sources and lockfiles behind the IDevice and EMProxy
artifact boundaries. `AltSign`/`ALT*` spellings remain in code as compatibility naming around the current SideSign
integration; they are not sufficient evidence of an additional AltSign binary dependency.

### 3.4 Reference source checkouts

The existing repositories were preserved in place. Their submodules include the pinned SideSign and Minimuxer checkouts;
the same submodule commits also occur in the pre-existing AltSideStore comparison checkout. No additional copies of
SideSign or Minimuxer were created. Those pre-existing copies remain at
`ref/AltSideStore/Dependencies/SideSign` and `ref/AltSideStore/Dependencies/minimuxer` as well.

| Existing repository | Local path                             | Origin                                                          | Current revision                                       | State                             |
|---------------------|----------------------------------------|-----------------------------------------------------------------|--------------------------------------------------------|-----------------------------------|
| SideStore           | `ref/SideStore`                        | [SideStore/SideStore](https://github.com/SideStore/SideStore)   | `develop` — `cd260851ae99bf1fc946b123db24e89c8cd21dc6` | Clean; audited primary source     |
| AltSideStore        | `ref/AltSideStore`                     | [buburod/AltSideStore](https://github.com/buburod/AltSideStore) | `dev` — `b71105e804ee3184ed840be27d7664a327cb989e`     | Clean; retained comparison source |
| SideSign            | `ref/SideStore/Dependencies/SideSign`  | [SideStore/SideSign](https://github.com/SideStore/SideSign)     | `752d1ef602aa792a432ffa1e71646dc1ecf7363c`             | Clean; SideStore submodule        |
| Minimuxer           | `ref/SideStore/Dependencies/minimuxer` | [SideStore/minimuxer](https://github.com/SideStore/minimuxer)   | `12be70dc2627307a16bfd2dc7a009080d5bec909`             | Clean; SideStore submodule        |

The following 16 additional repositories were checked out with full history at the exact locked commit or artifact tag
and left clean. The source packages are under `ref/sources/`; LocalDevVPN is under `ref/external-apps/`. The commit
column is the resolved `HEAD`; branch names and artifact versions are shown separately where applicable.

| Repository                   | Local path                                 | Official source / pin                                                                                                                                                | Relationship and relevant source                                                                                                                           |
|------------------------------|--------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------|
| CodeSignKit                  | `ref/sources/CodeSignKit`                  | [mahee96/CodeSignKit](https://github.com/mahee96/CodeSignKit) — `main`, `d0c67710fda9a2646b9e829cb2cf443892728371`                                                   | SideSign signing and Mach-O support; SwiftPM source                                                                                                        |
| GSACryptoKit                 | `ref/sources/GSACryptoKit`                 | [mahee96/GSACryptoKit](https://github.com/mahee96/GSACryptoKit) — `main`, `eae2590eaf17fe98ce9c76b3ec2bd42b780eb123`                                                 | SideSign GrandSlam/SRP cryptography; SwiftPM source                                                                                                        |
| AnisetteKit                  | `ref/sources/AnisetteKit`                  | [mahee96/AnisetteKit](https://github.com/mahee96/AnisetteKit) — `main`, `db8b41022697b6c19be8a5f01a1ce834145a2a26`                                                   | SideSign anisette providers and ODA integration; its separately distributed native archive is not established by this checkout                             |
| libdeflate                   | `ref/sources/libdeflate`                   | [SideStore/libdeflate](https://github.com/SideStore/libdeflate) — `master`, `da6c7dae03b78dc71af973664575e4209786fbfe`                                               | SideSign ZIP compression; retained SideStore fork, not substituted with upstream                                                                           |
| swift-crypto                 | `ref/sources/swift-crypto`                 | [apple/swift-crypto](https://github.com/apple/swift-crypto) — `4.3.1`, `bb4ba815dab96d4edc1e0b86d7b9acf9ff973a84`                                                    | SideSign/GSACryptoKit cryptographic primitives                                                                                                             |
| swift-asn1                   | `ref/sources/swift-asn1`                   | [apple/swift-asn1](https://github.com/apple/swift-asn1) — `1.6.0`, `9f542610331815e29cc3821d3b6f488db8715517`                                                        | CodeSignKit/crypto ASN.1 support                                                                                                                           |
| KeychainAccess               | `ref/sources/KeychainAccess`               | [kishikawakatsumi/KeychainAccess](https://github.com/kishikawakatsumi/KeychainAccess) — `master`, `e0c7eebc5a4465a3c4680764f26b7a61f567cdaf`                         | SideStore Keychain wrapper used for credential and identity persistence                                                                                    |
| SemanticVersion              | `ref/sources/SemanticVersion`              | [SwiftPackageIndex/SemanticVersion](https://github.com/SwiftPackageIndex/SemanticVersion) — `0.4.0`, `ea8eea9d89842a29af1b8e6c7677f1c86e72fa42`                      | Parses and compares installed/catalog versions used to decide update eligibility and beta ordering                                                         |
| ZIPFoundation                | `ref/sources/ZIPFoundation`                | [weichsel/ZIPFoundation](https://github.com/weichsel/ZIPFoundation) — `0.9.20`, `22787ffb59de99e5dc1fbfe80b19c97a904ad48d`                                           | Minimuxer archive support                                                                                                                                  |
| RemotePairingKit             | `ref/sources/RemotePairingKit`             | [mahee96/RemotePairingKit](https://github.com/mahee96/RemotePairingKit) — `main`, `e3f70d16c0c551540a533a39d540e78e5b0a60a8`                                         | Minimuxer libimobiledevice Remote Pairing/RSD adapter; its OpenSSL package is listed below                                                                 |
| idevice                      | `ref/sources/idevice`                      | [SideStore/idevice](https://github.com/SideStore/idevice) — `v0.1.68-ss-3e55c84`, `3e55c8486b2057e40c1f74aaaa1155c82341cf76`                                         | Rust source corresponding to Minimuxer's IDevice XCFramework version; Cargo lockfiles retained                                                             |
| libimobiledevice-xcframework | `ref/sources/libimobiledevice-xcframework` | [SideStore/libimobiledevice-xcframework](https://github.com/SideStore/libimobiledevice-xcframework) — `1.4.0-ss-0f88f7b`, `0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a` | SideStore's alternate C gateway source and build tree; pinned Git submodules initialized, while the separately released SwiftPM archive was not downloaded |
| em_proxy                     | ref/sources/em_proxy                       | [SideStore/em_proxy](https://github.com/SideStore/em_proxy) — v0.9.3, 6e117e140ca7cff4ff106bdefa18147552a0e592                                                       | Rust source for Minimuxer's optional WireGuard UDP endpoint and IPv4 address-reflection path; source audit complete, release archive not downloaded        |
| unicorn                      | `ref/sources/unicorn`                      | [mahee96/unicorn](https://github.com/mahee96/unicorn) — `2.1.4-xcf-a53ddc9`, `a53ddc9ac6d65b24936d4a37917333fcd816cfd0`                                              | Native emulator source used by AnisetteKit's binary target; the separately declared archive remains outside this checkout                                  |
| OpenSSL                      | `ref/sources/OpenSSL`                      | [krzyzanowskim/OpenSSL](https://github.com/krzyzanowskim/OpenSSL) — `3.6.2000`, `fdc9231384f37f053dffe058fd6dfc6c5072dae5`                                           | SwiftPM binary package used by RemotePairingKit; the pinned repository contains prebuilt frameworks, whose provenance was not audited                      |
| LocalDevVPN                  | `ref/external-apps/LocalDevVPN`            | [jkcoxson/LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) — audited upstream HEAD `af3fd697803ada4ac2b8d518358f5ab0a534844c`                                   | Separate external VPN app opened by SideStore; retrieved for compatibility research, not embedded or treated as a SideStore package dependency             |

#### Nested Git submodules

The three native source checkouts with submodules have all required gitlinks initialized at their recorded commits:

| Parent checkout                            | Submodule path                       | Origin                                                                                        | Commit                                     | Relevance                                     |
|--------------------------------------------|--------------------------------------|-----------------------------------------------------------------------------------------------|--------------------------------------------|-----------------------------------------------|
| `ref/sources/idevice`                      | `cpp/plist_ffi`                      | [jkcoxson/plist_ffi](https://github.com/jkcoxson/plist_ffi)                                   | `66e6e6362b58bc361725c3e1b0a34af498aa2b3a` | Property-list FFI used by the Rust/C++ source |
| `ref/sources/libimobiledevice-xcframework` | `Dependencies/libimobiledevice-glue` | [libimobiledevice-glue](https://github.com/libimobiledevice/libimobiledevice-glue)            | `da770a7687f35fbb981db4d7b47b1b032cd5c2c7` | Native support library                        |
| `ref/sources/libimobiledevice-xcframework` | `Dependencies/libplist`              | [libplist](https://github.com/libimobiledevice/libplist)                                      | `32428abacb909988e8e960a8845a6430b17b6a60` | Native property-list library                  |
| `ref/sources/libimobiledevice-xcframework` | `Dependencies/libusbmuxd`            | [libusbmuxd](https://github.com/libimobiledevice/libusbmuxd)                                  | `93eb168bf6b07472d17781328c21df0c60300524` | Native usbmux transport library               |
| `ref/sources/unicorn`                      | `docs/Unicorn_Engine_Documentation`  | [kabeor/Unicorn-Engine-Documentation](https://github.com/kabeor/Unicorn-Engine-Documentation) | `db5434ad4e40c6657766aa6a54eafd92af38192e` | Documentation only; not a runtime dependency  |

`idevice/.gitmodules` also names `ffi/libplist`, but that path is not a gitlink at the pinned commit; the checkout
contains
the corresponding FFI header, and no uninitialized required submodule is reported. Cargo and SwiftPM lockfiles remain in
their source checkouts; individual package-registry crates were not cloned as separate Git repositories.

#### Deliberately not cloned

The pinned direct packages Nuke (`13.2.0`) and MarkdownKit (`1.7.3`) serve image loading and rendered Markdown UI;
their exact resolutions remain in SideStore's `Package.resolved`, and their sources were not needed for this functional
reference. SemanticVersion (`0.4.0`) is included above because its parsing/comparison affects update eligibility and
beta
ordering. Starscream (`4.0.8`) remains a declared product with no active import found in the audited app/submodule
source; its runtime need is unverified. Apple frameworks/services are platform dependencies, not cloneable source
repositories. Binary XCFrameworks declared for IDevice, libimobiledevice, EMProxy and Unicorn were not separately
fetched; their exact release URLs/checksums remain in the package manifests. The OpenSSL checkout is the exception: its
repository tag includes the pinned framework files.

## 4. Direct dependency graph

Only package/product declarations verified in `project.pbxproj` are shown.

```mermaid
flowchart LR
    App[SideStore Xcode package declarations] --> SS[SideSign local package]
    App --> MM[Minimuxer local package]
    App --> CS[CodeSignKit]
    App --> KC[KeychainAccess]
    App --> NK[Nuke]
    App --> MD[MarkdownKit]
    App --> SV[SemanticVersion]
    App --> ST[Starscream declared product]
```

## 5. Important transitive graph

```mermaid
flowchart TD
    SS[SideSign] --> CS[CodeSignKit]
    SS --> GSA[GSACryptoKit]
    SS --> ANI[AnisetteKit]
    SS --> CR[swift-crypto]
    SS --> LD[libdeflate]
    CS --> ASN[swift-asn1]
    CS --> CR
    GSA --> CR
    ANI --> Native[anisette_core]
    Native --> Unicorn[Unicorn binary]
    MM[Minimuxer] --> Common[MinimuxerCommon local package]
    MM --> DG[DeviceGateway local package]
    MM --> ZIP[ZIPFoundation]
    MM --> EMP[EMProxy binary]
    DG --> ID[IDevice binary]
    DG --> LIM[libimobiledevice binary]
    DG --> RP[RemotePairingKit]
    RP --> RPP[RPPairing product]
    RP --> SSL[OpenSSL binary 3.6.2000]
```

The incoming `swift-asn1` edge and Unicorn/OpenSSL binary declarations were verified by reading the exact pinned remote
package manifests. CodeSignKit and GSACryptoKit also declare OpenSSL for tests; their runtime Swift targets depend on
Swift Crypto, not that test-only OpenSSL edge. The internal Cargo/native graphs and build provenance of binaries remain
future audit work.

## 6. Runtime architecture

```mermaid
flowchart TB
    subgraph App[Inside SideStore iOS application]
        UI[UIKit and SwiftUI interface] --> Pipe[AppManager and pipeline]
        Pipe --> Auth[AuthManager and DeveloperPortalProxy]
        Auth --> Sign[SideSign and crypto packages]
        Pipe --> MM[Minimuxer and gateway adapters]
        Pipe --> DB[Core Data and file caches]
        Auth --> KC[Keychain]
    end
    subgraph Bundled[Bundled companion targets]
        Widget[AltWidgetExtension]
        Backup[SideBackup helper application]
    end
    DB --> Shared[App Group container]
    Shared --> Widget
    Pipe --> Backup
    Sign --> Apple[Apple authentication and developer servers]
    Sign --> Ani[Anisette provider infrastructure]
    UI --> VPN[Separate LocalDevVPN application]
    VPN --> Route[iOS VPN interface and routing]
    MM --> Route
    Route --> Services[Paired iOS device services]
    MM --> Remote[Optional configured remote device endpoint]
```

The widget is an extension; SideBackup is an application/helper, not a VPN provider. LocalDevVPN is separately
installed. Optional EMProxy runs inside the SideStore/Minimuxer process for WireGuard compatibility; it does not itself
grant VPN entitlements. [SIDESTORE.md §§3,15–17](ref/SIDESTORE.md#15-minimuxer-integration).

The completed [Minimuxer source audit](ref/MINIMUXER.md) separates record parsing/loading, route observation,
TCP reachability, authenticated device identity and per-service readiness. IDevice uses direct TCP or a native RP/RSD
tunnel; libimobiledevice uses fake usbmux metadata and has different service/transfer contracts. Normal refresh injects
profiles through misagent without re-signing or transferring an IPA. byStore keeps LocalDevVPN external.
The [LocalDevVPN source audit](ref/LOCALDEVVPN.md) traces its IPv4 packet reflection and separates tunnel status,
endpoint reachability, device identity and service readiness; iOS and physical-device gates remain open.

Material adoption gates include lib's cached-UDID fallback and blocked ordinary RP bootstrap, service-name/status
differences, concurrent mutable native handles and cancellation limits, FFI error-path ownership, unauthenticated
pairing-record replies from a proxy without explicit loopback binding, and permissive native TLS verification branches.
These are [classified static findings](ref/MINIMUXER.md#17-security-analysis), not demonstrated exploits or device
acceptance. Native binary features/provenance, actual listener exposure, peer trust and OS/VPN compatibility remain
unverified. The [BrokenPipe trace](ref/MINIMUXER.md#19-brokenpipe-diagnostic-investigation) identifies the IDevice
Lockdown session error boundary; it does not establish a runtime root cause.

The completed [IDevice source audit](ref/IDEVICE.md) expands this into 133 Rust module
catalogs, 556 explicit C ABI definitions and an exact map of 92 Minimuxer native symbols
plus eight plist calls. It confirms ordinary source-build Rustls/AWS-LC selection with
permissive Lockdown certificate/signature checks, omitted RP peer-identity checks,
manual TLS-PSK accepting a Finished mismatch, nonuniform provider failure ownership,
and optional legacy-debug consumed-handle defects. These are source findings, not
demonstrated exploits. [Native triage](ref/IDEVICE.md#20-security-findings-evidence-and-severity)
and [BrokenPipe analysis](ref/IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree)
retain phase/errno and unknown-outcome distinctions. The released XCFramework is
unavailable locally; actual features/exports, iOS12 versus recipe iOS17 floors,
allocator behavior and physical-device compatibility remain acceptance gates.

## 7. External applications and services

### Separate applications

| Application                                            | Role                                                                               | Mandatory?                                                            | Replaceable?                                          | Evidence                                                               |
|--------------------------------------------------------|------------------------------------------------------------------------------------|-----------------------------------------------------------------------|-------------------------------------------------------|------------------------------------------------------------------------|
| [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) | Creates local VPN routing; SideStore opens `localdevvpn://enable?scheme=sidestore` | Required for the documented default local path, or equivalent routing | Yes, only if transport/protocol requirements are met  | `OnboardingView.swift :: LocalDevVPNStep`; Minimuxer readiness checks  |
| WireGuard-compatible client                            | Alternate external VPN path with optional in-app EMProxy                           | Optional compatibility path                                           | Yes; not equivalent to every Lockdown/iOS combination | `enableEMPforWireguard`, `EMProxyWrapper.swift`; Minimuxer test source |

The AltSideStore comparison pin copies the `scheme=sidestore` callback but registers `bystore` in its application
plist. LocalDevVPN opens the supplied callback scheme after a one-second delay; that callback does not prove the tunnel
is active. This is a confirmed source-level integration mismatch, not a runtime observation. New byStore code should
request its own registered callback scheme and recheck route, authenticated device identity and service readiness after
returning. See [ALTSTORE.md §18](ref/ALTSTORE.md#18-sidestore-versus-altsidestore) and
[LOCALDEVVPN.md §12](ref/LOCALDEVVPN.md#12-altsidestore-comparison).

**byStore network decision:** keep VPN routing in a separately installed external VPN app, using LocalDevVPN for the
documented SideStore-compatible path. No embedded Network Extension target/provider is planned for byStore. SideStore's
WireGuard and embedded-provider feasibility notes remain reference evidence, not byStore implementation scope.

### External service classes (nine)

| Service name                                   | Provider                                               | Purpose                                                     | Protocol / integration                                                        | Authentication                                               | Mandatory?                                               | Replaceable?                                           | Source evidence                                                |
|------------------------------------------------|--------------------------------------------------------|-------------------------------------------------------------|-------------------------------------------------------------------------------|--------------------------------------------------------------|----------------------------------------------------------|--------------------------------------------------------|----------------------------------------------------------------|
| GrandSlam / account verification               | Apple                                                  | Apple Account SRP authentication, 2FA and Xcode app token   | HTTPS plist/JSON; `gsa.apple.com`, `idmsa.apple.com`                          | Credentials, anisette and verification callback              | For Apple Account signing                                | No equivalent third-party authority                    | SideSign `Authentication.swift`, `Constants.swift`             |
| Developer services / portal                    | Apple                                                  | Teams, devices, certificates, App IDs, App Groups, profiles | HTTPS actions at `developerservices2.apple.com/services/QH65B2/`; v1 variants | Session token/DSID/anisette/team                             | For new Apple-issued authorization                       | No                                                     | `DeveloperPortalProxy.swift`; SideSign `DeveloperPortal/*`     |
| Certificate issuer / revocation infrastructure | Apple                                                  | WWDR certificate retrieval and OCSP checks                  | Certificate-derived OCSP URL; Apple HTTP fallbacks                            | No user login at this HTTP layer                             | Depends on certificate validation route                  | Cache/fallback implementation only                     | `OCSPValidator.swift`                                          |
| Anisette server registry                       | SideStore-configured endpoint                          | Discover remote providers and update active server list     | HTTPS JSON, default `servers.sidestore.io/servers.json`                       | No account credential parameter at this boundary             | Remote provider discovery; configurable                  | Yes                                                    | `AnisetteServersManager.swift`, `AppConstants.swift`           |
| Remote anisette provider                       | Selected third-party operator                          | Produce anisette data / provision provider-side ADI flow    | SideSign provider/client API; default `ani.sidestore.io`                      | Device identifier and optional ADI blob/header configuration | If remote mode selected                                  | Yes, by configured server or on-device mode            | `AnisetteProvider.swift`, SideSign `AnisetteDataManager.swift` |
| On-device anisette metadata / libraries        | Configured metadata host, fallback `zzz.haus/oda.json` | Supply ODA metadata and downloadable provider libraries     | HTTPS metadata/archive fetch and cache                                        | Provider-dependent; local ADI state                          | On-device mode initialization if uncached                | Configurable, subject to compatible metadata/libraries | `OnDeviceAnisetteManager.swift`; SideSign ODA methods          |
| Source catalogs                                | Source operators                                       | App/version/permission/news metadata                        | URLSession JSON; defaults at `sidestore.io`                                   | Source-dependent; no universal account mechanism             | For catalog browsing; local IPA import is an alternative | Yes                                                    | `FetchSourceOperation.swift`, Core Data source models          |
| IPA/dependency artifact origins                | App/source operators                                   | IPA bytes and optional bundled dependency payloads          | URLSession download; URLs from source/app metadata                            | Host-dependent                                               | For uncached remote acquisition                          | Yes, local/cache input paths exist                     | `DownloadAppOperation.swift`                                   |
| SideJITServer                                  | User-configured service                                | Optional iOS 17+ JIT functionality                          | Bonjour/configured HTTP endpoint                                              | Implementation-specific                                      | No for baseline install/refresh                          | Optional feature can be omitted                        | `SideJITManager.swift`, `AppBootManager.swift`                 |

The installed VPN's local packet path is distinct from Internet service reachability. An offline-capable tunnel does not
make certificate/provisioning renewal offline. Patreon/pledge-related model flags and legacy deep-link names remain; an
active Patreon account-service client was not established as a core dependency in the inspected workflows.

## 8. Apple platform dependencies and feasibility

The app's free entitlement file declares App Groups, and the widget/helper use coordinated groups. No Network Extension
or Personal VPN entitlement appears in the inspected SideStore target entitlements. The application does not expose a
packet-tunnel-provider target. Profile-only refresh still uses authenticated paired device-service access; iOS has not
granted the application a general public install API merely because it is locally signed.

Apple documents Network Extension entitlement values and capability-based provisioning. Its current iOS capability table
marks Network Extensions and Personal VPN for paid ADP/ADEP columns but leaves the free Apple Developer column blank.
**Standard Personal Team provisioning of an integrated VPN was not established and is blocked by this published
capability matrix.** An embedded packet tunnel would need a separately signed extension and authorized entitlements. App
Store review is a separate question from entitlement
issuance. [Apple capabilities](https://developer.apple.com/help/account/reference/supported-capabilities-ios), [Network Extensions entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension).

LocalDevVPN is now checked out at `ref/external-apps/LocalDevVPN` at the audited commit
`af3fd697803ada4ac2b8d518358f5ab0a534844c`. Its main app declares both VPN entitlement families; `TunnelProv` declares
`packet-tunnel-provider`; `PacketTunnelProvider` subclasses `NEPacketTunnelProvider`. This proves a separate entitled
implementation exists, not that byStore can obtain those entitlements with a free team. Detailed feasibility and
validation
matrix: [SIDESTORE.md §17](ref/SIDESTORE.md#17-vpn-and-localdevvpn).

Background mode declarations, a UIKit background assertion, audio playback or location updates do not establish
guaranteed execution or scheduling. Apple retains control over task runtime.
See [background strategy guidance](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app)
and [SIDESTORE.md §20](ref/SIDESTORE.md#20-background-execution).

## 9. Licensing overview

This is source inventory and integration guidance, not a legal opinion. Independence of the repository does not remove
obligations on reused or redistributed code.

| Project / artifact                                       | License identifier                                                                                                                                  | Source inspected                                                                                                                                                  | Integration implications to investigate                                                                                                   | Status                                                                                 |
|----------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------|
| SideStore                                                | AGPL-3.0 text; exact only/or-later grant requires notice review                                                                                     | Root `LICENSE`, source authorship headers                                                                                                                         | Preserve notices; assess derivative/source distribution obligations before reuse                                                          | Verified license text; legal application unverified                                    |
| Minimuxer                                                | AGPL-3.0 text; only/or-later qualification unresolved                                                                                               | `Dependencies/minimuxer/LICENSE`                                                                                                                                  | A library adapter does not itself resolve copyleft questions                                                                              | Verified text                                                                          |
| SideSign                                                 | README declares GPL-3.0; standalone LICENSE not found                                                                                               | `Dependencies/SideSign/README.md` License section and file inventory                                                                                              | Verify complete grant, only/or-later qualification and dependency notices before distribution                                             | Verified README declaration; full license packaging unresolved                         |
| LocalDevVPN                                              | Custom **StosVPN License**, no SPDX identifier asserted                                                                                             | [Pinned LICENSE](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LICENSE)                                                   | Contains attribution and derivation disclosure requirements plus restrictions on same/similar branding copies; do not call this plain MIT | Verified text; compatibility/legal interpretation requires review                      |
| IDevice, libimobiledevice XCFrameworks / OpenSSL         | Not verified from artifact contents                                                                                                                 | Binary target URLs/checksums and gateway imports only                                                                                                             | Obtain complete source provenance, licenses, notices and static-link obligations                                                          | Unverified                                                                             |
| EMProxy                                                  | AGPL-3.0 source license text verified; artifact contents/license set not inspected                                                                  | Pinned em_proxy LICENSE and Cargo.lock; XCFramework archive not fetched                                                                                           | Preserve source notice/license; audit dependency notices and static-link obligations before distribution                                  | Source license verified; artifact composition and legal application unverified         |
| CodeSignKit, GSACryptoKit, AnisetteKit, RemotePairingKit | AGPL-3.0 license text; only/or-later grant qualification unresolved                                                                                 | `LICENSE` read remotely at each exact revision in §3                                                                                                              | Preserve grants/notices and assess integration obligations; an adapter does not resolve licensing                                         | Verified pinned license text; legal application unverified                             |
| SemanticVersion                                          | License grant/notices not inspected at resolved source version                                                                                      | Pinned repository checkout and SideStore lockfile in §3                                                                                                           | Record its actual grant and notices before redistribution                                                                                 | Unverified license inventory                                                           |
| libdeflate, ZIPFoundation                                | MIT license text inspected in pinned source checkouts                                                                                               | [ARCHIVES.md](ref/ARCHIVES.md#19-licensing-and-source-provenance); libdeflate COPYING and ZIPFoundation LICENSE                                                   | Preserve license text and copyright notices; binary composition and legal application remain separate questions                           | MIT text verified; runtime/binary provenance and legal application unverified          |
| Nuke, MarkdownKit                                        | License grant/notices not inspected at resolved source versions                                                                                     | Package manifests/lockfiles and artifact declarations                                                                                                             | Inspect the resolved source and notices before redistribution                                                                             | Unverified license inventory                                                           |
| Unicorn source / XCFramework                             | Pinned source `COPYING` states GNU GPL version 2; the declared XCFramework's contents and license set were not inspected                            | [ADI.md](ref/ADI.md#25-licensing-and-redistribution); source checkout `ref/sources/unicorn/COPYING`; manifest artifact declaration                                | Preserve inspected source notices; independently establish the exact artifact's source, composition and license set                       | Source license text verified; artifact provenance and redistribution rights unverified |
| swift-crypto, swift-asn1                                 | Apache-2.0 root texts; crypto NOTICE identifies additional components                                                                               | Pinned local LICENSE.txt/NOTICE.txt and used source headers read in [CodeSignKit audit](ref/CODESIGNKIT.md#17-exact-dependencies-native-boundaries-and-licensing) | Preserve project and bundled notices; full native/component inventory remains open                                                        | Root license evidence verified; complete redistribution inventory unverified           |
| AltStore-derived source                                  | AGPL-3.0 root text in pinned app checkouts; older headers credit Riley Testut; exact AltStore upstream snapshot and complete grant chain unverified | Source headers, local history and root license files; see [ALTSTORE.md](ref/ALTSTORE.md)                                                                          | Preserve existing notices; obtain attribution and license review before direct source reuse                                               | Local ancestry verified; exact upstream provenance and legal application unresolved    |
| Apple SDK/frameworks/services                            | Apple-controlled licenses and provisioning policy                                                                                                   | SDK/API integration; official capability documentation                                                                                                            | Entitlement access and service authorization remain independent constraints                                                               | Integration verified; full legal review out of scope                                   |

The [IDevice audit](ref/IDEVICE.md#21-dependencies-licenses-and-source-to-binary-provenance)
now verifies its pinned source's MIT grant and distinguishes registry plist_ffi0.1.6
from the separate C++ plist gitlink0.1.5. The combined artifact row above remains open:
the release's selected native/transitive components, complete notices and
source-to-binary correspondence were not established from an unavailable XCFramework.

## 10. Criticality and candidate removal

| Component                                             | Criticality                                      | Reason / boundary                                                                                                                                                                                                                                        |
|-------------------------------------------------------|--------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Apple authentication + selected Anisette-data path    | Required for account-driven portal provisioning  | A compatible provider supplies authentication inputs; local ADI/Unicorn execution is conditional on provider mode; see [ADI.md §§27–30](ref/ADI.md#27-candidate-bystore-architectures)                                                                   |
| Local ADI/ODA execution                               | Conditional provider option                      | Remote-provider mode avoids local native ADI execution; it introduces a separate provider-trust and disclosure decision                                                                                                                                  |
| Developer portal + certificate/private key + profiles | Signing/provisioning essential                   | Apple authorizes capability and device scope; signer needs local private key                                                                                                                                                                             |
| SideSign / CodeSignKit                                | Essential in current full-install path           | Bundle processing and signatures; replaceable behind explicit contracts subject to feasibility/licensing                                                                                                                                                 |
| Minimuxer / gateway / pairing                         | Local device communication essential             | Upload, install and profile injection use these paths                                                                                                                                                                                                    |
| External VPN/equivalent route                         | Essential to current localVPN path               | Enables endpoint access; not required in the explicit remoteServer mode                                                                                                                                                                                  |
| Persistent store / protected files / Keychain         | Durable state and secret ownership are essential | Persistence is required, but Core Data and the legacy schema are optional; keep account, team, signing and pairing identities distinct and define storage boundaries; see [ALTSTORE.md §§21–22](ref/ALTSTORE.md#21-bystore-architecture-recommendations) |
| SideBackup, JIT, cellular Shortcuts workarounds       | Optional for initial byStore baseline            | Separate backup/JIT/route mitigation features; avoid coupling them into minimal refresh                                                                                                                                                                  |
| SemanticVersion                                       | Functionally important to update eligibility     | Parses and compares installed/catalog versions; beta ordering also depends on it                                                                                                                                                                         |
| Nuke, MarkdownKit, widget, news                       | Product/UI functionality                         | Not cryptographic/device authorization prerequisites                                                                                                                                                                                                     |
| Starscream                                            | Potentially removable, not proven removable      | Declared product without active import in searched source; remove only after build/link audit                                                                                                                                                            |
| make/ldid/CI helpers                                  | Development/release only                         | Not part of installed runtime's authorization authority                                                                                                                                                                                                  |

## 11. Prioritized dependency audit backlog

The **thirteen** work items below now each have a linked static source/integration audit. Together with the broader
application architecture audit [SIDESTORE.md](ref/SIDESTORE.md), they make up the 14 existing audit documents; the
count of thirteen refers only to dependency and heritage backlog items. Completion means pinned-source coverage only;
artifact provenance, build/runtime/device validation and the per-audit validation gates remain open.

| Priority | Component                 | Audit Document                                 | Reason                                                                                | Investigation Status                                                                                                                                                        |
|----------|---------------------------|------------------------------------------------|---------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| P0       | SideSign                  | [SIDESIGN.md](ref/SIDESIGN.md)                 | Auth/portal/signing, private keys, P12 export, archive and integration contracts      | Complete static source/integration audit at `752d1ef`; runtime/dependency assurance unresolved                                                                              |
| P0       | Minimuxer                 | [MINIMUXER.md](ref/MINIMUXER.md)               | Device connectivity, protocol/backend matrix, session lifetimes and errors            | Complete static source/integration audit at `12be70d`; classified findings and runtime/native assurance gates remain                                                        |
| P0       | idevice                   | [IDEVICE.md](ref/IDEVICE.md)                   | Rust FFI, binary provenance, pairing/installation results and crates                  | Complete static architecture/API/protocol/FFI audit at `3e55c84`; source trust/ownership/parser findings and binary/device gates recorded                                   |
| P0       | libimobiledevice artifact | [LIBIMOBILEDEVICE.md](ref/LIBIMOBILEDEVICE.md) | Alternate backend, native dependencies, TLS/service semantics and licensing           | Complete static native/component/license and integration audit at `0f88f7b`; artifact provenance, build and runtime/device gates remain open                                |
| P0       | LocalDevVPN               | [LOCALDEVVPN.md](ref/LOCALDEVVPN.md)           | Packet-tunnel behavior, routes, URL integration, security, device-service boundary    | Static source audit complete at `af3fd69`; local service routing, signing, OS compatibility and physical-device validation remain open                                      |
| P0       | AnisetteKit               | [ANISSETTEKIT.md](ref/ANISSETTEKIT.md)         | Provider modes, native ADI execution, Apple provisioning traffic and auth boundary    | Static source/integration audit complete at `db8b410`; shipped native artifact and runtime validation remain open                                                           |
| P0       | ADI/provider libraries    | [ADI.md](ref/ADI.md)                           | Native provider origins, archive trust, state security, licensing and byStore design  | Complete static source/integration audit at pinned revisions in ADI.md; external ADI internals, released-binary provenance/rights and device/runtime validation remain open |
| P1       | CodeSignKit               | [CODESIGNKIT.md](ref/CODESIGNKIT.md)           | Mach-O/CMS/P12/DER/resources, consumer contracts and security                         | Complete static audit at d0c6771; P0 identity/parser/verifier gates and independent/device validation open                                                                  |
| P1       | GSACryptoKit              | [GSACRYPTOKIT.md](ref/GSACRYPTOKIT.md)         | SRP implementation, proof verification, crypto consumers and validation gates         | Static source/integration audit complete; tests, builds, timing, memory and Apple-auth behavior not executed                                                                |
| P1       | RemotePairingKit/OpenSSL  | [REMOTEPAIRINGKIT.md](ref/REMOTEPAIRINGKIT.md) | RSD tunnel/session trust, endpoint discovery and native packages                      | Complete static architecture/ABI/security/integration audit at `e3f70d1`; bootstrap blockers and binary/device/runtime gates recorded                                       |
| P1       | EMProxy                   | [EMPROXY.md](ref/EMPROXY.md)                   | WireGuard UDP endpoint/IPv4 reflection, FFI, security, packaging and validation gates | Static source/integration audit complete; runtime behavior and source-to-binary correspondence remain open                                                                  |
| P2       | Archive libraries         | [ARCHIVES.md](ref/ARCHIVES.md)                 | libdeflate/ZIPFoundation safety, paths/permissions, resource limits                   | Static source/integration audit complete at pinned revisions; path-safety, resource-limit, signing/reconstruction and runtime validation remain open                        |
| P2       | AltStore heritage         | [ALTSTORE.md](ref/ALTSTORE.md)                 | Source schema, historical model/migration/UI attribution and reusable concepts        | Static source audit complete at pinned SideStore and AltSideStore revisions; exact upstream attribution, migration runtime and physical-device limitations remain open      |

### Pinned remote evidence supplement

The following upstream `Package.swift` and `LICENSE` files were read without cloning or resolving packages on
2026-11-04. They supplement the locally pinned integration evidence:

- [AnisetteKit manifest](https://github.com/mahee96/AnisetteKit/blob/db8b41022697b6c19be8a5f01a1ce834145a2a26/Package.swift), [license](https://github.com/mahee96/AnisetteKit/blob/db8b41022697b6c19be8a5f01a1ce834145a2a26/LICENSE).
- [CodeSignKit manifest](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/Package.swift), [license](https://github.com/mahee96/CodeSignKit/blob/d0c67710fda9a2646b9e829cb2cf443892728371/LICENSE).
- [GSACryptoKit manifest](https://github.com/mahee96/GSACryptoKit/blob/eae2590eaf17fe98ce9c76b3ec2bd42b780eb123/Package.swift), [license](https://github.com/mahee96/GSACryptoKit/blob/eae2590eaf17fe98ce9c76b3ec2bd42b780eb123/LICENSE).
- [RemotePairingKit manifest](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/Package.swift), [license](https://github.com/mahee96/RemotePairingKit/blob/e3f70d16c0c551540a533a39d540e78e5b0a60a8/LICENSE).

## 12. Open questions and decision gates

The completed [CodeSignKit audit](ref/CODESIGNKIT.md#14-security-findings-and-classification) promotes signing
identity/import protection, bounded Mach-O/ASN.1 parsing, contained staging and complete independent verification to
P0 adoption gates. Its static findings are recorded; fixes, negative tests, interoperability and device evidence are
still required. Normal profile-only refresh remains separate from code signing.

The completed [Minimuxer audit](ref/MINIMUXER.md#22-minimal-bystore-requirements) adds P0 device identity, native
ownership/session serialization, strict service results, proxy credential isolation and peer-authentication gates.
Prioritize IDevice/native TLS and binary assurance, libimobiledevice service/bootstrap differences and the external
LocalDevVPN OS/protocol matrix. [Proposed tests](ref/MINIMUXER.md#26-proposed-runtime-validation-tests) have not run.

The [IDevice investigation](ref/IDEVICE.md#25-unresolved-questions-and-acceptance-gates)
adds concrete source remediation/acceptance gates for Lockdown/RP authentication,
TLS-PSK record handling, native lifetime/allocator contracts and safe cancellation.
Its [future validation matrix](ref/IDEVICE.md#24-future-validation-matrix--not-executed)
separates synthetic protocol/ABI tests from physical-device acceptance. No tests or
device operations were executed in that documentation-only follow-up.

1. **P0 / signing identity:** What artifact can byServer transfer securely, and how does byStore prove
   key/certificate/profile/device correspondence without copying SideStore's serial-number-password bundle convention?
2. **P0 / VPN compatibility:** Which supported OS/protocol combinations work with the selected external VPN route?
   The `iOS 26.4` guard in Minimuxer is source behavior, not a validated platform compatibility finding.
3. **Embedded VPN:** Out of current byStore scope by product decision. Any later proposal to add an embedded provider
   needs a separate scope decision, entitlement evidence and real-device lifecycle validation.
4. **P0 / native assurance:** Pinned source repositories for IDevice, libimobiledevice, EMProxy, Unicorn and the OpenSSL
   wrapper are now available in §3.4. Can the separately released XCFrameworks and ODA libraries be tied to reproducible
   source builds with complete licenses and provenance?
5. **P0 / auth:** What is the safe renewal policy for expired tokens, repeated 2FA, provider failures and account
   repair? Stored-token presence is not an authenticated-session health check.
6. **P1 / refresh correctness:** What happens after partial profile installation, partial batch completion, process
   suspension or a Core Data save failure? Current boundaries do not provide one cross-system transaction.
7. **P1 / identity migration:** Which bundle/App Group/Keychain/source identifiers must stay coordinated during
   re-signing and app replacement?
8. **P1 / trust:** How are downloaded IPA dependencies, source catalogs, ODA libraries and HTTP OCSP responses verified?
   Which existing verification switches should byStore expose?
9. **P1 / automation:** What physical-device evidence establishes foreground refresh, locked-screen behavior,
   self-update recovery and VPN reconnection across reboot?
10. **P2 / product scope:** Which optional backup/JIT/news/widget/custom-profile features belong in a first release?

Detailed source observations, failure cases, proposed contracts and acceptance evidence are
in [SIDESTORE.md §§25–33](ref/SIDESTORE.md#25-error-handling-and-recovery).

## 13. Validation and tooling deviation

All 34 architecture topics are documented in SIDESTORE.md. The final checks validate the pinned revisions, clean
reference worktrees, source-index paths/symbol tokens, evidence anchors, Markdown fences, required diagram coverage and
effective ignore rules. Mermaid CLI/module tooling was unavailable; all 16 diagrams received a manual
syntax/participant/node review rather than renderer validation.

**Tooling deviation:** read-only semantic source queries triggered SwiftPM dependency resolution and native indexing
builds. Newly generated `.serena` metadata, four `.build/index-build` trees and
`Dependencies/minimuxer/DeviceGateway/Package.resolved` were removed after confirming they were absent at baseline and
born during this audit. No tracked source or pinned lockfile revision changed. Shared SwiftPM caches may also have been
populated and were not pruned, because unrelated/pre-existing cache ownership could not be established. This prevents
claiming that no package-resolution/build-related side effect occurred. No application packaging build, test suite,
device operation, commit or push was performed.

**Reference retrieval follow-up (2026-11-05):** The 15 additional checkouts in §3.4 match their documented lockfile
commits or release tags. Origins, clean worktrees, recursive submodules and checked-out source trees were verified; no
LFS pointer files were found. `/ref/` remains excluded from the byStore repository. No application source, package
configuration, branch, existing reference revision or remote was changed; no build, commit or push occurred.
`docs/REF.md` is the only file updated in this follow-up.

**Functional-reference follow-up (2026-11-05):** Added the 16th additional source checkout, SemanticVersion `0.4.0` at
`ea8eea9d89842a29af1b8e6c7677f1c86e72fa42`, after confirming its role in installed-app update eligibility and beta
ordering. Expanded the configuration inventory in SIDESTORE.md and recorded the byStore external-VPN decision. The
reference checkout is clean and ignored under `/ref/`. No source, package pin, branch or remote changed; no build, test,
device operation or push was performed. The documentation and ignore-comment changes are committed locally on `dev`
as `docs: establish SideStore architecture and dependency references`; nothing was pushed.
