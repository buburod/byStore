# SideStore: architecture and execution reference

**Audit date:** 2026-11-04. **Primary repository:** https://github.com/SideStore/SideStore. **Branch:** `develop`.
**Commit:** `cd260851ae99bf1fc946b123db24e89c8cd21dc6`.

**Inspected submodules:** SideSign `752d1ef602aa792a432ffa1e71646dc1ecf7363c`; Minimuxer
`12be70dc2627307a16bfd2dc7a009080d5bec909`. All matched the brief. Reference worktrees were clean at the beginning.
AltSideStore remained a preserved historical checkout and was not used to establish official behavior.

**Scope and confidence:** static architecture reconstruction from the pinned implementation, supplemented by narrowly
scoped primary-source platform/dependency research. No application packaging build, test suite, Apple Account login,
certificate action, profile action, VPN activation, installation or refresh was executed. Semantic source tooling did
trigger package resolution and native indexing; generated repository-local artifacts were removed, as recorded in the
final validation section. “Verified” below means verified in inspected source, not demonstrated on a device.
**Inferred**, **Unverified** and **Not found** mark different evidence limits. External package/binary internals are
bounded by the explicit follow-up backlog; this document audits their SideStore contracts.

[REF.md](../REF.md) indexes packages, services, exact versions, licenses and future dependency audits. Evidence labels
such as [E20] resolve to repository-relative paths and actual symbols in [§34](#34-source-reference-index). All local
source references in that index use the official SideStore root; `Dependencies/…` identifies the pinned submodule
source.

Audit progress:

- [x] A: verify revisions, source layout, targets, manifests and dependency pins.
- [x] B: reconstruct launch, UI/manager boundaries and shared state.
- [x] C: trace authentication, certificates, profiles, pairing, VPN, signing, installation and refresh.
- [x] D: inspect persistence, networking, catalogs, background work, errors, security and configuration.
- [x] E: distinguish direct declarations, transitives, artifacts, services, external apps and licenses.
- [x] F: write both requested documents, with unresolved issues explicitly retained.
- [x] G: source-path/evidence-symbol checks, diagram coverage/manual syntax review and final repository-integrity/ignore
  verification completed; tooling deviation recorded below.

## 1. Executive technical overview

**Verified.** SideStore is an iOS sideloading and profile-renewal application. It retains substantial AltStore
UI/model/source-schema code, while SideStore-specific asynchronous operations own current authentication, signing and
device communication. Its core is not a web catalog alone: it is a Developer Portal client, a local signing client and a
paired device-service client combined behind UI handlers. [E01] [E06] [E19] [E20]

The important architectural shift from a computer-mediated workflow is the location of the clients. SideSign performs
authentication/provisioning/signing inside the app; Minimuxer accesses device services through a local VPN route and
trusted pairing identity. Apple still authorizes certificates, App IDs, registered devices and profile capabilities. The
VPN supplies routing rather than signing authority, and a pairing record supplies device trust rather than an Apple
Account session. [E08] [E17] [E24] [E25]

| Phase                    | What this revision provides                                                                                       | Remaining external requirement                                                                             |
|--------------------------|-------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------|
| Initial app installation | The app is the object being installed; its own pipeline is not running yet                                        | A bootstrap signer/installer and a valid app/profile/identity combination                                  |
| Initial pairing/setup    | Import, parse, store and load pairing files; wireless-pairing UI also exists                                      | A valid trust establishment path for the device/protocol; runtime wireless pairing is unverified here      |
| Normal launch            | Restore settings, secrets, database and pairing; start communication stack                                        | Reachable device endpoint and compatible VPN/network path                                                  |
| Install/update/reinstall | Download/cache/stage, provision, sign and transfer/install app                                                    | Apple services, usable identity and paired local device services                                           |
| Normal refresh           | Fetch profiles, validate signing certificate, inject profiles                                                     | Apple provisioning services and paired profile-install service                                             |
| Recovery                 | UI retry/cancel/skip decisions, manual certificate/profile tools, source/cache reinstall, self-reinstall metadata | Recovery differs by failure; there is no one atomic transaction spanning Apple, files, device and database |

**Important distinction:** `PipelineStepDefinition.refresh` is profile-only; full `.resign` and `.install` pipelines
perform executable signing and application installation. Saying that every refresh re-downloads, re-signs and reinstalls
an IPA would misdescribe this revision. [E20] [E22]

## 2. Repository structure

```text
SideStore repository
├── AltStore.xcodeproj/          targets, configurations, SwiftPM resolution
├── AltStore/
│   ├── AppDelegate.swift       UIKit entry and application callbacks
│   ├── SceneDelegate.swift     scene/deep-link and foreground callbacks
│   ├── LaunchViewController.swift
│   ├── Managing Apps/          AppManager façade and error mapping
│   ├── Core/
│   │   ├── Model/              Core Data models, migrations, merge policies
│   │   ├── Components/         Keychain wrapper
│   │   ├── Extensions/         defaults and shared model helpers
│   │   └── DataSources/        fetched-results and UI data sources
│   ├── Authentication/         UIKit authentication/team UI
│   ├── Sources/                source registration and details
│   ├── Browse/                 catalog screens
│   ├── App Detail/             app page, permissions and install action
│   ├── My Apps/                refresh/update/import/reinstall actions
│   ├── Settings/               account, source/server and diagnostic entry points
│   └── Intents/                AppIntents and legacy refresh intents
├── SideStore/
│   ├── AppBootManager.swift    pairing stack boot and prompts
│   ├── MaintenanceManager.swift
│   ├── AppConstants.swift      paths, URLs, ports and identity constants
│   ├── Core/
│   │   ├── Auth/               AuthManager, portal proxy and provisioning flows
│   │   ├── Anisette/           remote/on-device adapters and provider configuration
│   │   ├── Certificates/       key/certificate storage, validation, OCSP
│   │   ├── Profiles/           custom profile persistence/assignment
│   │   ├── Pairing/            pairing record ownership
│   │   ├── DeviceApi/          Minimuxer and EMProxy integration functions
│   │   ├── Operations/         pipeline definitions, runner, executor, contexts
│   │   ├── BackgroundServices/ optional audio/location services
│   │   ├── Bonjour/            service discovery and local-network permission
│   │   ├── Storage/            caches and storage diagnostics
│   │   └── Shortcuts/          cellular route workaround orchestration
│   ├── Handlers/               UI implementations of operation decision contracts
│   ├── Views/                 SwiftUI onboarding/settings/diagnostics
│   ├── Widget/                shared widget snapshot writer
│   ├── DeepLinks/             URL/file/account/certificate import surfaces
│   ├── Utils/                 logging, async coalescing, model serialization
│   └── Tests/                 source files for UI/data-structure tests
├── Shared/                     app/widget shared utilities and errors
├── AltWidget/                  WidgetKit extension and snapshot models/providers
├── SideBackup/                 separate helper application and backup engine
├── Dependencies/
│   ├── SideSign/               authentication, portal, certificates, ZIP and signer
│   └── minimuxer/              Swift orchestration, common types, native adapters
├── xcconfigs/                  common and target identity settings
├── scripts/ci/                 build/version/artifact orchestration
├── Makefile                    build, fake-sign and IPA/helper packaging
└── .github/workflows/          PR/alpha/nightly/stable build/release automation
```

The folder split is historical, not a clean module boundary. Most main app source in both `AltStore/` and `SideStore/`
compiles into the same application target. `AltStore/Core` is internal source at this revision; the Xcode project has no
standalone `AltStoreCore` framework target. A diagnostic helper still looks for an `AltStoreCore` bundle identifier,
which should not be mistaken for proof of such a target. [E01] [E35] [E48]

Models, UI and operations share singleton managers and `NSManagedObjectContext`/managed-object IDs. Handlers isolate
many presentation choices, but they do not turn each manager into an independent module. A future rewrite should
preserve the useful contracts while making ownership explicit. [E19] [E20] [E47]

## 3. Build system and targets

**Verified targets:** `SideStore` application (its internal `productName` still reads `AltStore`), `AltWidgetExtension`
app extension and `SideBackup` application. `SideStore` depends on the helper and widget. Its build phase packages the
helper via `make -B clean-sidebackup copy-sidebackup ipa-sidebackup`; the widget is embedded under the app's extension
directory. SideBackup participates in backup/deactivation flows, not VPN routing. [E01] [E44] [E45]

The Xcode workspace is `AltStore.xcodeproj/project.xcworkspace`. Source groups are filesystem-synchronized and include
explicit membership exceptions. Source test files exist but the native-target list contains only those three product
targets; test-source presence alone does not prove an executable Xcode test plan is connected. The local Swift packages
define their own test targets. [E01] [E46] [E49]

| Setting / artifact      | Inspected value                                                                                           | Runtime significance                                                                      |
|-------------------------|-----------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------|
| Marketing/build version | `0.7.0` / `0700` in `Build.xcconfig`                                                                      | Build metadata, subject to CI overrides                                                   |
| Deployment target       | iOS `15.0` in target configurations                                                                       | Minimum deployment intent; individual feature availability checks still apply             |
| Swift language          | Swift 6 and target-specific Swift 5 entries                                                               | Concurrency/compiler behavior is not uniform across targets                               |
| Main identity           | `BASE_BUNDLE_ID = $(ORG_IDENTIFIER).SideStore`; release main ID uses base, debug appends development team | Must align bundle, profile and runtime identity lookups                                   |
| App Group               | `group.$(APP_GROUP_IDENTIFIER)`, with app-group base derived from main identity                           | Database/widget/helper shared-container access requires signed matching grants            |
| Free entitlements       | App Groups in `AltStoreFree.entitlements`                                                                 | No VPN entitlement is declared                                                            |
| Extended entitlements   | Push and memory-related keys in `AltStore.entitlements`                                                   | Separate profile authorization must support each key                                      |
| Widget/helper IDs       | Main ID plus `.AltWidget` / `.SideBackup`                                                                 | Must remain coordinated during signing                                                    |
| SwiftPM binaries        | EMProxy, IDevice, libimobiledevice XCFramework targets                                                    | Artifacts resolved by SPM, not source compiled from Cargo in this checkout                |
| CI Xcode                | PR workflow requests Xcode `27.2`                                                                         | AGENTS/README minimum-version prose is weaker evidence than actual workflow/configuration |

`Makefile` archives with Xcode, uses `ldid` for packaging signatures, and emits the main/helper IPA payloads. These
packaging signatures do not establish an installable Apple provisioning identity. CI uses Python orchestration, `ldid`,
`xcbeautify`, Xcode setup/cache/artifact actions and distinct PR/alpha/nightly/stable flows. Some legacy
Fastlane/Homebrew references remain in Makefile targets. No application packaging build or CI script was run.
Semantic-tool indexing did invoke automatic package resolution/native index builds; see the final validation
record. [E45]

Direct/transitive package versions and binary archive checksums are
in [REF.md §3](../REF.md#3-dependency-inventory-and-count-rules). No arbitrary package/setup/repository script was run.

## 4. Application lifecycle

`@UIApplicationMain AppDelegate` is the application entry. `application(_:didFinishLaunchingWithOptions:)` configures
console/crash logging and notifications, registers defaults, starts selected optional background support, selects the
Minimuxer backend, applies SideSign header configuration and optionally syncs the remote anisette registry. It can honor
a user-requested database recreation flag. [E02]

Boot and database startup proceed in detached tasks. `AppBootManager.performBootSequence()` checks pairing/device
communication and optional SideJIT discovery. In parallel, maintenance prepares database migration,
`DatabaseManager.start()` opens persistence, staged self-reinstall metadata is reconciled, widget state is published and
maintenance runs. First launch calls `AuthManager.signOut()` after database startup to avoid inheriting stale keychain
login state. `SecureValueTransformer.register()` and UI/image setup are also launch responsibilities. This concurrent
order creates implicit readiness dependencies; it is not one serial dependency-injection graph. [E02] [E04] [E35]

`LaunchViewController.runLaunchSequence()` separately waits for the idempotent database startup and handles bounded
launch retries. `finishLaunching()` reconciles installed apps, updates sources/known sources and transitions to the tab
interface when onboarding has already completed. The incomplete-onboarding path reconciles/syncs but returns without the
normal transition. Onboarding is presented within that launch/UI machinery. [E03] [E05]

```mermaid
sequenceDiagram
    participant OS as iOS
    participant AD as AppDelegate
    participant Boot as AppBootManager
    participant DB as DatabaseManager
    participant Launch as LaunchViewController
    participant UI as Main interface
    OS ->> AD: didFinishLaunching
    AD ->> AD: defaults, logging, services, backend configuration
    par Device stack boot
        AD ->> Boot: performBootSequence
        Boot ->> Boot: restore pairing and start Minimuxer
    and Persistence startup
        AD ->> DB: maintenance, start, reconcile self-install
        DB -->> AD: ready or logged startup failure
    end
    OS ->> Launch: storyboard scene
    Launch ->> DB: start and await readiness
    alt onboarding incomplete
        Launch ->> UI: onboarding flow
    else onboarding completed
        Launch ->> UI: reconcile apps, source updates, tabs
    end
```

`SceneDelegate` forwards cold/open URLs to `URLHandler` and performs foreground/background handling. `AppDelegate` also
handles application callbacks, pending IPA imports and background fetch. Termination/foreground hooks are lifecycle
opportunities rather than guaranteed cleanup after process killing. No source-level guarantee exists that open native
work or an in-progress multi-step operation can resume after suspension/termination. [E02] [E03] [E20]

Foreground/background callbacks also show the exact cleanup limits: application foreground entry restarts selected
background support and reconciles installed records; scene foreground entry waits for database readiness, reconciles and
republishes widgets. Background callbacks purge logged errors older than one month. `applicationWillTerminate` stops
console capture; it does not contain a comprehensive Minimuxer/session/job teardown. These callbacks may not run after
forced process termination. [E02] [E03]

## 5. Internal architecture and coupling

| Layer                 | Principal components                                                  | Responsibility and coupling                                                                        |
|-----------------------|-----------------------------------------------------------------------|----------------------------------------------------------------------------------------------------|
| Presentation          | UIKit view controllers; SwiftUI onboarding/settings; storyboard tabs  | User actions and progress; managed objects and global managers are accessed directly               |
| Operation façade      | `AppManager`                                                          | Public install/update/refresh/backup/source APIs; progress dictionaries; error mapping and logging |
| Execution model       | `PipelineRunner`, `PipelineExecutor`, `PipelineStepDefinition`        | Group readiness/preflight, per-app asynchronous execution, weighted ordered steps                  |
| Per-operation state   | `InstallAppOperationContext`, `SharedPipelineContext`, `RefreshGroup` | Transient bundles/profiles/identity/progress plus shared App ID/group caches and results           |
| User decisions        | `PipelineExecutionHandler`, UI handlers                               | Permission review, certificate/provisioning decisions and other prompts                            |
| Authentication/portal | `AuthManager`, `DeveloperPortalProxy`, SignIn flows                   | Restored credentials/team, session construction, Apple service calls and account setup             |
| Signing               | Certificate/profile managers, SideSign signer                         | Usable identity, profile preparation, bundle mutation and signature generation                     |
| Device adapter        | Global wrapper functions and Minimuxer singleton                      | Pairing, route/backend configuration, device service calls and error translation                   |
| Persistence           | Keychain, Core Data, defaults, files, widget snapshots                | Different stores with different ownership and durability; no unified transaction                   |

`BaseOperation.executePreconditionCheck` attaches weighted progress, checks cancellation and throws a pre-existing
context error. It does **not** automatically authenticate, provision a team or validate all prerequisites. The outer
runner performs device readiness first and a SideStore-specific identity preflight. Per-app pipelines then run in a
throwing task group. [E20]

Concurrency is a mix of actors, `Task`/`Task.detached`, Core Data context queues, locks, `@unchecked Sendable`
managers/contexts and global mutable configuration caches. `TaskChainCoalescer` deduplicates some authentication, App ID
and App Group requests. These mechanisms reduce duplicate work but do not make the system one actor-isolated state
machine. [E06] [E14] [E20] [E24]

## 6. Application navigation and features

| Area                   | Principal source                                                                                | Behavior established by source                                                                |
|------------------------|-------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------|
| Onboarding             | `OnboardingView`, `LaunchViewController`                                                        | Welcome, pairing, VPN, account and completion pages                                           |
| Browse/app details     | Browse controllers; `AppViewController.downloadApp()`                                           | Catalog discovery; install via `AppManager.install`                                           |
| Sources                | `SourcesViewController`, `AddSourceViewController`, source detail controllers                   | Add/remove/refresh/inspect catalogs via AppManager/source operations                          |
| My Apps                | `MyAppsViewController.refresh`, `refreshApp`, `refreshAllApps`, import/update/reinstall methods | Manage installed records, refresh progress, IPA import, cache/source reinstall and activation |
| Account                | Authentication/team controllers; account SwiftUI settings and handlers                          | Credential/2FA/team selection, sign out, account import/export and validation                 |
| Certificates/profiles  | `CertificatesViewModel`, profile settings and developer-services UI                             | Inspect/import/export/select/revoke identities; assign custom profiles; manual portal tools   |
| Settings/diagnostics   | `SettingsViewController`, `DeveloperOptionsView`, health/storage/log views                      | Network/backend/server configuration, probes, logging and cache/database controls             |
| News/widgets/shortcuts | News controller, AltWidget and refresh intents                                                  | Product surfaces over shared source/installed state; not signing prerequisites                |
| Backup/JIT             | Backup/restore operations, SideBackup, SideJIT manager                                          | Optional feature branches with distinct device/service requirements                           |

The install entry in `AppViewController.downloadApp()` calls
`AppManager.shared.install(.app(self.app), presentingViewController: self)`. Imported IPA installation in My Apps uses
`.url(url)`. Manual refresh delegates to `AppManager.refresh`, using group callbacks and progress to update UI. These
are concrete entry points rather than an assumed view-model service hierarchy. [E19] [E41]

## 7. Complete onboarding flow

`OnboardingView` has five pages and an in-memory `currentStep`. Completion writes
`UserDefaults.standard.hasCompletedOnboarding = true`. It is an interface completion flag, not a proof that all future
signing/device prerequisites remain healthy. `PairingFileManager` and Keychain persist independently, so partial setup
artifacts can survive even if the page index resets on a new presentation. [E05] [E23] [E34]

1. **Welcome:** explains app capabilities and advances the page state.
2. **Pairing:** import/select pairing data, parse the chosen protocol and save it under the protocol-specific Documents
   filename. Advanced wireless pairing has a separate implementation; it is not evidence that an arbitrary untrusted
   device can bootstrap trust without outside setup.
3. **VPN:** detect LocalDevVPN via URL-scheme availability; `checkStatus()` first accepts a `utun` interface with a
   `10.7.` address, then tries the configured peer/default `10.7.0.1` through a short TCP probe. `verifyVPN()` can open
   `localdevvpn://enable?scheme=sidestore`.
4. **Apple Account:** run the sign-in handler flow, including anisette/2FA, team persistence and optional
   certificate/device/post-auth steps.
5. **Complete:** persist onboarding completion and call `onFinish`.

```mermaid
stateDiagram-v2
    [*] --> Welcome
    Welcome --> Pairing: next
    Pairing --> Pairing: import or protocol error, retry
    Pairing --> VPN: page advances
    VPN --> VPN: open external VPN and check route
    VPN --> Account: page advances
    Account --> Account: credentials, 2FA, repair or provisioning retry
    Account --> Complete: account page advances
    Complete --> Main: completion flag
    Main --> [*]
```

The diagram represents UI page transitions, not a claim that every advance enforces a complete runtime invariant.
Certificate/device registration can be skipped through explicit handler choices in the sign-in flow, while later
install/provisioning operations can still fail. `AppBootManager.promptForPairing()` loops on failed read/start, allows
cancel/skip and can offer a protocol mismatch switch before retrying. Its boot live-UDID check marks explicit
invalid-pairing errors as needing a pairing prompt but logs other connectivity failures without proving device
trust. [E04] [E05] [E07] [E09]

A byStore readiness model should separately represent account session, team, usable identity, registered device,
selected pairing record, loaded stack, route and live service readiness. The original `hasCompletedOnboarding` flag
collapses none of those states into a durable guarantee. **Recommendation**, based on the independent state owners
above.

## 8. Apple authentication

`AuthManager.isAuthenticated` checks for an email plus either stored password or Xcode token.
`getAuthenticatedSession()` instead requires stored DSID and Xcode token, fetches fresh anisette data, constructs
`ALTAppleAPISession` and stores it in memory. This is not a live validation of token acceptance or expiry. The
authenticated team is restored from the active Core Data team and cached. Coalescing uses the `apple_auth_session`
key. [E06]

Interactive sign-in is `AuthManager.signIn(...)` → `SignInOperation.execute()` → `startAuthentication()` →
`authenticationLoop()` → credential handler → `SignInOperation.signIn(appleID:password:)` →
`AuthManager.signIn(appleID:...)` → `DeveloperPortalProxyWithAuth.signIn` → SideSign `DeveloperPortal.authenticate`.
Anisette is fetched before the Apple authentication call. [E06] [E07] [E08] [E10]

SideSign normalizes the account name, initializes `SRPClient`, sends GrandSlam `init`, derives the password material
with SHA-256/PBKDF2 from server salt/iterations, computes SRP proof, sends `complete`, verifies the server's M2 proof,
derives the shared secret and decrypts the SPD payload. It handles account repair through a callback. Supported 2FA
branches include trusted-device and phone/SMS/voice/pushed-code variants; after successful verification it reruns
authentication with a task-local pushed-code guard. It then requests the configured Xcode app token and fetches account
information. Cryptographic primitives cross into GSACryptoKit/Crypto;
the [GSACryptoKit source and integration audit](GSACRYPTOKIT.md)
now documents the implementation and caller-side proof ordering. Runtime behavior, timing, build portability, and
Apple-service
acceptance remain unverified. [E10]

```mermaid
sequenceDiagram
    participant User
    participant UI as SignIn handler
    participant Op as SignInOperation
    participant Ani as Anisette provider
    participant SS as SideSign DeveloperPortal
    participant Apple as Apple GSA and developer services
    User ->> UI: credentials in application
    UI ->> Op: credentials
    Op ->> Ani: fetch anisette and reuse or provision ADI
    Ani -->> Op: headers and optional updated blob
    Op ->> SS: authenticate
    SS ->> Apple: SRP init and complete
    Apple -->> SS: challenge and encrypted session payload
    SS ->> SS: verify M2 and decrypt SPD
    opt Apple requests verification
        SS ->> UI: verification callback
        User ->> UI: verification code
        UI -->> SS: code
        SS ->> Apple: verification and repeat authentication
    end
    SS ->> Apple: Xcode app token and account request
    SS -->> Op: account and session
    Op ->> Op: persist credentials/token; select team; provision
```

After successful authentication, the app stores email, password, DSID and Xcode token in Keychain. It saves the selected
account/team in Core Data before certificate/device provisioning. A subsequent provisioning failure therefore does not
necessarily erase a successful login. `SignInOperation.execute()` only calls sign-out during failure cleanup if neither
stored password nor stored token exists. The credential loop reports errors to the handler and retries until the
handler/cancellation throws. [E07] [E34]

SideSign session models can carry creation/expiration/TTL from authentication, but
`AuthManager.getAuthenticatedSession()` reconstructs from stored token/DSID and current anisette. No autonomous,
guaranteed token-renewal scheduler was found in this path. Server rejection must be surfaced and interactive
sign-in/recovery remains necessary. Do not describe storing a token as perpetual authentication. [E06] [E10]

Account switching/sign-out clears cached team/session, deactivates active database account/team and clears sign-in
keychain items. Flags can preserve the certificate, ADI and custom headers. It does not automatically revoke a portal
certificate or erase every pairing/profile file. [E06] [E34]

### Anisette and ADI boundary

`AnisetteProvider.fetch()` selects on-device or remote mode from UserDefaults. Remote mode resolves configured active
server URLs, starts at the last successful server and optionally disables rotation. It supplies a device identifier,
configured headers and an existing base64-decoded ADI blob to SideSign's failover provider. The updated blob is
persisted through `AnisetteConfigManager.anisetteAdiBlob` to Keychain `adiPb`. Both app providers have a callback for
SideSign's `outdatedV1Server` case, but no throw/construction site for that case was found in the pinned SideSign
source;
the v3-to-v1 request fallback alone does not establish that warning path. SideSign tries each configured server once
and rethrows the last failure. [E31] [E32] [E33] [ANISSETTEKIT.md §37](ANISSETTEKIT.md#37-cross-document-correction)

On-device mode uses an actor-backed `OnDeviceAnisetteManager`, an App Group or Application Support provider directory,
and `.remoteODA(sourceURL:fallbackURL:)`. It still obtains metadata/provider libraries when necessary, with
`https://zzz.haus/oda.json` as the configured fallback, and reuses/persists ADI state. **On-device computation does not
mean all first-run provisioning or library acquisition is offline.** The pinned AnisetteKit manifest remotely inspected
in this audit links an `anisette_core` native target to a Unicorn emulator XCFramework. Apple/provider library
provenance and license terms remain a critical separate
investigation. [E31] [E33] [REF.md dependency graph](../REF.md#5-important-transitive-graph)

ADI is neither the Apple password nor the portal signing private key. It is reusable anisette provisioning state with
its own provider lifecycle. This audit does not claim that a specific public anisette server is mandatory or that remote
mode always executes the same internals as local mode.

## 9. Apple Developer services

`DeveloperPortalProxy` supplies session/team context and adapts SideSign APIs to app-facing `ALT*` models. It covers
teams, certificates, devices, App IDs, App Groups and provisioning profiles. `DeveloperPortalProxyWithAuth` adds
account/sign-in operations. `Constants.URLs` establishes GrandSlam endpoints and the
`developerservices2.apple.com/services/QH65B2/` action family, alongside v1 developer-service/portal certificate routes.
These are implementation-integrated service protocols, not the public App Store Connect API. [E08] [E10] [E15]

| Operation                    | App call chain                                                                              | State and failure boundary                                                            |
|------------------------------|---------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------|
| Team discovery               | SignIn `fetchTeam` → proxy `fetchTeams` → SideSign Teams API                                | UI selects/receives team; active team/account saved in Core Data                      |
| Device registration          | `DeviceRegistrationFlow.registerCurrentDevice` → live `safeFetchUDID` → portal devices APIs | Flags/results depend on successful lookup/registration; handler may retry/skip/cancel |
| Certificate listing/creation | Certificate provisioning flow → proxy → SideSign certificate API                            | Portal public records are reconciled with local key-bearing identities                |
| Revocation                   | Certificate flow or manual UI → proxy `revokeCertificate`                                   | Selected portal certificates can be revoked; errors prevent replacement continuation  |
| App ID preparation           | Fetch-profile operation → cached/coalesced portal list → existing ID or `addAppID`          | Name sanitized; Apple can reject identifiers/capabilities/limits                      |
| Features/App Groups          | Fetch-profile operation → update features → create/reuse/assign groups                      | Must match rewritten bundle/profile entitlements                                      |
| Automatic profiles           | `provisionAndFetchProfile` → proxy download → SideSign team-profile action                  | Apple generates/downloads an Xcode Team profile for prepared App ID                   |
| Manual profiles              | Developer-services/profile UI → list/create/update/download/delete APIs                     | Separate profile-ID/type path; assigned override may bypass automatic creation        |

Free/Personal Team handling is explicit in the model and API policy. SideSign refuses paid-only certificate categories
for free teams. App ID/active-app limits and errors are also represented. The actual Apple limits, durations and
eligible entitlements remain server/platform constraints; constants in SideStore are client policy and cannot override
them. The inspected client has `Team.maximumFreeAppIDs = 10`; `InstalledApp.freeAccountActiveAppsLimit` returns 3
normally and 10 for its limit-disabled branch. Sign-in assigns the active limit conditionally using team type and
sparse-restore/limit flags. These historical compatibility policies are not evidence of a new Apple entitlement or a
byStore promise to remove limits. The model also has an initial seven-day fallback expiry; actual renewal dates are
taken from issued profiles. [E11] [E14] [E15] [E36]

The sign-in provisioning order in this revision is **certificate resolution before current-device registration**.
Installation's outer runner checks device readiness before downloading/signing work. Those orders differ from a generic
checklist that authenticates and registers during every IPA installation. [E07] [E09] [E20]

## 10. Certificate and private-key lifecycle

A portal `X509Certificate` is public certificate material and metadata. A SideSign `KeyStore`/app `ALTCertificate`
combines it with the corresponding private key. `DeveloperPortal.addCertificate` creates a `CertificateRequest`
(CSR/keypair), sends the CSR and machine metadata to Apple, resolves the returned certificate and combines it with the
locally generated private key. Apple is not asked to return an arbitrary existing certificate's lost private key. [E11]

`CertificateProvisioningFlow.fetchCertificate` first lists portal certificates. It tries the active key-bearing
certificate if its serial remains on the portal; next it tries the running app's certificate serial with a
cached/embedded signable identity. With no portal certificate it creates one. Otherwise it enters the
replacement/revocation decision flow, with keep-existing/request-another or revoke-selected behavior. It does not solve
key loss by downloading a public certificate alone. A custom active certificate detected by subject/issuer team mismatch
can bypass the portal-selection path. [E09] [E12]

```mermaid
flowchart TD
    Start[Resolve signing identity] --> Portal[List portal certificates]
    Portal --> Active{Active key-bearing identity matches portal serial?}
    Active -->|yes| Reuse[Reuse local key and certificate]
    Active -->|no| Embedded{Running serial has cached or embedded identity?}
    Embedded -->|yes| Reuse
    Embedded -->|no| Decision[Create or ask revocation decision]
    Decision --> CSR[Generate CSR and private key locally]
    CSR --> Apple[Submit CSR to Apple]
    Apple --> Identity[Combine issued certificate with local private key]
    Identity --> KC[Persist PKCS12 and active identity]
    Reuse --> Profile[Prepare App IDs and profiles]
    KC --> Profile
```

`CertificateManager.setActiveCertificate` exports PKCS#12, stores the archive and password in Keychain, stores a local
imported-certificate cache and updates in-memory `ActiveSigningCertificate`. Legacy separate certificate/private-key
slots migrate to PKCS#12 when possible. `CertificateStore` accepts password-based P12 import and exposes password-named
export helpers; settings expose import/export/private-key management. The
detailed [SideSign P12 audit](SIDESIGN.md#9-pkcs12--p12--pfx-implementation)
found that the pinned CodeSignKit export builder ignores its password parameter and writes an unencrypted key bag.
Do not infer encrypted export from helper names. Persistence is byte-based storage, not proof of a hardware-backed
non-exportable key. [E12] [E34] [E42]

**Security observation:** `CertificateManager.getPassword(for:)` returns the certificate serial number.
`EmbedSigningCertOperation` attempts to write `ALTCertificate.p12` into the target application bundle, falling back to
DER if conversion fails. A serial number is public certificate metadata; this packaging convention should not be treated
as secret protection for a distributed private key. The installed app, exported IPA/cache and any recipient of that
bundle become part of the signing-identity confidentiality boundary. No actual key or archive was exported by this
audit. [E12] [E18]

Certificate validity and possession are separate. `VerifyCertificateOperation` checks the last signing certificate for
profile-only refresh and the target signer for full signing, using portal presence then OCSP fallback, and persists
status even on errors. Revoked/expired cases throw typed custom/normal-certificate errors. `CodeSignValidator.validate`
additionally checks the running profile/binary, expiration, team/account, portal presence and whether the proposed
signer is among the running profile's certificates; it distinguishes probable key loss from an external signer. These
are app diagnostics and heuristics, not cryptographic proof that every serial/name convention is reliable. [E13]

**Source risk requiring follow-up:** `loadEmbeddedCertificate` keeps the last successfully decrypted certificate and can
return it after a serial mismatch; its loop only breaks early on a match. A caller should not assume the serial argument
alone proves returned identity correspondence. Also, the custom-certificate shortcut uses subject/issuer string
containment rather than a full capability/chain proof. Neither observation was exercised on a device. [E09] [E12]

## 11. Provisioning and entitlements

`FetchProvisioningProfilesOperation.execute` first honors an assigned/override profile. Otherwise it fetches the active
team, provisions the main app and, unless `useMainProfile` is selected, provisions extensions concurrently. A profile
dictionary is keyed by effective bundle identifiers. [E14]

`provisionAndFetchProfile` resolves a preferred/custom identifier or appends the team identifier when configured. An
extension must start with the original parent bundle identifier plus a dot; its suffix is preserved under the new
parent. The operation reuses or registers an App ID, updates supported features from app/custom/default entitlements,
updates App Groups and requests a team provisioning profile. An unresolved raw `$(APP_GROUP_IDENTIFIER)` placeholder is
an error. App Group lists/creation are coalesced and cached per group execution. [E14]

Generic relationship example (not a real account/device):

```text
Original app:              com.example.reader
Original extension:        com.example.reader.widget
Effective team-suffixed app: com.example.reader.TEAM_ID
Effective extension:       com.example.reader.TEAM_ID.widget
Application identifier:    TEAM_ID.com.example.reader.TEAM_ID
App Group:                 an authorized adjusted group identifier
Keychain access group:     TEAM_ID.<original group suffix>
```

These strings are illustrative. Actual preferred/custom/override settings can change the result. Signed profile
entitlements and the target bundle must agree; an arbitrary desired entitlement is not granted merely by editing a
plist. [E14] [E16] [E17]

`ResignAppOperation.prepare` changes `CFBundleIdentifier` from profile/extension mapping, rewrites permitted
background-task identifiers when the app prefix changes, removes Xcode build markers, applies custom plist values while
preventing a custom bundle-ID override there, adjusts a file-provider document-group key to the authorized profile
group, adds an installed-app UTI and removes the old `_CodeSignature` directory. SideSign then derives entitlements from
the selected profile, retaining required signing identity fields and selectively preserving authorized app entitlements.
Keychain groups receive the new team prefix. [E16] [E17]

A profile records device authorization and expiration. SideSign's default team-profile download asks Apple to generate
the profile for the prepared App ID; manual profile download finds a persisted profile or addresses it by ID.
Override-profile assignment is a separate administrative path and must be validated for bundle/team/device/certificate
compatibility by a future byStore policy layer. [E14] [E15]

## 12. IPA processing

| Stage                     | Owner and implementation                                             | Input/output and failure behavior                                                                                             |
|---------------------------|----------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------|
| Select acquisition source | AppManager `resolveApp` / download operation                         | Store metadata, local URL or installed cached bundle                                                                          |
| Download                  | `DownloadAppOperation.downloadIPA`, `downloadFile`                   | URLSession remote file or direct file URL; network/temp-file errors propagate                                                 |
| Extract/inspect           | SideSign FileManager archive helpers and `ALTApplication` model      | IPA → payload app bundle; an input directory must parse as a valid app bundle                                                 |
| Retain original IPA       | Download operation                                                   | Copies IPA to operation temporary `App.ipa`; removes transient remote download using cleanup paths                            |
| Verify                    | `VerifyAppOperation`                                                 | Configurable bundle/OS/hash/size/version/permission checks; local metadata-less apps do not receive all source-version checks |
| Cache original            | `CacheAppOperation`                                                  | Original payload cache retained for later reinstall/re-sign; distinct from mutation staging                                   |
| Stage                     | `StageAppOperation`                                                  | Copies cached bundle into operation temporary directory unless already staged                                                 |
| Customize                 | UserCustomization/icon/extension operations                          | Edits selected options, removes selected extensions and prepares mappings                                                     |
| Provision/mutate          | Fetch-profile, extension-ID and resign preparation operations        | Authorized profiles and rewritten bundle metadata                                                                             |
| Sign                      | SideSign → CodeSignKit                                               | Changes app/extension/nested executable signatures in staged bundle                                                           |
| Package                   | `CreateIpaOperation`                                                 | Only packages when `preferResignedIPA` or export is enabled; otherwise bundle transfer can proceed without new IPA            |
| Export/transfer           | ExportResignedIpa/SendApp operations                                 | Optional retained IPA, then AFC IPA bytes or app-directory upload                                                             |
| Metadata/cleanup          | cache-signing-cert, cache-resigned-metadata, clean-staged operations | Persist support artifacts and remove staged app on successful pipeline progression                                            |

Verification can be globally disabled and individual checks have switches. Bundle verification contains a narrow
explicit identifier compatibility exception. Hash and size checks depend on `context.appVersion` and `context.ipaURL`;
an imported bundle without source-version metadata takes an earlier return. Do not describe this as universal IPA
cryptographic authenticity verification. Permissions checking for v2+ sources compares entitlements/privacy descriptions
and can prompt through handlers. [E18]

Failure can occur after original-cache creation but before signing/device completion. Ordered cleanup steps at the end
are not a general rollback for all prior file, Apple-service or device effects. Some helpers use `defer` for their own
temporary downloads/artifacts; byStore should make staging ownership and abandoned-operation cleanup
explicit. [E18] [E20] [E21]

## 13. SideSign integration contract

SideStore imports SideSign broadly and continues using `ALT*` model names (`ALTApplication`, `ALTTeam`,
`ALTCertificate`, `ALTProvisioningProfile`, `ALTSigner`). The integration is a current Swift package dependency; the
names should not be read as proof that an additional AltSign framework or external AltStore Core package is
needed. [E01] [E17] [E49]

The signing call is `ResignAppOperation.resignAppBundle(at:team:certificate:profiles:)` →
`ALTSigner(team:certificate:)` → `signApp(at:provisioningProfiles:progress:)`. It passes an already staged/mutated app
directory, team, a key-bearing certificate and authorized provisioning-profile array. The output is the same signed
bundle directory; IPA packaging is separately owned by SideStore. Errors propagate to the operation and group
result. [E16] [E17]

The detailed [SideSign source audit](SIDESIGN.md) traces the public APIs, implementation and
[complete SideStore usage inventory](SIDESIGN.md#22-exactly-how-official-sidestore-uses-sidesign).
SideStore owns session/identity retention, profile and identifier policy, staging/plist changes and device handoff.
SideSign owns the portal request/parsing and profile-entitlement preparation façades; CodeSignKit owns the delegated
binary/CMS/resource signing. SideStore's post-sign model reparse establishes parseability, not independent signature
verification. The normal profile-only refresh path does not call the local signer or create an IPA.

```mermaid
sequenceDiagram
    participant Op as ResignAppOperation
    participant SS as SideSign AppBundleSigner
    participant FS as Staged app files
    participant CS as CodeSignKit CodeSigner
    Op ->> FS: prepare bundle IDs, plist, extensions
    Op ->> SS: app URL, team, key store, profiles
    SS ->> SS: choose profile and filter entitlements per bundle
    SS ->> FS: embed mobileprovision for app and extensions
    SS ->> SS: export key store as PKCS12 bytes
    SS ->> CS: sign app tree with entitlement provider
    CS -->> SS: success or signing error
    SS -->> Op: signed directory or throw
```

`AppBundleSigner.signApp` parses the app bundle, maps profiles by bundle ID with a first-profile fallback, prepares XML
entitlements and writes `embedded.mobileprovision` for the main app and each extension. Its entitlement provider
classifies main bundle/executable, app-extension bundle/executable, frameworks and dylibs. Extension matching takes
precedence over framework/dylib matching: code inside a matched direct extension subtree can receive its extension XML,
including nested frameworks/dylibs. Other framework/dylib matches receive empty XML; remaining app descendants can
receive main XML. CodeSignKit owns lower-level Mach-O/resource signing. See the
[exact routing rules](SIDESIGN.md#112-ordered-path-routing). [E17]

The fallback profile-selection rule is not equivalent to verifying every extension's authorization. Bundle/profile
correspondence, key matching and compatibility of every entitlement must remain explicit validation concerns for a new
adapter. The [SideSign audit](SIDESIGN.md#21-security-and-assurance-boundaries) records current profile/P12/archive
limitations; complete delegated algorithm/crypto verification remains in the future CodeSignKit and dependency audits.

## 14. Device pairing

`PairingFileManager` owns pairing files in the app's Documents directory, with separate Lockdown and Remote Pairing
filenames from `AppConstants.Pairing`. It stores selected/preferred protocol in UserDefaults, not the complete record in
defaults. Imported URLs use security-scoped resource access, read data as UTF-8/Latin-1 text, parse, save atomically and
update the persisted protocol. The save path can remove the previous protocol file before writing the new
content. [E23] [E48]

The common parser decodes a property list and identifies a protocol by required-key presence. Lockdown keys include
host/root/device certificates, host/root private keys, HostID, SystemBUID, UDID, Wi-Fi address and EscrowBag. Remote
Pairing requires `private_key`, `public_key`, `identifier`. If both key sets match without a preference, parsing throws
ambiguity; unknown/incomplete files fail. Presence validation is not comprehensive type, cryptographic, device-match or
trust validation: several property casts remain optional or default to empty strings. [E26]

| Pairing state                  | Evidence required                                                                                              | Source boundary                                                      |
|--------------------------------|----------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------|
| File exists                    | Filesystem existence                                                                                           | `hasPairingFile`                                                     |
| Record structurally recognized | Plist parses and protocol-required keys present                                                                | `PairingFileParser.parse/validatePairingFile`                        |
| Record selected                | Preferred/persisted protocol resolves a nonempty file                                                          | `fetchPairingFile`                                                   |
| Record loaded                  | Gateway start accepts pairing content and tracks protocol                                                      | `minimuxerStart`, gateway `start`                                    |
| Device matches/trust works     | Required proof: authenticated live identity matches the selected device; not guaranteed uniformly by fetchUDID | Gateway/session handshake plus explicit expected-identity comparison |
| Operation service usable       | Requested AFC/misagent/install service succeeds                                                                | Readiness plus actual operation result                               |

`AppBootManager` fetches the persisted file and calls `startMinimuxer`; `minimuxerStart` binds connection configuration
then calls `minimuxer.core.start(pairingFile:mountPath:preferred:)`. The gateway parses/loads the record. The exact
import-to-stack transition is here, not simply creation of the Documents file. [E04] [E23] [E24] [E25]

The [Minimuxer source follow-up](MINIMUXER.md#9-gateway-implementations-and-compatibility-matrix) found that
`forceLive` bypasses SideStore's Keychain cache only. IDevice requires a nonempty live query, but libimobiledevice can
return the pairing record's cached UDID after a live query fails. Neither core path independently enforces an expected
target-identity comparison. A successful fetch therefore does not establish identical trust guarantees across backends.

```mermaid
sequenceDiagram
    participant User
    participant PF as PairingFileManager
    participant Boot as AppBootManager
    participant MM as Minimuxer
    participant GW as Selected gateway
    participant Device as Device service
    User ->> PF: import pairing record
    PF ->> PF: parse protocol, save file and selection
    Boot ->> PF: fetchPairingFile
    PF -->> Boot: selected record content
    Boot ->> MM: start with content and preferred protocol
    MM ->> GW: parse and load identity
    Boot ->> MM: fetchUDID forceLive
    GW ->> Device: paired session and identity request
    Device -->> GW: identity or trust/connection failure
```

Wireless pairing types/UI and gateway start/trigger methods are present. Their mere existence does not establish that
all iOS/protocol/device states can originate a usable record entirely on the same untrusted iPhone. The
byServer-generated/imported pairing bootstrap remains the conservative byStore integration path pending a separate
protocol/device audit. No pairing record was generated, replaced or reset in this task. [E24] [E28]

## 15. Minimuxer integration

The app-level wrapper holds a global Minimuxer instance and backend/port/timeout caches.
`syncMinimuxerBackendFromUserDefaults` chooses the configured backend, falling back to `.idevice`, resolves a valid port
override or previous discovery/default and updates `MinimuxerParams`. `ConnectionConfig` supplies localVPN versus
remoteServer, peer address, server and WireGuard settings through the adapter. [E24] [E48]

`MinimuxerImpl.start` rejects an unconfigured connection mode, starts network observation, records mount path/preferred
protocol in actor state, starts the gateway, and—if the gateway requires usbmuxd—retargets the client and starts its
fake network usbmuxd proxy server. Only then does it mark status started. “Started” is weaker than service
readiness. [E25]

`isReady` checks loaded pairing, start status, optional Wi-Fi satisfaction, connection mode, tunnel availability,
endpoint resolution, TCP reachability, a backend UDID fetch and required usbmuxd listener. The lib backend may return a
cached identity as described above. In localVPN mode it requires a `utun`;
for Lockdown on the source's iOS 26.4+ branch it additionally checks IKEv2/IPsec availability. RemoteServer bypasses the
local tunnel requirement but still needs a reachable configured endpoint. Optional DDI mounting is a separate check and
should not be required conceptually for ordinary IPA/profile installation. [E25]

`runWithChecks` maps errors and task priority; it does not automatically call `isReady` for each mutation. Core stop
does not stop the network observer, EMProxy or wireless pairing; replacing the gateway does not stop/load the old/new
gateway as one transaction. See the [lifecycle and concurrency audit](MINIMUXER.md#16-concurrency-and-lifecycle-safety)
for classified limits and native-handle ownership findings. “Started” remains distinct from authentication/service
readiness.

```mermaid
sequenceDiagram
    participant App as SideStore wrapper
    participant MM as MinimuxerImpl
    participant Net as Network observer and endpoint
    participant GW as DeviceGateway
    App ->> MM: start pairing content and configuration
    MM ->> Net: start observers and resolve connection mode
    MM ->> GW: start pairing protocol
    opt Backend requires usbmuxd
        MM ->> MM: start fake usbmuxd server and retarget client
    end
    App ->> MM: isReady network check
    MM ->> Net: tunnel, peer and TCP probe
    MM ->> GW: backend identity fetch with cache caveat
    GW -->> App: ready or typed error
```

Device wrapper functions forward `sendIpaAfc`, `sendAppBundleAfc`, `installIPA`, `installAppBundle`, profile
install/remove, app remove, profile dump and JIT/debug operations. Simulator branches explicitly no-op several device
operations; a simulator success does not validate pairing, install or refresh. [E24]

`withRemotePairingRetry` retries once only for enabled automatic retry, an RP pairing mode and a classified retriable
failure, when Bonjour resolves a **different** port. This is not an unlimited retry loop for all broken pipes or invalid
pairing. Errors from a device gateway are mapped to Minimuxer error types by `runWithChecks` and then to app-visible
errors. [E24] [E25] [E47]

Specifically, BrokenPipe text in connection/service errors becomes `invalidVPN`, which is excluded from the typed
RP port retry eligibility. That classification can also occur in remoteServer/session failures; it does not prove the
VPN caused the error. See [error mapping and retry boundaries](MINIMUXER.md#18-error-taxonomy-and-recovery-boundaries).

The Swift gateway adapters execute native calls through managed service boundaries; binaries still own important
protocol details. Stopping/reinitializing gateway/network/proxy state is different from establishing a new trusted
pairing identity. Service clients/descriptors and temporary FFI errors are freed with `defer`/cleanup functions, but
cancellation/session recovery across every FFI call was not established. [E28] [E29]

## 16. Lockdown and device services

| Verified protocol/service          | Actual usage                                                                                  | Trust, result and cleanup                                                                                                |
|------------------------------------|-----------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------|
| usbmux emulation                   | `UsbmuxdProxyServer`, backend retargeting and gateway operations                              | Makes network endpoint available to usbmux-oriented clients; not evidence of USB cable use during normal local operation |
| Lockdown                           | libimobiledevice `withLockdown` invokes `lockdownd_client_new_with_handshake`                 | Pairing identity must be accepted; client freed in `defer`                                                               |
| Service startup                    | `withService` calls `lockdownd_start_service`, creates requested client                       | Descriptor/client freed on all scoped exits; startup/client failures throw                                               |
| AFC                                | IPA or directory upload and file operations                                                   | Upload is separate from installation; staged paths must match subsequent install command                                 |
| Installation Proxy                 | `syncInstallIpa` / `syncInstallAppBundle`, app remove                                         | Installs from PublicStaging; return/error/result interpreted by backend                                                  |
| misagent / remote profile shim     | `installProvisioningProfile`, remove/dump                                                     | Implements profile-only refresh; RP path uses RSD service framing                                                        |
| House Arrest                       | IDevice container file access/wipe; lib wipe only vends and its AFC file APIs use general AFC | Backend scopes differ; not needed for baseline install/refresh                                                           |
| mobile_image_mounter / debugserver | DDI/JIT/debug features                                                                        | Separate developer-service prerequisites and compatibility limits                                                        |
| heartbeat                          | Gateway/helper implementation exists; no core/public start call found at this pin             | Not evidence of an active boot keepalive or protection against suspension                                                |
| Remote Pairing / RSD               | Alternative paired tunnel/service discovery and connections                                   | Different record/protocol and dynamic port handling; should not be treated as an ordinary Lockdown record                |

The `DeviceService` enum names `com.apple.mobile.MCInstall.shim.remote`, `com.apple.mobile.installation_proxy`,
`com.apple.mobile.house_arrest`, `com.apple.afc`, image-mounter/debugserver/heartbeat services. These are the inspected
enum values. The follow-up found that lib uses that MCInstall string even in Lockdown startup; inspected native sources
name `com.apple.misagent` for Lockdown and IDevice uses `com.apple.misagent.shim.remote` for RP. These literal
differences
require device/service-advertisement validation. Ordinary lib RP startup is blocked by its cached-UDID initialization
guard and the core proxy's required UDID field; implemented RP methods do not imply usable façade support.
[Gateway comparison](MINIMUXER.md#9-gateway-implementations-and-compatibility-matrix). [E27] [E28] [E29]

The two native backends have different staging layouts. Idevice's IPA install path is
`PublicStaging/<bundleID>/app.ipa`; libimobiledevice uses `PublicStaging/<bundleID>.ipa`. Do not share one backend's
staging-path assumption with another without its adapter. RP libimobiledevice installation sends an Install plist with
Developer package type, reads responses until `Status == Complete`, and throws on an Error field. The Lockdown branch
checks the native `instproxy_install` result. The consumed C source handles nil-callback install synchronously through a
status loop; IDevice's Rust implementation also watches completion. Both lack an overall Swift job deadline, and the UI
does not independently launch/attest the app after return. Released-binary equivalence remains unverified.
[Install trace](MINIMUXER.md#13-complete-installation-execution-trace). [E28] [E29]

The completed [IDevice source investigation](IDEVICE.md) supplies the Rust/ABI side
of these contracts: AFC upload uses per-chunk acknowledgments, Installation Proxy
requires its completion loop to reach Complete, and misagent install requires a typed
unsigned zero Status. Each profile acknowledgment is separate; no shared native batch
rollback or independent app/profile readback is provided. Connection, authenticated
identity, service startup and mutation completion remain distinct.
See [installation](IDEVICE.md#13-native-installation-and-application-management-contracts)
and [normal refresh](IDEVICE.md#14-misagent-and-normal-profile-only-refresh).

The native audit also confirms nonuniform provider failure ownership, optional legacy
debug consumed-handle defects and incomplete Lockdown/RP peer-authentication checks.
These are [classified source findings](IDEVICE.md#20-security-findings-evidence-and-severity),
not binary/runtime certification. [BrokenPipe](IDEVICE.md#19-brokenpipe-end-to-end-investigation-and-decision-tree)
can arise at several native session I/O/TLS phases; its conversion to invalidVPN does
not establish a routing cause. byStore's proposed owner/state model and unexecuted
device validation matrix are in [IDevice §§23–24](IDEVICE.md#23-proposed-bystore-integration-architecture).

## 17. VPN and LocalDevVPN

### What SideStore actually does

**Verified:** LocalDevVPN is separately installed. Onboarding queries its URL scheme, opens
`localdevvpn://enable?scheme=sidestore`, and observes interface/peer reachability. There is no embedded packet-tunnel
target or Network Extension import/entitlement in the inspected SideStore integration. Optional in-app EMProxy is a
WireGuard compatibility component rather than the iOS VPN provider. Its audited data path is a UDP WireGuard endpoint
that reflects IPv4 address fields; the source does not establish direct device-service forwarding. [E01] [E05] [E25]
[E30] [EMPROXY.md §§6–8](EMPROXY.md#6-emproxy-functional-architecture)

```mermaid
flowchart LR
    UI[SideStore onboarding] -->|URL scheme| LD[Separate LocalDevVPN app]
    LD --> VPN[iOS VPN interface]
    MM[Minimuxer device client] -->|peer IP and service port| VPN
    VPN --> Device[On-device paired services]
    WG[Alternative WireGuard client] -->|Encrypted WireGuard UDP| EMP[Optional EMProxy UDP endpoint<br/>IPv4 address reflector]
    EMP -->|Reply to datagram sender after address reflection| WG
```

The canonical local address family visible in onboarding is `10.7.*`, with peer fallback `10.7.0.1`. ConnectionConfig
deliberately allows automatic peer discovery and overrides; these are defaults, not an immutable protocol requirement.
Minimuxer constants include Lockdown TCP `62078`, fake usbmuxd `27015`, and EMProxy WireGuard UDP/default `51820`; RP
uses discovery/override rather than an assumed fixed Lockdown port. [E05] [E24] [E26] [E27] [E48]

A `utun` check can identify some tunnel, not prove the desired provider is installed, active, routing correctly or
trusted. Onboarding's `10.7.*` heuristic is weaker than `MinimuxerImpl.isReady`, which probes the endpoint and fetches
the backend UDID (with lib's cached fallback). Conversely, the source's `iOS 26.4` IKEv2/IPsec requirement is a coded
compatibility condition; this audit did not validate that OS claim on a device. [E05] [E25]

The pinned AltSideStore onboarding also requests `scheme=sidestore`, but its `AltStore/Info.plist` registers `bystore`
as its app scheme. LocalDevVPN returns to the requested scheme after a fixed one-second delay, so this copied callback
does not target AltSideStore; a manual return can still trigger its foreground check. See
the [LocalDevVPN source audit](LOCALDEVVPN.md#12-altsidestore-comparison) for exact pinned source ranges and runtime
limits.

The follow-up traced IPv4-only utun candidate selection; a manual override still depends on successful automatic
interface selection. The pinned LocalDevVPN implements a packet tunnel, which does not itself establish satisfaction
of that ipsec guard. The fake usbmux server supplies metadata rather than general stream forwarding; its source has
no explicit loopback host binding and returns raw pairing bytes without request authentication. Actual network
exposure is untested. [Transport](MINIMUXER.md#11-vpn-and-transport-architecture),
[proxy security boundary](MINIMUXER.md#12-usbmuxd-metadata-proxy-behavior).

### Embedded VPN feasibility background

**byStore decision (2026-11-05):** use a separately installed external VPN provider, with LocalDevVPN as the documented
SideStore-compatible route. No embedded Network Extension target/provider is planned. The feasibility findings and
matrix below are retained as technical background; they are not a proposal or implementation requirement for byStore.
This decision does not establish compatibility for every device/OS combination, so the external route still requires
real-device validation. [E05] [E25]

Limited authoritative external inspection used [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) at HEAD
`af3fd697803ada4ac2b8d518358f5ab0a534844c`, read remotely without cloning:

- `LocalDevVPN/LocalDevVPN.entitlements` declares `com.apple.developer.networking.vpn.api = allow-vpn` and Network
  Extension `packet-tunnel-provider`.
- `TunnelProv/TunnelProv.entitlements` declares `packet-tunnel-provider`.
- `TunnelProv/PacketTunnelProvider.swift` subclasses `NEPacketTunnelProvider`, configures IPv4 routes/settings and
  reads/writes packets.
- `LocalDevVPN.xcodeproj/project.pbxproj` has application and `TunnelProv.appex` targets.

These are current external-source findings, not proof that the pinned SideStore revision embeds or versions that
provider. [Pinned app entitlements](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LocalDevVPN/LocalDevVPN.entitlements), [pinned provider](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/TunnelProv/PacketTunnelProvider.swift).

| Question                                                         | Evidence status / conclusion                                                                                                                                                         | Required follow-up                                                                                       |
|------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------|
| Can an entitled app contain a packet tunnel extension?           | **Verified platform/source pattern:** separate extension target and Network Extension entitlement exist                                                                              | Complete provisioning/extension lifecycle design                                                         |
| Does SideStore already demonstrate an embedded provider?         | **Not found:** inspected targets/entitlements and source use the external app                                                                                                        | Do not assume a ready-to-copy integrated implementation                                                  |
| Can a free Personal Team obtain required VPN entitlements?       | **Not established; standard provisioning blocked by published capability availability:** Apple marks Network Extensions and Personal VPN for paid ADP/ADEP, not free Apple Developer | Confirm any claimed exception using actual issued profile plus real-device test; no exception is assumed |
| Does avoiding App Store review bypass entitlement authorization? | **No supported basis:** distribution/review choice does not create a provisioning grant                                                                                              | Design against issued entitlements, not edited entitlements files                                        |
| Does App Group communication make embedding possible?            | **Inferred design option only:** provider/app could coordinate with matching group grants                                                                                            | Both targets' signed profiles, schema, ownership and IPC contract must be validated                      |
| Will a packet tunnel satisfy every Lockdown/RP/iOS mode?         | **Unverified:** current Minimuxer has an IKEv2/IPsec-specific branch                                                                                                                 | OS/protocol/provider compatibility matrix                                                                |
| Are persistence/activation/background behavior solved?           | **Unverified for byStore:** need system VPN preference lifecycle, user authorization, reconnection and extension process tests                                                       | Reboot, lock, reconnect, self-update and suspended-host tests                                            |
| Baseline fallback                                                | **Verified SideStore integration:** external LocalDevVPN and its URL scheme/route checks                                                                                             | Validate the selected installed version with each supported device/OS                                    |

Apple's [capability matrix](https://developer.apple.com/help/account/reference/supported-capabilities-ios) was inspected
including its HTML yes/blank indicators, because text extraction omitted the icons.
The [Network Extensions entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension)
documents the provider entitlement family. The free-account blocker is an authoritative availability finding; it is not
a device provisioning test. The prior free-account embedded-VPN feasibility question was **not established** and is now
outside byStore's chosen product scope.

LocalDevVPN also carries a
custom [StosVPN License](https://github.com/jkcoxson/LocalDevVPN/blob/af3fd697803ada4ac2b8d518358f5ab0a534844c/LICENSE),
with attribution/derivation and branding-copy restrictions. Open source visibility and an independent repository do not
establish permission or technical capability to embed it. Detailed interpretation is deferred to its individual audit.

## 18. Complete application installation flow

The user starts from `AppViewController.downloadApp()` or My Apps IPA import. AppManager resolves an `InstallTarget` and
creates a UI pipeline handler/background context. `.install(app)` goes through `PipelineRunner.performSingleOperation`/
`perform`, which rejects duplicate active progress, begins a UIKit background assertion, configures the idle timer,
checks Minimuxer readiness and performs SideStore identity preflight before per-app steps.
Authentication/team/device/certificate setup is a prerequisite supplied by account/setup flows; installation does not
silently perform the whole interactive sign-in sequence on every call. [E19] [E20] [E41]

The verified `.install`, `.update` and `.reinstall` step order is:

1. `downloadApp` — resolve remote/local/cached acquisition and target bundle.
2. `verifyApp` — apply enabled source/bundle/OS/permission validation.
3. `cacheApp` — preserve original app payload for future operations.
4. `stageApp` — create working copy.
5. `userCustomization` — collect/apply selected custom signing/bundle choices.
6. `updateAppCertificate` — resolve per-app/custom profile and matching signer override.
7. `verifyCertificate` — validate the selected signer for signing mode.
8. `changeAppIcon` and `removeAppExtensions` — adjust staged content.
9. `fetchProvisioningProfiles` — prepare main/extension App IDs, features/groups and profiles.
10. `prepareAppExtensionBundleIDs` — map extension IDs for the target identity.
11. `embedSigningCert` — embed PKCS#12 or DER support artifact.
12. `resignApp` — mutate bundle metadata, embed profiles and sign through SideSign/CodeSignKit.
13. `createIPA` and `exportResignedIPA` — conditional package/export.
14. `sendApp` — AFC upload of IPA bytes or signed app bundle.
15. `installApp` — device installation and installed-record handling.
16. `cacheSigningCert`, `cacheResignedMetadata`, `cleanStagedApp` — successful-path support/cache cleanup.

The numeric weights in `PipelineStepDefinition` drive progress UI, not timing guarantees. IPA mode is enabled by the
registered `preferResignedIPA` default in this revision, although the app-bundle path remains
implemented. [E18] [E20] [E21] [E48]

```mermaid
sequenceDiagram
    participant User
    participant UI as App page or My Apps
    participant AM as AppManager and PipelineRunner
    participant FS as Download cache and staged files
    participant Portal as DeveloperPortalProxy and Apple
    participant Sign as SideSign and CodeSignKit
    participant MM as Minimuxer gateway
    participant Device as Paired iOS services
    participant DB as Core Data
    User ->> UI: install selected app or imported IPA
    UI ->> AM: install target and presenting controller
    AM ->> MM: readiness check
    MM ->> Device: probe and live paired identity
    AM ->> AM: preflight and allocate operation context
    AM ->> FS: acquire, validate, cache and stage app
    AM ->> AM: customize and select usable signing identity
    AM ->> Portal: check certificate and prepare App IDs and App Groups
    Portal -->> AM: main and extension provisioning profiles
    AM ->> FS: rewrite metadata, extension IDs and identity artifact
    AM ->> Sign: sign staged app with identity and profiles
    Sign -->> AM: signed bundle
    opt IPA or export mode
        AM ->> FS: package signed IPA
    end
    AM ->> MM: transfer IPA or app directory
    MM ->> Device: AFC upload to backend staging path
    AM ->> DB: prepare installed app and extension records
    AM ->> MM: install staged package
    MM ->> Device: Installation Proxy request
    Device -->> MM: backend completion or error
    MM -->> AM: result
    AM ->> DB: save result and publish widget snapshot
    AM ->> FS: successful-path caches and cleanup
    AM -->> UI: per-app result and progress completion
```

### Device transfer, installation result and persistence

`SendAppOperation` optionally turns cellular data off via configured Shortcuts, then sends mapped IPA bytes with
`sendIpaAfc` or a directory with `sendAppBundleAfc`. It restores cellular mode on its error path; successful restoration
is continued by install/outer runner. This is an optional route workaround, not a private API that freely changes
cellular state. [E21] [E48]

`InstallAppOperation.execute` requires a target certificate, signed bundle and profiles, checks embedded-profile
presence outside the simulator and uses `defer` to remove a refreshed IPA. It gets the authenticated team and prepares
Core Data records/extensions/active status inside the background context **before** the device install call. It
distinguishes a different SideStore bundle/container, self-reinstall and SideBackup helper installation. A different
identity is not written as the current container's self record. [E21]

After native installation returns, ordinary app records receive `refreshedDate = Date()`.
`PipelineRunner.performOperation` attempts to save the database, then records group success and publishes widget data. A
save error is logged and swallowed before that success result. Thus “installation succeeded” and “local metadata durably
saved” are distinct outcomes despite a shared UI result. There is no independent post-install app launch/attestation in
this chain; backend completion is the main result evidence. [E20] [E21]

Self-reinstall writes `StagedSelfReinstall.json` into the App Group with serialized InstalledApp relationships and prior
bundle path. It stops background keepalive services, requests limited background time and later suspends to Home so iOS
can replace the running application. On next launch, `reconcileSelfReinstallationIfNeeded` applies the staged data only
if the bundle path changed, then removes the metadata file in a `defer`. Bundle-path change is a heuristic for
successful replacement; it is not an independent signature/profile proof. [E02] [E21]

### Failure and retry semantics

A thrown step stops later steps in that app's sequential pipeline. `performOperation` clears progress, restores cellular
mode, maps/logs error and records per-app failure; cancellation is recorded as cancelled. Other apps can have
independently completed in the task group. Apple-side App ID/group/certificate changes and already transferred/installed
device artifacts are not rolled back by one Core Data transaction. Remote Pairing port rediscovery has the bounded retry
described in §15; most other recovery is user-directed retry/reinstall/sign-in. [E20] [E24] [E47]

## 19. Complete application refresh flow

### Normal foreground refresh

Manual refresh starts from My Apps single/all refresh methods; AppIntents can enter the same façade. AppManager
creates/uses a `RefreshGroup`, then PipelineRunner performs the same device-readiness/preflight gate and runs `.refresh`
per app. The installed app context restores cached app metadata through `ALTApplication(fileURL: app.fileURL)`, the last
fingerprint, profile mode and custom bundle identifier. Cached metadata remains a functional prerequisite even when no
new IPA bytes are downloaded. [E19] [E20] [E36] [E41]

`PipelineStepDefinition.refresh` contains exactly:

```text
updateAppCertificate
verifyCertificate
fetchProvisioningProfiles
cacheResignedMetadata
refreshApp
```

It has no download/stage/sign/createIPA/send/install sequence. Verify-certificate runs in verification-only mode against
the last bundle signing certificate; provisioning reuses/prepares App IDs/features/groups and asks Apple for profiles.
`RefreshAppOperation` then calls `installProvisioningProfiles` for profile data, through Minimuxer into misagent or its
remote shim. [E13] [E14] [E20] [E22]

The [Minimuxer refresh trace](MINIMUXER.md#14-complete-profile-refresh-execution-trace) distinguishes backend
acknowledgments: IDevice/native misagent requires a typed zero status, while lib's RP Swift branch can accept a missing
or incorrectly typed Status (and ordinary RP startup is blocked at this pin). No shared post-install profile/entitlement
readback proves OS acceptance, and a later failure does not roll back earlier profiles.

```mermaid
sequenceDiagram
    participant UI as My Apps or refresh intent
    participant Run as AppManager and PipelineRunner
    participant Cert as Certificate verification
    participant Apple as Developer services
    participant MM as Minimuxer gateway
    participant Device as Profile install service
    participant DB as Core Data
    UI ->> Run: refresh installed apps
    Run ->> MM: readiness and paired identity
    Run ->> Cert: resolve override and verify existing binary certificate
    Cert ->> Apple: portal certificate list or revocation infrastructure
    Cert -->> Run: valid status or typed failure
    Run ->> Apple: prepare IDs and fetch renewed profiles
    Apple -->> Run: main and extension profiles
    Run ->> Run: cache available resigned metadata
    alt ordinary refresh
        Run ->> MM: install each profile
        MM ->> Device: misagent profile install
        Device -->> Run: success or failure
        Run ->> DB: update profile creation and expiration dates
    else deferred cellular group
        Run ->> Run: collect PendingProfileBatch
        Run ->> MM: later inject grouped profile data
        MM ->> Device: sequential profile installation
        Run ->> DB: batch certificate-status save
    end
    Run -->> UI: grouped results
```

In the ordinary path, successful injection updates the main InstalledApp from `profiles.values.first!`, applies
`targetCertStatus`, and updates extensions by bundle ID. `InstalledApp.update(provisioningProfile:)` sets refreshed and
expiration dates from profile creation/expiration, not a hardcoded extra seven days at refresh time. The arbitrary first
dictionary value for the main app is a source-level mapping risk when multiple profiles differ; this audit does not
assert a reproduced failure. [E22] [E36]

`cacheResignedMetadata` is ordered before `refreshApp`, but it returns early if no `resignedAppBundle` is in context and
skips self metadata. It should not be described as proof that every normal refresh re-caches a newly signed
bundle. [E18] [E20]

### Deferred cellular refresh

When there are at least two operations and cellular mode is active, per-app `RefreshAppOperation` adds a
`PendingProfileBatch` and returns without injection or ordinary `updateInstalledApp`. After the per-app task group, the
runner executes `InjectBatchProfilesOperation`, turning data off once and injecting batches sequentially. The batch code
saves certificate status and invokes completion progress but contains no equivalent ordinary profile-date update. It
also has no local `defer`/catch around turning data back on; an exception can leave that trailing call unexecuted. These
are concrete review/test targets, not demonstrated bugs. Group success can have been recorded before batch injection;
byStore should represent preparation and device commit separately. [E20] [E22]

### Conditions and failures

| Condition / failure                          | Exact architectural consequence                                                                                                                                                                                                                                                         |
|----------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| VPN absent/wrong route                       | Outer readiness fails before profile provisioning/injection in localVPN mode; onboarding's weaker heuristic is insufficient                                                                                                                                                             |
| Pairing missing/invalid/unaccepted           | Parse/start/readiness/live identity/service call fails at different boundaries; a file's existence is not enough                                                                                                                                                                        |
| Token missing/expired                        | Session reconstruction needs DSID/token; Apple may reject stored credentials; no perpetual automatic renewal is established                                                                                                                                                             |
| Certificate expired/revoked                  | VerifyCertificate throws; normal refresh does not automatically switch to full resign/reinstall                                                                                                                                                                                         |
| Private key missing                          | Profile-only refresh does not directly cryptographically sign a bundle and can conceptually proceed while the existing authorized certificate/profile remains usable; full sign/reinstall or identity replacement needs the matching private key. Runtime edge cases require validation |
| Profile provisioning rejected                | API error prevents that app's subsequent injection; prior Apple-side changes may remain                                                                                                                                                                                                 |
| One of several profiles fails                | Already injected profiles remain; no compensating rollback was found in the operation                                                                                                                                                                                                   |
| Cached app metadata missing                  | Context may not resolve a target app; the normal refresh pipeline has no download step to repair it automatically                                                                                                                                                                       |
| Device installation fails during full resign | This concerns the separate full pipeline; cached/portal/file effects may already exist                                                                                                                                                                                                  |
| App suspended or killed                      | Async/FFI work is not a durable restartable job; completion and state reconciliation are unverified                                                                                                                                                                                     |
| Database save fails                          | Device action may have succeeded while local persistence fails; outer runner logs and can still report success                                                                                                                                                                          |

**Why a computer is not normally required:** the phone has cached app metadata, a usable Apple session/anisette route
and paired device-service client; profiles are fetched from Apple and installed directly on the same device through the
local route. That claim concerns the architecture's capability, not all failure/recovery states. An expired/invalid host
app, lost pairing trust or lost signing identity can require external recovery/bootstrap. [E06] [E14] [E24] [E25]

### Automatic/background refresh

Background refresh reuses the same profile workflow, but app selection and available execution time differ.
`InstalledApp.fetchAppsForBackgroundRefresh` selects active/eligible records last refreshed more than six hours ago,
sorts by expiry and handles SideStore's own record separately. It is a selection predicate, not a guarantee of a
six-hour scheduler. `BackgroundRefreshAppsOperation` filters reported running apps, optionally starts EMProxy, calls
AppManager.refresh without a presenting controller, emits completion notifications and records refresh
attempts. [E36] [E39]

## 20. Background execution

`Info.plist` declares audio, fetch, location, remote-notification and processing background modes. The examined
application integration uses application/scene callbacks, UIKit background assertions, refresh intents and optional
audio/location support. A search found no app `BGTaskScheduler` registration/submission path and no
background-configuration URLSession in the inspected app/submodules. Rewriting a third-party app's
`BGTaskSchedulerPermittedIdentifiers` during signing does not mean SideStore itself registers such
tasks. [E02] [E16] [E39] [E40]

PipelineRunner starts `beginBackgroundTask` around a group. Its expiration handler ends the assertion; it does not
cancel/checkpoint the group in that closure. A deferred main-actor cleanup also ends background time, clears progress
and restores idle behavior. Self-reinstall has another assertion/suspension path. Source inspection does not establish
how every race/expiration is handled while native I/O is blocked. [E20] [E21]

`BackgroundServiceManager` chooses optional audio or location support. Audio stops the location service, activates an
AVAudioSession and loops a generated quiet WAV through AVAudioPlayer; location stops audio, requests authorization and
starts location updates when authorized. Neither mechanism is a durable work queue or an unconditional entitlement to
CPU time. Interruptions, permission changes, device lock and OS policy still matter. [E39]

```mermaid
flowchart TD
    Callback[App callback or refresh intent] --> Eligible[Select eligible installed records]
    Eligible --> BG[BackgroundRefreshAppsOperation]
    BG --> Running[Filter reported running applications]
    Running --> Pipeline[Normal refresh pipeline]
    Pipeline --> Assert[UIKit limited background assertion]
    Pipeline --> Service[Optional audio or location support]
    Assert --> Expire[Expiration ends assertion]
    Pipeline --> Result[Group results and notifications]
    Expire -.-> Risk[No durable restart checkpoint established]
```

Apple documents system-controlled scheduling and limited background runtime, and recommends expiry-aware
cancellation/deferral and timely assertion completion. These platform facts constrain SideStore's implementation; they
do not prove that it uses the modern BackgroundTasks
API. [Apple background strategies](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app), [extending execution time](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time).

For byStore, foreground/manual refresh should be independently reliable before automatic refresh is promised. A future
scheduler should persist operation phase/result and reconcile after launch; it must tolerate the scheduler never
granting the desired interval. This is a design recommendation, not an implemented SideStore guarantee.

## 21. Persistence and data ownership

| Data                                        | Owner                                 | Storage / location                                                                                     | Readers / writers                                                  | Lifecycle, security and recovery                                                                                    |
|---------------------------------------------|---------------------------------------|--------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------|
| Email/password/DSID/Xcode token             | `AuthManager` + `Keychain`            | KeychainAccess service `Bundle.Info.appbundleIdentifier`, `.afterFirstUnlock`, `.synchronizable(true)` | Sign-in writes; portal session construction reads; sign-out clears | Sensitive; reads/writes often use optional/try? semantics. Presence is not token health                             |
| Active signing identity/password            | `CertificateManager`                  | Keychain PKCS#12 data/password, in-memory ActiveSigningCertificate                                     | Provisioning/import/selection and signer                           | Exportable byte archive; serial-number password convention; clear active differs from portal revoke                 |
| Imported certificate data / metadata        | CertificateManager                    | Keychain `importedCert_<serial>` plus indexed metadata/defaults                                        | Certificate UI and per-app signer lookup                           | Public DER and key-bearing archives must be distinguished                                                           |
| ADI / provider identifier                   | AnisetteConfigManager                 | Keychain `adiPb`, identifier fields                                                                    | Remote/on-device providers; reset/sign-out options                 | Reusable sensitive provisioning state; can be preserved independently of account sign-out                           |
| Account and team selection                  | DatabaseManager/AuthManager           | Core Data Account/Team active records                                                                  | Sign-in flows, developer-service operations                        | Auth caches reference active DB state; partial sign-in can leave persisted selection                                |
| Sources/apps/versions/news/permissions      | Core Data models                      | App Group Database store on iOS                                                                        | FetchSource, merge policies, UI fetched-results data sources       | Source decode/merge identity and migration matter; re-fetch is not always enough to recover installed relationships |
| Installed app/extensions/cert status/expiry | InstalledApp models                   | Same Core Data store                                                                                   | Install/refresh/verify operations, widgets/UI                      | Device success and DB save are separate; reconcile on launch                                                        |
| Pairing records                             | PairingFileManager                    | Protocol-specific files in Documents                                                                   | Import/settings, boot, native stack                                | Contains trust/private-key material. Delete/reset is a distinct operation, not a generic recovery action            |
| Pairing choice and connection settings      | UserDefaults/ConnectionConfig         | Standard defaults keys                                                                                 | Boot/settings/wrapper                                              | Protocol/port/backend/address state must remain coordinated with loaded native state                                |
| Original payload/cache                      | App cache helpers/CacheManager        | App-specific cache/shared file paths derived from InstalledApp                                         | Download/cache/stage/reinstall operations                          | Cached original and staged/resigned outputs have different mutation/security roles                                  |
| Staged signed output/IPA                    | Operation context                     | Temporary directory / optional exported output                                                         | Resign/create/send/install/cleanup                                 | Can include embedded identity artifact. Failure cleanup is not one universal rollback                               |
| Custom profiles/assignments                 | ProfileManager                        | App-managed profile files/assignment state                                                             | Profile UI, UpdateAppCertificate, FetchProvisioningProfiles        | Imported profile is not automatically valid for current team/key/device                                             |
| ODA metadata/libraries                      | OnDeviceAnisetteManager/SideSign      | Hidden provider directory under App Group or Application Support                                       | Provider download/cache/load paths                                 | Executable/provider provenance and checks must be audited separately                                                |
| Self-reinstall intent/result                | InstallApp/AppDelegate                | App Group `StagedSelfReinstall.json`                                                                   | Installer writes, next launch conditionally consumes               | Bundle-path-change heuristic; file removed after reconciliation attempt                                             |
| Widget snapshot/icons                       | WidgetDataManager                     | Shared group snapshot/cache files                                                                      | Main app writer; WidgetKit providers readers                       | Derived presentation state, not authoritative device installation state                                             |
| Logs/errors/refresh history                 | ConsoleLog/AppManager/managed history | App log files, Core Data errors/attempt records                                                        | Diagnostics, operations and background notifier                    | May contain account/device/session data; exporting requires redaction policy                                        |

`PersistentContainer.defaultDirectoryURL()` uses the App Group `Database` directory on iOS. When the group cannot be
resolved, it falls back to a temporary `MissingAppGroupContainer` directory. This fallback can conceal an
identity/entitlement configuration error from the storage path alone; byStore should surface the missing group
explicitly. tvOS uses caches. [E35]

```mermaid
flowchart LR
    Auth[AuthManager] --> Key[Keychain credentials and ADI]
    Cert[CertificateManager] --> Key
    PF[PairingFileManager] --> Doc[Documents pairing files]
    Ops[Install and refresh operations] --> DB[Core Data App Group Database]
    Ops --> Cache[Original cache and temporary staged apps]
    Settings[Settings and ConnectionConfig] --> Defaults[UserDefaults]
    Ops --> Staged[StagedSelfReinstall JSON]
    DB --> Writer[WidgetDataManager]
    Writer --> Snap[Shared snapshots and icons]
    Snap --> Widget[Widget extension]
```

Database startup/migrations are managed through PersistentContainer and custom merge/mapping policies. Core Data
contexts are passed into async workflows and used with `perform`/`performAndWait`; UI views observe
fetched-results/managed-object state. There is no transaction manager spanning Keychain, defaults, files, Apple portal
and device installation. Data deletion/recreate controls exist, but their existence is not a recommendation to use them
automatically on an unexplained failure. [E20] [E34] [E35] [E36]

## 22. Networking and external infrastructure

| Network plane                 | Implementations                                                  | Behavior established / unresolved                                                                                                     |
|-------------------------------|------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------|
| Apple Internet authentication | SideSign `Authentication.swift`                                  | SRP/GSA and 2FA callbacks; Apple tokens and anisette headers; API failures propagate                                                  |
| Apple developer authorization | DeveloperPortalProxy + SideSign request helpers                  | Team-context HTTPS service actions; status/result-code mapping; no public-API stability promise                                       |
| Anisette/ODA                  | AnisetteProvider, OnDevice manager, SideSign AnisetteDataManager | Registry/provider failover and metadata/library fetch; remote cache keyed by server+identifier                                        |
| Catalog metadata              | FetchSourceOperation                                             | Explicit reload-ignoring-local-cache and 3-second configured fetch timeout; child-context decode/validation                           |
| IPA/dependencies              | DownloadAppOperation and download delegate                       | Async URLSession download/progress/cancellation and local/cache alternatives; optional dependency acquisition is app runtime behavior |
| Certificate revocation        | OCSPValidator                                                    | Certificate-extracted OCSP route; Apple HTTP issuer/OCSP fallbacks; native/ASN.1 interpretation requires separate review              |
| Device-local transport        | Minimuxer Network/Endpoint/Gateway                               | Interface discovery, TCP probe, Lockdown/RSD/service connections; different failure class from Internet loss                          |
| Optional remote device/JIT    | ConnectionConfig, BonjourDiscovery, SideJITManager               | Configurable endpoint/port; not required for default local install/profile refresh                                                    |

SideSign constants define a 30-second remote-anisette cache, 3-second server validation timeout and 15-second
remote-request timeout. Failover iterates servers once and remembers successful selection in app defaults;
`disableAnisetteRotation` restricts that set to the selected server. The on-device provider can fetch ODA
metadata/libraries, then compute with local state. Cache readiness does not guarantee account-session or Apple-server
acceptance. [E31] [E32] [E33]

Minimuxer's default TCP probe timeout is 250 ms and onboarding uses a 200 ms probe. Bonjour discovery has separately
configured timeouts/periodic refresh. A short probe failure can mean route/port/device availability rather than invalid
pairing; the error model should preserve that distinction. [E05] [E26] [E27] [E48]

`AltStore/Info.plist` sets `NSAllowsArbitraryLoads = true`. Some issuer/OCSP and optional local-service routes are HTTP.
The source does not establish certificate pinning for every Internet client, nor end-to-end trust in user-supplied
source or anisette infrastructure. Do not infer that all transport is unencrypted; Apple GSA/developer URLs are HTTPS
and native paired sessions have their own trust mechanisms. [E01] [E10] [E13] [E29]

## 23. Source repository system

Source catalogs decode into Core Data `Source`, `StoreApp`, `AppVersion`, permissions, screenshots, release-track and
news relationships. `Source` has identity and URL normalization helpers; catalog identity is separate from its current
fetch URL. The fetch operation constructs JSONDecoder with a managed context/source URL, accepts full ISO8601 or
date-only strings and enables JSON5 parsing. Detailed decode errors retain coding paths. [E38]

`FetchSourceOperation.execute` checks existing blocked-source state, downloads data, creates a child context with
overwrite merge policy, decodes/verifies and saves the child before resolving the resulting source in its parent
context. Validation removes duplicate apps/version IDs with warnings, requires privacy permission descriptions, explicit
iPad screenshot sizes and appropriate marketplace metadata for build mode, and rejects an incoming source identifier
that unexpectedly differs from the existing source. [E38]

Installed-app update discovery and UI depend on the resulting source/version relationships, supported OS versions,
version/build identifiers and optional pledge metadata. The original IPA version may supply hashes, size and download
URL used during acquisition/verification. Source metadata remains untrusted input even though it is decoded into the
database. [E18] [E36] [E38]

For a future byStore source format, preserve semantics deliberately: stable source ID, stable app bundle identity,
unique version/build identity, version ordering, device/OS support, IPA URL, hash/size, permission disclosures and
extension information. SideStore's decoder acceptance is a useful compatibility reference, not a reason to copy all
legacy marketplace/pledge/release-track behavior. The source and permission test corpus should become independent
fixtures before claiming compatible import. **Recommendation** based on inspected schema and validators.

## 24. Application state management

| State                            | Current owner/representation                                                   | Synchronization / limitation                                                    |
|----------------------------------|--------------------------------------------------------------------------------|---------------------------------------------------------------------------------|
| Installed/active/deactivated app | InstalledApp + InstalledExtension managed records                              | Core Data and launch reconciliation; not identical to a fresh device inventory  |
| Available updates                | StoreApp/AppVersion relationships and supported-update fetches                 | Source refresh/merge updates UI; stale network metadata can lag                 |
| Refresh/signing progress         | AppManager progress maps, RefreshGroup, weighted operation context             | Per-process Progress/task results; not a durable job ledger                     |
| Account/team                     | Keychain credentials plus Core Data active account/team and AuthManager caches | Multiple stores; `isAuthenticated` is credential presence                       |
| Certificate                      | ActiveSigningCertificate + keychain caches + portal/binary certificate status  | Possession, validity and profile authorization are separate dimensions          |
| Device/pairing                   | Documents files + preferred/persisted protocol + loaded gateway state          | File/parse/load/live trust are separate states                                  |
| VPN/network                      | Network observer/interface list + ConnectionConfig + readiness result          | No authoritative NEVPNManager state for the external app; heuristics and probes |
| App profile assignment           | ProfileManager and operation overrides                                         | Overrides can alter normal provisioning/identity selection                      |
| Widget state                     | Shared derived snapshot/icons                                                  | Can be stale relative to DB/device state                                        |
| Background eligibility           | InstalledApp predicates/defaults, running-app notification response            | Eligibility does not schedule or guarantee execution                            |

Source owners: [E06] [E12] [E20] [E23] [E25] [E36] [E42] [E43]. UI state combines UIKit fetched-results controllers/data
sources, SwiftUI view state and observable models, Combine publishers and NotificationCenter/Darwin notifications. No
single global “ready” boolean reliably represents all readiness dimensions.

## 25. Error handling and recovery

| Subsystem             | Failure                                                                            | Detection                                                        | User-visible result                                                     | Recovery actually identified                                                                                                         | Source evidence                                                                 |
|-----------------------|------------------------------------------------------------------------------------|------------------------------------------------------------------|-------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------|
| Launch/database       | Store open/migration error                                                         | `DatabaseManager.start` throws                                   | Launch error UI/retry; startup task also logs                           | Launch sequence retries through handler; manual recreate controls exist                                                              | [E02] [E03] [E35]                                                               |
| Authentication        | Wrong credentials/GSA failure                                                      | SideSign typed/server errors                                     | Sign-in handler error                                                   | Credential loop retries; cancel propagates                                                                                           | [E07] [E10]                                                                     |
| Authentication        | 2FA or account repair                                                              | GSA response branch/callback                                     | Verification/repair UI                                                  | User verification or repair callback; may cancel                                                                                     | [E10]                                                                           |
| Session               | Missing DSID/token or rejected stored session                                      | AuthManager guard / Apple API error                              | Not-authenticated/operation error                                       | Interactive sign-in; no guaranteed automatic renewal scheduler found                                                                 | [E06] [E08]                                                                     |
| Anisette              | Empty provider set/provider failure                                                | Provider guards and typed errors                                 | Sign-in/operation error                                                 | Configured failover; outdatedV1Server callback is declared, but no throw site was found in pinned SideSign; no provider works → fail | [E31] [E33] [ANISSETTEKIT.md §37](ANISSETTEKIT.md#37-cross-document-correction) |
| Certificate           | Portal certificate exists but key unavailable                                      | Local signable lookup; CodeSignValidator mismatch classification | Replacement/revocation or key-loss/external-signer explanation          | Select/import key-bearing identity or issue another certificate; portal download alone cannot recover key                            | [E09] [E12] [E13]                                                               |
| Certificate           | Portal limit/revoke error                                                          | SideSign result codes                                            | Handler retry/skip/cancel/revocation selection                          | Explicit selected-revocation path; requests another only after accepted result                                                       | [E09] [E11]                                                                     |
| Certificate           | Expired/revoked signer                                                             | Portal/OCSP and status processing                                | Typed normal/custom certificate error                                   | User-directed identity repair/full resign; no automatic refresh-to-reinstall path found                                              | [E13]                                                                           |
| Provisioning          | App ID/group/profile rejected                                                      | Proxy/SideSign error                                             | App operation failure                                                   | Retry after correcting account/capability/identifier/profile; no rollback of prior portal changes                                    | [E14] [E15]                                                                     |
| Pairing import        | Invalid/incomplete/ambiguous plist                                                 | PairingFileParser                                                | Import/protocol error                                                   | Correct selection or supported record; no live trust established merely by parse                                                     | [E23] [E26]                                                                     |
| Pairing boot          | Invalid trust versus unavailable route                                             | Start/live UDID error category                                   | Pairing prompt for explicit invalid-pairing; other errors may only log  | Retry prompt/protocol mismatch flow; preserve distinct network diagnosis                                                             | [E04]                                                                           |
| VPN                   | Missing utun, incompatible IPsec branch or unreachable peer                        | Minimuxer isReady                                                | VPN/device readiness error                                              | Enable appropriate external VPN/fix route; do not reset account/key material                                                         | [E25]                                                                           |
| Lockdown/service      | Handshake/start/client creation fails                                              | Gateway return codes/FFI errors                                  | Mapped device operation error                                           | Scoped client cleanup; user retry; RP port retry only under specific conditions                                                      | [E24] [E28] [E29]                                                               |
| Broken pipe / RP port | BrokenPipe maps to invalidVPN; eligible RP reachability errors are a separate path | core error mapping / withRemotePairingRetry                      | BrokenPipe normally surfaces; eligible changed-port case can retry once | No proven root cause; preserve phase evidence; invalidVPN is excluded from typed port retry                                          | [E24]; [diagnostic trace](MINIMUXER.md#19-brokenpipe-diagnostic-investigation)  |
| IPA                   | Missing bundle, hash/size/version/permission mismatch                              | Download/VerifyApp                                               | Detailed verification error or permission decision                      | Correct source/artifact; checks can be user-disabled                                                                                 | [E18]                                                                           |
| Signing               | Missing key/profile or signer error                                                | Context guards/SideSign throws                                   | Per-app failure                                                         | Fix inputs; staged/cache retention varies by helper                                                                                  | [E16] [E17] [E20]                                                               |
| Installation          | AFC/Installation Proxy error                                                       | Backend result/status                                            | Per-app install failure                                                 | Scoped cleanup; explicit reinstall/retry; device effects may be partial                                                              | [E21] [E28] [E29]                                                               |
| Ordinary refresh      | Profile injection fails partway                                                    | misagent error                                                   | Refresh failure                                                         | Earlier installed profiles remain; no transactional rollback found                                                                   | [E22]                                                                           |
| Cellular batch        | Error after deferred preparation                                                   | Batch operation throws                                           | Group-level error propagation may differ from prepared per-app results  | Data-restoration and date-update paths need review; no local batch finally block                                                     | [E20] [E22]                                                                     |
| Persistence           | Save fails after device success                                                    | Core Data save throws                                            | Runner logs error but can still set group success                       | Later launch reconciliation exists; no guaranteed repair transaction                                                                 | [E20] [E35]                                                                     |
| Self-update           | App replaced or install interrupted                                                | Staged JSON + changed bundle path at launch                      | Restored record or discarded draft                                      | Best-effort next-launch reconciliation; not a runtime-proven self-update guarantee                                                   | [E02] [E21]                                                                     |
| Backup helper         | No callback/error/open failure                                                     | Observers and continuation guard                                 | Mapped backup/open/timed-out error                                      | Scoped observer removal and continuation completion; foreground grace sleep is 6 seconds despite 5-second log text                   | [E44]                                                                           |
| Background            | iOS suspends/expires process                                                       | Assertion callback/OS lifecycle                                  | Completion may never arrive before suspension                           | No durable checkpoint/resume established                                                                                             | [E20] [E39]                                                                     |

These are real detection/recovery boundaries, not a promise of all code paths being exhaustive. The source's error
mapping/logging includes identifiers and localized descriptions; recovery should be conditioned on error category.
Generic destructive resets would erase independent account, identity, ADI and trust state without proving the cause.
**Recommendation** from the state ownership in §21.

## 26. Security model

The app must hold secrets to act as both signer and paired host. Keychain fields include Apple credentials/tokens,
ADI/provider identity and key-bearing PKCS#12 archives; pairing Documents files contain host/root or RP key material.
App Group files include derived state and potentially certificate/signing cache artifacts. A threat model must cover
local exported files, backups, other apps sharing entitled access, diagnostic exports and arbitrary installed IPA
recipients. [E12] [E18] [E23] [E34]

Keychain is configured as after-first-unlock and synchronizable. That is an explicit confidentiality/availability
choice, not proof of device-only storage or Secure Enclave keys. `KeychainItem` often uses optional/try? access and
writes through KeychainAccess; failures can be observed later as missing state rather than always surfaced at the write
boundary. [E34]

Source-level concerns worth carrying into design decisions:

- `getPassword` uses public serial metadata for PKCS#12 and `EmbedSigningCertOperation` packages that archive with
  signed app content. Avoid assuming this protects a private key from bundle recipients. [E12] [E18]
- SideSign verbose authentication logging includes account identifiers, handshake material and token-bearing values.
  Source payload/error formatting may also include server response content. Console capture and debug verbosity controls
  therefore form a sensitive logging boundary. This audit records locations, not secret values. [E02] [E10]
- HTTP issuer/OCSP fallbacks, arbitrary-load allowance and configurable third-party providers create trust questions;
  HTTPS Apple endpoints do not make every auxiliary route equivalently authenticated. OCSP parser/response validation
  needs its own focused review. [E01] [E13]
- Verification and permission checks are configurable and can be disabled. A malicious or incomplete source can weaken
  hash/size expectations; schema decoding alone is not authenticity. [E18] [E38]
- Pairing validation primarily checks required-key presence. A byStore importer should separately validate types,
  expected device, protocol and successful live trust, with strong file protection and redacted diagnostics. [E23] [E26]
- Anisette provider libraries and native XCFrameworks are executable supply-chain inputs. Checksums/pins identify
  artifacts but licensing, provenance, expected behavior and reproducibility still require audit. [E33] [E49]
- Sign-out has selective preservation flags; portal revocation, local key deletion, pairing deletion, ADI reset, app
  cache cleanup and database recreation have different meanings and side effects. [E06] [E23] [E34] [E35]

No claim is made here that a specific secret was leaked in a running app, that a code path is exploitable, or that every
current logging switch is enabled by default. The observations identify boundaries that should be tested/reviewed before
adopting the behavior.

## 27. Configuration and identity dependencies

| Value family                          | Examples / source                                                                     | Classification                                                 | Change/migration implications                                                                                |
|---------------------------------------|---------------------------------------------------------------------------------------|----------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------|
| Product and bundle identifiers        | Build.xcconfig/target xcconfigs; `Bundle.Info` helpers                                | App identity, coordinated signing inputs                       | Rename deliberately with all profile/extension/group/cache/deep-link lookups; not blanket string replacement |
| App Group entitlement/container       | `group.$(APP_GROUP_IDENTIFIER)`, runtime `altstoreAppGroup` resolution                | Must match issued profile and signed entitlement               | Data continuity across self-update/widget/helper depends on same entitled container                          |
| Keychain service                      | `Bundle.Info.appbundleIdentifier`                                                     | Internal namespace coupled to app identity                     | New identifier selects a different service; migrating credentials needs explicit policy                      |
| Profile identifiers/team prefixes     | Fetch-profile and SideSign signer transformations                                     | Apple-authorized identity                                      | Team suffixes/application-identifier/keychain groups cannot be changed independently                         |
| URL schemes                           | `sidestore`, `sidestore-<bundleID>`, `sidebackup`; external `localdevvpn`             | Internal IPC/deep links plus external-app contract             | Coordinate callback routing and installed-app open behavior; external scheme belongs to external app         |
| Installed app UTI                     | Added by ResignAppOperation/InstalledApp helper                                       | Internal discovery convention                                  | Must align generated plist and later installed-app checks; not an Apple protocol requirement                 |
| Pairing filenames/protocol preference | AppConstants.Pairing and PairingFileManager                                           | Internal storage plus protocol selector                        | Renaming files needs migration; content keys/protocol trust are not arbitrary names                          |
| Device-service names/ports            | Lockdown `62078`, usbmuxd `27015`, AFC/misagent/install service identifiers           | Protocol/service expectations                                  | Do not rename as branding; RP dynamic port differs from Lockdown                                             |
| VPN addresses/routes                  | Default peer `10.7.0.1`, detected `utun`, override/remoteServer settings              | Configurable network convention with compatibility assumptions | Must match actual provider routing; a renamed UI value does not configure the VPN                            |
| EMProxy address/port                  | Loopback/default port `51820`                                                         | Compatibility transport configuration                          | Both external client and app proxy must agree                                                                |
| Apple service/client names            | Constants DeveloperServices/GSA URLs and Xcode auth app                               | Protocol integration values                                    | SideStore branding replacements would break interoperability; service evolution requires protocol research   |
| Source IDs and URLs                   | Source.sourceID/setSourceURL and catalog metadata                                     | Catalog identity versus location                               | Keep stable identity across location updates; validators reject changed identity                             |
| Database model name                   | AppConstants.Database.name and bundled Core Data model/mappings                       | Internal persistence/schema identity                           | Rename with migration/model loading rather than only file rename                                             |
| UserDefaults settings                 | Onboarding, provider mode, active protocol, gateway, verification, cellular shortcuts | Internal configuration                                         | Some have live in-memory/native caches; changes require coordinated rebind/restart                           |
| Staged self-install file              | `StagedSelfReinstall.json`                                                            | Internal recovery protocol                                     | Producer/consumer schema/version must remain compatible across replacement                                   |

Registered defaults include on-device anisette enabled, background refresh enabled, idevice backend and resigned-IPA
preference. These are current defaults, not universal required settings. SideStore/AltStore occurrences in source can be
historical type names, copyright, user-visible branding, App ID special cases or functional namespaces; classify each
use before changing it. [E01] [E14] [E16] [E23] [E24] [E34] [E35] [E38] [E48]

### 27.1 Functional settings inventory

The defaults below are from the pinned SideStore revision's registered defaults, accessors and initialization paths.
Stored user values may override registered defaults; getter fallbacks are identified where relevant. The last column is
byStore design guidance, not implemented behavior. Automatic management means the app can use a safe default or detect
state; manual access means the user should explicitly choose, authorize or change it. [E48] [E51]

| Area                          | SideStore default and functional effect                                                                                                                                                                                                                                                                                                                                         | Boundary or risk                                                                                                                                                                                   | byStore handling                                                                                                                                                            |
|-------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Anisette provider             | `useOnDeviceAnisette=true`; offline server-catalog mode and rotation-disable are false. The remote registry/server defaults are `https://servers.sidestore.io/servers.json` and `https://ani.sidestore.io`. Custom device/user IDs, locale, time zone, serial, routing and custom client/user-agent overrides are unset; standard client/user-agent values come from constants. | `isAnisetteOfflineMode` controls the imported server catalog, not offline Apple Account authentication. A third-party registry/provider and custom identity/header values affect account requests. | Select the built-in default and show provider state automatically. Require an explicit choice for a custom provider or identity/header override.                            |
| Sign-out retention            | `keepSigningCertsAfterLogout`, `keepAnisetteDataAfterLogout`, `keepAnisetteHeadersAfterLogout` and `keepSideSignHeadersAfterLogout` are all true.                                                                                                                                                                                                                               | Clearing the certificate/private key or ADI/header state can break later signing or authentication; persisted material is not proof of a healthy session.                                          | Preserve by default. Give the user a deliberate, clearly described clear-data action; do not reset these values as generic recovery.                                        |
| Pairing and gateway           | Gateway defaults to `idevice`; active/preferred pairing protocol are unset until discovery/import. Remote-pairing-port retry is enabled; port and probe-timeout overrides are `0` (use discovery/last or default behavior). Minimuxer backend hot-swap is disabled.                                                                                                             | A wrong manual protocol/port or a backend switch can break transport. Pairing flags represent local state, not proof of live device trust.                                                         | Discover/import and report readiness automatically. Keep manual protocol, port and backend controls in advanced user settings.                                              |
| Network route                 | `useLocalVPN=true`; tunnel-peer override is blank; remote-server fallback is `10.7.0.1`; IPv6 config acceptance and EMProxy for WireGuard are false.                                                                                                                                                                                                                            | A tunnel interface alone does not prove the route reaches the paired device. A remote fallback is a convention, not a reachable endpoint guarantee. byStore's VPN provider remains external.       | Detect route/endpoint state. The user installs and activates the external VPN and can manually select a supported route or endpoint; no embedded VPN management is planned. |
| IPA validation                | Bundle ID, iOS version, app version and checksum checks are enabled; `appVerificationDisabled=false`. File-size verification is off and `permissionCheckingDisabled=true`, so permission review is off by default.                                                                                                                                                              | Do not describe the defaults as “all checks enabled”; file-size and permission checks are disabled. Disabling verification reduces protection against malformed or unexpected IPA content.         | Keep protective checks on by default. If a check is configurable, explain the consequence and require an explicit user change.                                              |
| Signing and install           | Resigned IPA is preferred; install confirmation and clearing stored customizations on uninstall are enabled; auto-launch after install and IPA export are disabled. Plist, entitlement, App ID, icon and profile customization defaults are off; App Group auto-fix is on; extension customization and import-source modes prompt the user.                                     | Custom identifiers/entitlements affect provisioning and app behavior. Uninstall cleanup discards saved customization metadata.                                                                     | Automate the standard path. Ask before user-specific signing/customization changes, export, auto-launch or clearing saved metadata.                                         |
| Update selection              | Beta updates are off; the default beta track is `nightly`. `SemanticVersion` parsing/comparison participates in installed-app update eligibility and stable/beta release ordering.                                                                                                                                                                                              | Version comparison is functional behavior, not presentation alone. If parsing fails, `InstalledApp.updateAvailable` has a legacy comparison fallback.                                              | Compare versions automatically. Keep beta opt-in explicit and preserve the stable/beta ordering rules in any replacement.                                                   |
| Background work               | Background refresh and background service are enabled; an unset `backgroundServiceMode` reads as `.audio`.                                                                                                                                                                                                                                                                      | Preference enablement does not guarantee the OS will schedule or continue execution; audio/location approaches have battery and policy limits.                                                     | Use OS-supported scheduling and report best-effort status. Let the user opt into background modes and explain their limits.                                                 |
| Cellular refresh              | Disabled. Shortcut names default to `TurnOffData` and `TurnOnData`; configured base delays are one second.                                                                                                                                                                                                                                                                      | It relies on separately created Shortcuts and can fail if names/actions or connectivity differ.                                                                                                    | Leave disabled until the user enables it and identifies the shortcuts; do not create or run shortcuts without user action.                                                  |
| Caching and operation runtime | Response caching is enabled (`responseCachingDisabled=false`); the idle timer is disabled during pipeline work by default. App-limit bypass is off; the effective active-app cap is team-derived and Apple still enforces its own limits.                                                                                                                                       | Cache freshness is separate from authorization. Disabling local app-limit checks cannot increase an Apple-issued limit.                                                                            | Manage cache and temporary operation behavior automatically. Treat any app-limit override as a user-visible local policy choice, never as an authorization grant.           |
| Diagnostics and persistence   | Verbose operation/SideStore/SideSign/Minimuxer logging is off; log rotation is on; database recreation is off. `isDebugModeEnabled` is registered false, then set true in the same registration path under a comment calling this a temporary nightly-visibility override.                                                                                                      | Verbose logs can expose sensitive authentication or device state. Enabling database recreation can discard local records. The debug value differs from the registered default.                     | Keep routine logging low. Enable diagnostics only deliberately, redact secrets, and never recreate persistent data without an explicit user action.                         |
| State and legacy flags        | `isPairingReset` starts true and changes during pairing import/reset; `isDeviceRegistered` starts false but is persisted state. Legacy-deactivation and extension-slot behavior are derived from OS version. `freeAcctAppIdDeletion` has a declaration but no active use was found.                                                                                             | These are not user preferences or authoritative live-registration checks; the unused field must not be treated as a supported behavior.                                                            | Derive state from current operations where possible. Preserve explicit reset flows and do not use persisted flags alone as proof of pairing or Apple registration.          |

The settings table records source behavior, not byStore implementation commitments. Apply the product choices for the
new app only after its data-retention, verification, background and recovery contracts are reviewed. [E48] [E51]

## 28. Existing tests and verification strategy

The inspected source includes data-structure tests (TreeMap/LinkedHashMap and aggregate coverage), UI tests around bulk
source addition/staging/repeatability and launch/performance, SideSign model/CSR/archive roundtrip tests, and Minimuxer
EMProxy/WireGuard handshake tests. The latter include real-network assumptions and handcrafted packet/crypto helpers;
they are not a full installation/refresh acceptance suite. Source tests were inspected, not executed. [E46]

**Not found in the inspected test source:** a complete mocked Apple authentication/provisioning transport or a
comprehensive end-to-end install/profile-refresh failure-injection harness. The mock and physical-device strategy in the
table below is proposed for byStore.

The Xcode project product-target list contains only app/helper/widget; some test source files are excluded from product
membership. CI alpha/nightly scripts reference build-for-testing/test-without-building operations and simulator
destinations, while PR workflow primarily builds. Test files, Makefile targets and workflow intent do not independently
establish that every listed test is connected, passing or exercising device paths at this revision. A follow-up build
audit should inspect schemes/test plans and actual result bundles. [E01] [E45] [E46]

| Behavior                                                                                         | Suitable evidence for byStore                                                                        |
|--------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|
| Source decoding/validation, ID rewriting, pairing structure, profile/certificate matching policy | Deterministic unit fixtures with generic sanitized data                                              |
| IPA ZIP safety, entitlements, nested bundles and signing verification                            | Offline integration fixtures plus independent signature inspection; test adversarial archives        |
| Token/2FA/provider error handling                                                                | Mock transport contract tests, then deliberate manual account validation                             |
| Gateway lifecycle and native error mapping                                                       | Adapter tests plus pinned native backend contract/integration tests                                  |
| Pairing trust, route, misagent, AFC/install result, VPN reconnect                                | Physical iPhone across OS/protocol/backend combinations                                              |
| Profile-only refresh versus full resign                                                          | Physical-device test with expiry/identity change scenarios and independent state checks              |
| Background/self-reinstall/reboot recovery                                                        | Device tests with lock/suspension/termination/low-time conditions; simulator no-ops are insufficient |
| Persistence cross-store reconciliation                                                           | Failure injection around database save, partial profiles, interrupted signing and next launch        |
| byServer bootstrap                                                                               | Separate byServer/byStore artifact-and-identity contract validation, not inferred from this audit    |

No new tests or test fixtures are created by this documentation task.

## 29. Architectural limitations and technical debt

These are source-supported risks, not unmeasured claims about user-visible defect frequency.

1. **Shared state and startup coupling.** AuthManager, AppManager, certificate/profile managers, default settings,
   global Minimuxer and native configuration caches are widely accessed; launch starts persistence and device tasks
   concurrently. A module consumer needs to know hidden startup/readiness conditions. [E02] [E06] [E19] [E24]
2. **Success spans multiple durability domains.** Apple registration, file mutation, device installation/profile
   injection and Core Data save lack one transaction. The runner catches a save error and still sets operation success;
   self-update uses a next-launch path heuristic. [E20] [E21]
3. **Refresh semantic differences are easy to conceal.** Profile injection, full resign and cellular batching share
   UI/progress group machinery but have different side effects and date-update paths. The batch implementation lacks
   ordinary profile-date update and local guaranteed data restoration. [E20] [E22]
4. **Identity confidentiality is entangled with app packaging.** Exportable identity archives and public serial-based
   passwords are placed inside signed targets. This broadens the trust boundary far beyond Keychain. [E12] [E18]
5. **Heuristic identity selection.** Embedded-certificate fallback can retain a mismatched serial; custom-certificate
   classification uses subject/issuer strings. These deserve explicit validation contracts before reuse. [E09] [E12]
6. **Weakly distinguished readiness states.** Onboarding flags/interface heuristics, pair-file presence, parsed type,
   native start and authenticated live access represent different facts. AppBoot's treatment of non-invalid-pairing
   errors can obscure uncertainty. [E04] [E05] [E23] [E25]
7. **Compatibility surface is broad.** Two native backends, two pairing protocols, local/remote endpoints, WireGuard
   compatibility, custom profiles/identities, backup/JIT/tvOS and many verification switches multiply
   combinations. [E20] [E24] [E28] [E29]
8. **Dependency assurance gaps.** Branch-based package declarations, binary XCFrameworks, downloaded ODA libraries and
   incomplete license grants/notices need separate provenance work. SideSign README declares GPL-3.0 but a standalone
   LICENSE was not found in its pinned checkout. [E49] [E50]
9. **Background work is not durable.** UIKit assertions and optional keepalive behavior do not supply restart
   checkpoints; cancellation/expiry does not map cleanly to all in-flight native calls. [E20] [E39]
10. **Verification/test intent is weaker than end-to-end evidence.** Switchable IPA checks, partial tests and simulator
    no-ops leave crucial trust/signing/refresh behaviors requiring a real phone. [E18] [E24] [E46]

## 30. Reimplementation guidance for byStore

The following is **proposed architecture**, informed by the verified boundaries, rather than an implementation
commitment or legal clearance.

| SideStore subsystem                    | Recommended approach                                                              | Trade-offs and decision gate                                                                                                               |
|----------------------------------------|-----------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------|
| App shell/navigation/UI                | Implement independently                                                           | Avoid inheriting historical folder/branding/controller coupling; keep reusable product behavior concepts                                   |
| Source schema/client                   | Implement independently with intentional compatibility                            | Reuse documented semantics and fixture tests; vendor model/parser code only after license/provenance decision                              |
| Authentication/GSA                     | Wrap a chosen SideSign-compatible implementation behind an adapter, pending audit | Protocol complexity favors maintained code; isolate credentials/UI callbacks/session health and sensitive logs                             |
| Anisette/ADI                           | Separate provider adapter and secret store; further investigation                 | Support explicit remote/on-device modes; validate library provenance, emulator/artifact licensing and offline assumptions                  |
| Developer services                     | Adapter over reviewed SideSign API, with independent policy                       | Avoid copying one global portal singleton into every feature; expose account/team and issued capabilities explicitly                       |
| Certificates/private keys              | Independent ownership and validation layer; reuse audited crypto serialization    | Never equate portal record with identity; avoid distributing key material in arbitrary target IPAs; verify key/cert/profile correspondence |
| Provisioning                           | Independent policy over adapter                                                   | Model requested versus granted entitlements, App ID/group rewrites and profile/device/certificate scope                                    |
| IPA/archive/signing                    | Audited external libraries behind bounded interfaces                              | Reimplementing Mach-O/ZIP crypto is costly; sandbox/staging/resource limits and output verification belong to byStore                      |
| Pairing                                | Independent store/state machine, native protocol adapter                          | Distinguish imported/parsed/selected/loaded/live trust; preserve source records and require consent for reset                              |
| Device communication                   | Wrap Minimuxer/gateway initially, pending native/license audit                    | Define typed transport/service outcomes, protocol/backend configuration and cleanup; avoid leaking FFI into UI                             |
| VPN                                    | External LocalDevVPN baseline; integrated option requires feasibility proof       | Free-team entitlement blocker remains; external-app route health must be diagnosed separately from trust                                   |
| Install/refresh orchestration          | Implement independently                                                           | Separate profile-only refresh from full resign/install; persist preparation/device/durable-result phases                                   |
| Persistence/diagnostics                | Implement independently                                                           | Explicit secret ownership, protected files, database versioning, redaction and reconciliation instead of one cross-store ready flag        |
| Background scheduling                  | Implement independently using allowed system contracts                            | Best-effort execution, expiry-aware cancellation and durable resume/reconcile; do not promise fixed periodic refresh                       |
| Backup/JIT/tvOS/advanced customization | Omit from first baseline or isolate                                               | Useful optional capabilities with distinct attack/compatibility surface; not prerequisites for core iPhone refresh                         |
| UI libraries                           | Replace or reuse selectively                                                      | Nuke/Markdown/version helpers are product conveniences; license/performance/accessibility still need review                                |
| Build/release setup                    | Independent project/build configuration                                           | Match signed identities/entitlements and lockfiles; source availability/notice obligations apply to adopted code                           |

Initial installation through byServer is a product goal. It was not traced in this audit and byServer was not modified.
A future bootstrap contract must define the installed app identity, registered device, initial profile, usable signing
identity transfer policy, pairing material selection and secure recovery. It should not depend on implicit SideStore
filenames or embedding a public-password PKCS#12 in third-party application bundles.

## 31. Proposed byStore module boundaries

```mermaid
flowchart TD
    App[App and UI] --> Coordinator[Installation and Refresh coordinators]
    App --> Setup[Setup and readiness state]
    Coordinator --> Auth[Authentication adapter]
    Coordinator --> Provision[Provisioning policy]
    Provision --> Portal[Developer services adapter]
    Provision --> Identity[Identity vault and certificate policy]
    Coordinator --> IPA[IPA staging and validation]
    IPA --> Sign[Signing adapter]
    Sign --> Identity
    Coordinator --> Device[Device services adapter]
    Device --> Pair[Pairing store and session state]
    Device --> Route[VPN route diagnostics]
    Coordinator --> Jobs[Persistent jobs and reconciliation]
    App --> Sources[Catalogs and downloads]
    Jobs --> Storage[Persistence]
    Coordinator --> Diag[Redacted diagnostics]
```

All relationships in this diagram are **proposed**. They do not claim these modules exist in byStore or SideStore.

| Candidate module    | Responsibility                                                     | Inputs → outputs                                                             | Dependencies                                     | Owned state                                       | Error contract                                                          | Testing requirement                                                |
|---------------------|--------------------------------------------------------------------|------------------------------------------------------------------------------|--------------------------------------------------|---------------------------------------------------|-------------------------------------------------------------------------|--------------------------------------------------------------------|
| App / Setup         | UI, decisions, readiness presentation                              | User intent/status → explicit action/consent                                 | Coordinators, readiness read models              | Navigation and transient UI only                  | Cancellation distinct from failure                                      | UI tests over deterministic fake services                          |
| Authentication      | Credentials/2FA callbacks and validated session acquisition        | Account reference + secure credential access → accepted session/team context | Auth protocol adapter, anisette, secret vault    | Session expiry/renewal state                      | Missing credentials, expired/rejected, 2FA/repair, transport            | Mock protocol plus manual authorized account validation            |
| Anisette            | Provider selection, metadata/library readiness and ADI lifecycle   | Provider config + device/ADI reference → headers/update                      | Reviewed provider library, HTTP, vault/files     | Provider readiness/cache and blob version         | Provider unavailable, invalid response, provisioning/provenance failure | Recorded sanitized provider fixtures; real provisioning separately |
| DeveloperServices   | Apple-specific protocol adapter                                    | Session/team + typed request → portal object/result                          | Auth session transport                           | No global hidden active team                      | Server codes preserved and classified                                   | API contract fixtures and optional real-service suite              |
| IdentityVault       | Key generation/import/store/export policy                          | CSR/import/selection request → opaque usable identity handle                 | Audited cryptography, Keychain                   | Private keys/certificates and provenance          | Missing key, key mismatch, expired/revoked, storage failure             | Deterministic key/cert matching and secure export tests            |
| Provisioning        | Bundle/device/capability authorization policy                      | Desired identity/device/bundles → verified granted profile set               | DeveloperServices, identity metadata             | Profile assignments/version/expiry                | Unsupported grant, wrong device/team/cert, partial portal changes       | Multi-extension/team/profile fixtures                              |
| IPA                 | Acquire, inspect, validate and stage archives                      | Local/remote artifact → immutable original + staged app tree                 | Archive library, download client                 | File ownership and cleanup leases                 | Malformed archive, traversal/resource limit, metadata mismatch          | Adversarial ZIP/IPA fixtures and interruption cleanup              |
| Signing             | Sign and verify output                                             | Staged tree + identity handle + profile map → verified signed artifact       | Audited signer/crypto                            | No permanent secrets; ephemeral job lease         | Missing profile/key, invalid output, native signer failure              | Nested executable/extension/framework fixtures                     |
| Pairing             | Protected import/selection and trust-state ownership               | Imported record/protocol choice → parsed identity reference/session input    | Parser, protected file store                     | Original record/protocol and observed live trust  | Parse/type/device mismatch versus rejected trust                        | Sanitized formats, ambiguous data, wrong-device cases              |
| DeviceCommunication | AFC/install/profile operations and scoped session lifecycle        | Pairing/session/route + artifact/profile → device result                     | Reviewed Minimuxer/native adapters               | Session/connection generation and transfer stage  | Route, trust, service, transfer, install and uncertain completion       | Fake gateway contracts plus OS/backend/protocol device matrix      |
| VPN                 | External-app interaction and route health; optional provider later | Provider config/intent → route diagnostics                                   | System/network APIs, external LocalDevVPN scheme | Observed route state, not account secrets         | Not installed, inactive, incompatible route, unreachable peer           | Real-device reconnect/reboot and wrong-VPN tests                   |
| Installation        | Durable full-install orchestration                                 | Artifact + authorized context → device result + persisted record             | IPA, provisioning, signing, device, jobs         | Job phase/idempotency/result                      | Partial external effects and uncertain completion explicit              | Failure injection at every boundary + device install acceptance    |
| Refresh             | Profile-only and full-resign strategies                            | Installed state + identity/profile health → selected plan/result             | Provisioning, device, optional signing, jobs     | Per-app refresh plan/attempt                      | Needs resign versus profile injection failure versus expiry             | Certificate change/missing-key/partial-profile/device tests        |
| Persistence / Jobs  | Schema, state transitions and cross-store reconciliation           | Events/results → durable records/read models                                 | Database and protected files                     | Authoritative job/installed observations          | Save failure never silently equivalent to durable success               | Crash/restart/save-failure and migration tests                     |
| Sources             | Catalog ingestion/version eligibility/download metadata            | Source URL/ID → validated catalog model                                      | HTTP, parser, persistence                        | Source identity/version/cache                     | Untrusted/changed ID, decode, verification, network                     | Compatibility corpus and malicious source tests                    |
| Diagnostics         | Safe event/error correlation                                       | Typed events → redacted logs/support export                                  | Logging/storage policy                           | Bounded retention and opt-in export               | Redaction/export/storage failures                                       | Secret-canary and privacy tests                                    |
| Background          | Schedule opportunities and resume/reconcile                        | Eligible durable jobs → best-effort execution/report                         | System scheduler, coordinators, jobs             | Requests/last attempt, not assumed future runtime | Expired/deferred/suspended explicit                                     | Simulated expiry plus locked-device/manual evidence                |

## 32. Critical feasibility questions

| Question                                              | Assessment and evidence status                                                                                                                                                                                                                                                                                   |
|-------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Can device communication work entirely on the iPhone? | **Verified source capability:** localVPN route, pairing and Minimuxer gateway/service operations execute in the app. **Unverified runtime** for the target byStore/device/OS matrix. [E24] [E25] [E26] [E27] [E28] [E29]                                                                                         |
| Why is initial pairing necessary?                     | **Verified:** service sessions require host/RP identity material, distinct from Apple login; parser/start/handshake use it. Its mere presence is insufficient. [E23] [E26] [E29]                                                                                                                                 |
| What role does the VPN play?                          | **Verified:** enables the local network route to device endpoints; does not authorize signing or replace trust. [E05] [E25]                                                                                                                                                                                      |
| Can the VPN be integrated?                            | **Not established for the product:** a packet-tunnel pattern exists externally, but SideStore does not embed it and Apple capability authorization remains required. See §17.                                                                                                                                    |
| Can a Personal Team provision the extension?          | **Not established; standard supported capabilities exclude Network Extensions/Personal VPN for free Apple Developer accounts.** No actual issued profile/device test was performed.                                                                                                                              |
| Can a usable identity be obtained and retained?       | **Verified source capability:** local CSR/key generation, Apple certificate issuance and PKCS#12/Keychain persistence. **Unverified operational/security acceptance**; improve key matching/export policy. [E11] [E12] [E34]                                                                                     |
| Can refresh work without a computer?                  | **Verified source capability under prerequisites:** profile-only renewal calls Apple and local misagent. Broken host app/trust/identity may require external recovery. [E14] [E22]                                                                                                                               |
| Which operations require Apple servers?               | **Verified:** initial GSA auth/verification, team/device/App ID/group/certificate/profile operations and configured revocation checks. [E08] [E10] [E11] [E15]                                                                                                                                                   |
| Which require Internet?                               | **Verified integration:** Apple auth/provisioning; uncached source/IPA/provider metadata/library acquisition. Local VPN routing itself is a different plane. Cached data does not create new Apple authorizations. [E18] [E31] [E33] [E38]                                                                       |
| Which require device-local communication?             | **Verified:** live device identity, profile install/remove/dump, AFC upload, package install, app removal and optional container/JIT/DDI features in localVPN mode. Explicit remoteServer is an alternative endpoint mode. [E24] [E28] [E29]                                                                     |
| What is constrained by background execution?          | **Verified platform/source boundary:** all in-process async/native work needs actual runtime; no fixed scheduler or durable completion guarantee was established. [E20] [E39] [Apple background guidance](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app) |
| Which dependencies are SideStore-specific?            | **Verified:** SideStore façades/UI/schema conventions and local source ownership; SideSign/Minimuxer are separately packaged projects but carry policy/licensing and some SideStore conventions. Identity/service protocol strings are not interchangeable branding. [E19] [E20] [E48] [E49]                     |
| Which can be independently reused?                    | **Technically plausible, not cleared:** packages expose signing/portal/gateway APIs, but license/provenance, global configuration, error contracts and real-device compatibility must be established. [REF.md licensing/backlog](../REF.md#9-licensing-overview)                                                 |

## 33. Open questions and research backlog

| Priority | Question / risk                  | Next investigation and required evidence                                                                                                                                         |
|----------|----------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| P0       | Free-team integrated VPN blocker | LocalDevVPN/Apple provisioning audit; real issued profiles for host/provider and physical-device activation. Preserve external fallback until demonstrated                       |
| P0       | Device compatibility matrix      | Minimuxer static source audit complete; native internal/binary assurance and real-device OS/protocol/backend/local/remote matrix remain open, including the iOS 26.4 conditional |
| P0       | Signing key transfer/retention   | Define byServer bootstrap contract; cryptographically match CSR/key/cert/profile; prohibit accidental third-party IPA key distribution; test failure and recovery                |
| P0       | License/provenance               | Resolve SideSign full grant, AGPL/GPL integration, custom VPN restrictions, all binary/ODA notices and source provenance                                                         |
| P0       | Native binary internals          | Audit pinned artifact source revisions/builds, Rust crate graph, FFI ownership, TLS/paired-session authentication and install completion semantics                               |
| P0       | Anisette/ADI/Unicorn             | Provider library origin, metadata/hash validation, emulator requirements, ADI protection, network provisioning and replacement constraints                                       |
| P1       | Authentication health            | Session expiry/TTL persistence, 2FA repeated failures/account repair, password retention and redacted transport errors                                                           |
| P1       | Profile-only refresh policy      | Prove when profile replacement suffices; distinguish certificate mismatch/expiry/private-key loss; handle partial injection and independent device profile inspection            |
| P1       | Cellular batch correctness       | Verify refresh/expiration date updates, result ordering and data-restoration cleanup after every injected-profile failure                                                        |
| P1       | Identity matching edge cases     | Embedded P12 serial mismatch return, subject/issuer string custom detection, profile fallback and extension authorization                                                        |
| P1       | Persistence reconciliation       | Device success/DB failure, self-update draft deletion, missing App Group fallback, simultaneous app operations and crash recovery                                                |
| P1       | Archive/signing safety           | Adversarial IPA path/permission/symlink/size cases; nested executables, extensions/frameworks, signing-output validation                                                         |
| P1       | Background reliability           | Real-device manual/intent/background, locked screen, force quit, process expiry, VPN reconnect and reboot tests; document best-effort limits                                     |
| P2       | Optional features                | Scope backup/JIT/tvOS/news/widgets/advanced profiles separately; avoid blocking basic signing/refresh with optional readiness checks                                             |
| P2       | Test/build integration           | Verify schemes/plans and existing CI result artifacts, then establish an independent focused byStore acceptance suite                                                            |

No additional reference repositories were deliberately cloned. Semantic-tool indexing automatically resolved dependency
checkouts into generated build caches; those repository-local artifacts were removed. Four pinned upstream package
manifests/licenses and limited pinned LocalDevVPN files were read remotely to establish critical dependency/feasibility
facts; no upstream branch was updated. Future detailed documents are listed
in [REF.md §11](../REF.md#11-prioritized-dependency-audit-backlog).

## 34. Source reference index

Each source path below is relative to the official SideStore root at the recorded commit, including submodule paths at
their recorded revisions. Symbols name inspected implementations or source declarations. They are navigation anchors,
not a claim that every line in every dependency was audited.

<a id="e01"></a>

### E01 — Build targets and identity

- [AltStore.xcodeproj/project.pbxproj](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore.xcodeproj/project.pbxproj).
- [Build.xcconfig](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Build.xcconfig).
- [xcconfigs/AltStore.xcconfig](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/xcconfigs/AltStore.xcconfig).
- [xcconfigs/AltWidgetExtension.xcconfig](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/xcconfigs/AltWidgetExtension.xcconfig).
- [xcconfigs/SideBackup.xcconfig](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/xcconfigs/SideBackup.xcconfig).
- [AltStore/Info.plist](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Info.plist).
- [AltStore/AltStoreFree.entitlements](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AltStoreFree.entitlements).
- [AltStore/AltStore.entitlements](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AltStore.entitlements).
- [AltWidget/AltWidgetExtension.entitlements](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltWidget/AltWidgetExtension.entitlements).
- [SideBackup/SideBackup.entitlements](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideBackup/SideBackup.entitlements).

<a id="e02"></a>

### E02 — Application launch and self-reconciliation

- [AltStore/AppDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/AppDelegate.swift) —
  `AppDelegate`, `performBackgroundFetch`, `reconcileSelfReinstallationIfNeeded`.

<a id="e03"></a>

### E03 — Scene launch and navigation

- [AltStore/SceneDelegate.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/SceneDelegate.swift) —
  `SceneDelegate`.
- [AltStore/LaunchViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/LaunchViewController.swift) —
  `LaunchViewController`, `runLaunchSequence`, `finishLaunching`.
- [AltStore/TabBarController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/TabBarController.swift) —
  `TabBarController`.

<a id="e04"></a>

### E04 — Pairing stack boot

- [SideStore/AppBootManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppBootManager.swift) —
  `AppBootManager`, `performBootSequence`, `startMinimuxer`, `promptForPairing`.

<a id="e05"></a>

### E05 — Onboarding and external VPN

- [SideStore/Views/Onboarding/OnboardingView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Onboarding/OnboardingView.swift) —
  `OnboardingView`, `PairingFileStep`, `LocalDevVPNStep`, `AppleIDStep`, `checkStatus`, `verifyVPN`.

<a id="e06"></a>

### E06 — Account and session ownership

- [SideStore/Core/Auth/AuthManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/AuthManager.swift) —
  `AuthManager`, `getAuthenticatedSession`, `getAuthenticatedTeam`, `signOut`, `signIn`.

<a id="e07"></a>

### E07 — Sign-in orchestration

- [SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift) —
  `SignInOperation`, `authenticationLoop`, `startAuthentication`, `finalizeAuthentication`, `saveTeamAndAccount`,
  `fetchTeam`.

<a id="e08"></a>

### E08 — Apple service adapter

- [SideStore/Core/Auth/DeveloperPortalProxy.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/DeveloperPortalProxy.swift) —
  `DeveloperPortalProxy`, `DeveloperPortalProxyWithAuth`, `fetchCertificates`, `registerDevice`,
  `downloadProvisioningProfile`.

<a id="e09"></a>

### E09 — Certificate device and post-auth flows

- [SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift) —
  `resolveCertificate`, `fetchCertificate`, `requestCertificate`, `replaceCertificate`.
- [SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift) —
  `registerCurrentDevice`, `fetchDeviceUDID`.
- [SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Auth/Flows/CodeSignValidationFlow.swift) —
  `CodeSignValidationFlow`, `validateAndResignIfNeeded`.

<a id="e10"></a>

### E10 — GSA authentication and constants

- [Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Authentication.swift) —
  `authenticate`, `handle2FARequest`, `fetchAuthToken`.
- [Dependencies/SideSign/Sources/DeveloperPortal/DeveloperPortalAPI.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/DeveloperPortalAPI.swift) —
  `DeveloperPortal`.
- [Dependencies/SideSign/Sources/Constants.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Constants.swift) —
  `GrandSlam`, `URLs`, `remoteRequestTimeout`.
- [Dependencies/SideSign/Sources/Models/AuthSession.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AuthSession.swift) —
  `AuthSession`.

<a id="e11"></a>

### E11 — CSR issuance and private-key pairing

- [Dependencies/SideSign/Sources/DeveloperPortal/Certificates.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Certificates.swift) —
  `addCertificate`, `fetchCertificates`, `revokeCertificate`.
- [Dependencies/SideSign/Sources/Models/CertificateRequest.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/CertificateRequest.swift) —
  `CertificateRequest`.
- [Dependencies/SideSign/Sources/Models/KeyStore.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/KeyStore.swift) —
  `KeyStore`.
- [Dependencies/SideSign/Sources/Models/X509Certificate.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/X509Certificate.swift) —
  `X509Certificate`.

<a id="e12"></a>

### E12 — Signing identity persistence

- [SideStore/Core/Certificates/CertificateManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateManager.swift) —
  `CertificateManager`, `setActiveCertificate`, `getPassword`, `getSignableCertificate`, `loadEmbeddedCertificate`.
- [SideStore/Core/Certificates/CertificateStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CertificateStore.swift) —
  `CertificateStore`, `load`, `export`.

<a id="e13"></a>

### E13 — Certificate and running identity verification

- [SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift) —
  `VerifyCertificateOperation`, `validateCertificate`, `processValidationResult`.
- [SideStore/Core/Certificates/CodeSignValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/CodeSignValidator.swift) —
  `CodeSignValidator`, `validate`.
- [SideStore/Core/Certificates/OCSPValidator.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Certificates/OCSPValidator.swift) —
  `OCSPValidator`.

<a id="e14"></a>

### E14 — Application provisioning policy

- [SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift) —
  `FetchProvisioningProfilesOperation`, `provisionAndFetchProfile`, `registerAppID`, `updateFeatures`,
  `updateAppGroups`, `adjustedGroupIdentifier`.

<a id="e15"></a>

### E15 — SideSign portal resources

- [Dependencies/SideSign/Sources/DeveloperPortal/Profiles.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Profiles.swift) —
  `downloadProvisioningProfile`, `createProvisioningProfile`, `updateProvisioningProfile`.
- [Dependencies/SideSign/Sources/DeveloperPortal/AppIDs.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AppIDs.swift) —
  `addAppID`.
- [Dependencies/SideSign/Sources/DeveloperPortal/AppGroups.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/AppGroups.swift) —
  `addAppGroup`.
- [Dependencies/SideSign/Sources/DeveloperPortal/Devices.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Devices.swift) —
  `registerDevice`.
- [Dependencies/SideSign/Sources/DeveloperPortal/Teams.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/DeveloperPortal/Teams.swift) —
  `fetchTeams`.

<a id="e16"></a>

### E16 — Bundle mutation and signer invocation

- [SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift) —
  `ResignAppOperation`, `prepare`, `resignAppBundle`, `rewrittenTaskSchedulerIdentifiers`.
- [SideStore/Core/Operations/PipelineOperations/PrepareAppExtensionBundleIDsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PrepareAppExtensionBundleIDsOperation.swift) —
  `PrepareAppExtensionBundleIDsOperation`.

<a id="e17"></a>

### E17 — SideSign signing contract

- [Dependencies/SideSign/Sources/CodeSigning/CodeSignerAPI.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/CodeSigning/CodeSignerAPI.swift) —
  `AppBundleSigner`, `signApp`, `CodeSigner.sign`.
- [Dependencies/SideSign/Sources/Models/AppBundle.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Models/AppBundle.swift) —
  `AppBundle`.

<a id="e18"></a>

### E18 — Acquisition validation staging and caches

- [SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/DownloadAppOperation.swift) —
  `DownloadAppOperation`, `downloadIPA`, `downloadFile`, `downloadDependencies`.
- [SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift) —
  `VerifyAppOperation`, `verifyHash`, `verifyPermissions`.
- [SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/StageAppOperation.swift) —
  `StageAppOperation`.
- [SideStore/Core/Operations/PipelineOperations/CacheAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheAppOperation.swift) —
  `CacheAppOperation`.
- [SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CreateIpaOperation.swift) —
  `CreateIpaOperation`.
- [SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/EmbedSigningCertOperation.swift) —
  `EmbedSigningCertOperation`.
- [SideStore/Core/Operations/PipelineOperations/CacheResignedMetadataOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/CacheResignedMetadataOperation.swift) —
  `CacheResignedMetadataOperation`.

<a id="e19"></a>

### E19 — Public operation facade

- [AltStore/Managing Apps/AppManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManager.swift) —
  `AppManager`, `InstallTarget`, `install`, `refresh`, `backgroundRefresh`, `reconcileInstalledApps`.

<a id="e20"></a>

### E20 — Execution definitions context and results

- [SideStore/Core/Operations/OperationStepDefinition.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationStepDefinition.swift) —
  `PipelineStepDefinition`, `install`, `refresh`.
- [SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift) —
  `perform`, `performOperation`, `performPipeline`.
- [SideStore/Core/Operations/PipelineExecutor.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineExecutor.swift) —
  `executePipeline`, `executeStep`.
- [SideStore/Core/Operations/OperationContexts.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/OperationContexts.swift) —
  `InstallAppOperationContext`, `SharedPipelineContext`, `PendingProfileBatch`.
- [SideStore/Core/Operations/RefreshGroup.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/RefreshGroup.swift) —
  `RefreshGroup`.
- [SideStore/Core/Operations/AsyncOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/AsyncOperation.swift) —
  `BaseOperation`, `executePreconditionCheck`.

<a id="e21"></a>

### E21 — Transfer install and self-replacement

- [SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/SendAppOperation.swift) —
  `SendAppOperation`.
- [SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift) —
  `InstallAppOperation`, `installApp`, `handleSelfReinstallation`, `fetchOrCreateApp`, `fetchOrCreateExtensions`.

<a id="e22"></a>

### E22 — Profile refresh and deferred batch

- [SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift) —
  `RefreshAppOperation`, `updateInstalledApp`.
- [SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/InjectBatchProfilesOperation.swift) —
  `InjectBatchProfilesOperation`.
- [SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/UpdateAppCertificateOperation.swift) —
  `UpdateAppCertificateOperation`.

<a id="e23"></a>

### E23 — App-owned pairing records

- [SideStore/Core/Pairing/PairingFileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Pairing/PairingFileManager.swift) —
  `PairingFileManager`, `fetchPairingFile`, `importPairingFile`, `savePairingFile`, `resetAllPairingFiles`.

<a id="e24"></a>

### E24 — SideStore device adapter

- [SideStore/Core/DeviceApi/MinimuxerWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift) —
  `syncMinimuxerBackendFromUserDefaults`, `withRemotePairingRetry`, `minimuxerStart`, `ensureMinimuxerReady`,
  `installProvisioningProfiles`, `sendIpaAfc`, `installIPA`, `WirelessPairWrapper`.

<a id="e25"></a>

### E25 — Minimuxer orchestration and readiness

- [Dependencies/minimuxer/Sources/MinimuxerImpl.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerImpl.swift) —
  `MinimuxerImpl`, `isReady`, `start`, `runWithChecks`.
- [Dependencies/minimuxer/Sources/MinimuxerApi.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerApi.swift) —
  `Minimuxer`.
- [Dependencies/minimuxer/Sources/MinimuxerError.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/MinimuxerError.swift) —
  `MinimuxerError`.

<a id="e26"></a>

### E26 — Pairing parser and protocol constants

- [Dependencies/minimuxer/Common/PairingFile.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingFile.swift) —
  `PairingFileParser`, `LockdownPairingFile`, `RPPairingFile`, `validatePairingFile`.
- [Dependencies/minimuxer/Common/MinimuxerConstants.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/MinimuxerConstants.swift) —
  `lockdowndPort`, `usbmuxdPort`, `empServerPort`.
- [Dependencies/minimuxer/Common/PairingProtocol.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/PairingProtocol.swift) —
  `PairingProtocol`.

<a id="e27"></a>

### E27 — Network endpoint and muxer services

- [Dependencies/minimuxer/Sources/Services/NetworkObserverService.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/NetworkObserverService.swift) —
  `NetworkObserverService`.
- [Dependencies/minimuxer/Sources/Services/DeviceConnectionManager.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceConnectionManager.swift) —
  `DeviceConnectionManager`.
- [Dependencies/minimuxer/Sources/Services/DeviceEndpoint.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/DeviceEndpoint.swift) —
  `DeviceEndpoint`.
- [Dependencies/minimuxer/Sources/Services/UsbmuxdProxyServer.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/UsbmuxdProxyServer.swift) —
  `UsbmuxdProxyServer`.
- [Dependencies/minimuxer/Sources/Services/HeartbeatService.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/Services/HeartbeatService.swift) —
  `HeartbeatService`.

<a id="e28"></a>

### E28 — IDevice adapter

- [Dependencies/minimuxer/DeviceGateway/idevice/IdeviceGateway.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/idevice/IdeviceGateway.swift) —
  `IdeviceGateway`, `syncInstallProvisioningProfile`, `syncInstallIpa`, `performWithEitherService`,
  `syncStartWirelessPair`, `startHouseArrestAfc`.

<a id="e29"></a>

### E29 — libimobiledevice and RSD adapter

- [Dependencies/minimuxer/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/libimobiledevice/LibimobiledeviceGateway.swift) —
  `LibimobiledeviceGateway`, `DeviceService`, `withLockdown`, `withService`, `withRSDService`,
  `syncInstallProvisioningProfile`, `syncInstallIpa`.
- See [native installation](LIBIMOBILEDEVICE.md#14-installation-proxy),
  [Misagent/profile-only refresh](LIBIMOBILEDEVICE.md#16-misagent-and-profile-refresh),
  [Minimuxer call sites](LIBIMOBILEDEVICE.md#17-minimuxer-integration-and-cswift-call-site-inventory),
  and [RP/RSD integration blockers](LIBIMOBILEDEVICE.md#18-remote-pairing-and-rsd-integration).

<a id="e30"></a>

### E30 — EMProxy compatibility

- [SideStore/Core/DeviceApi/EMProxyWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/EMProxyWrapper.swift) —
  `startEMProxy`.
- [Dependencies/minimuxer/Sources/EMProxyImpl.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Sources/EMProxyImpl.swift) —
  `EMProxy`.

<a id="e31"></a>

### E31 — Anisette modes in app

- [SideStore/Core/Anisette/AnisetteProvider.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteProvider.swift) —
  `AnisetteProvider`, `fetchRemote`.
- [SideStore/Core/Anisette/OnDeviceAnisetteManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/OnDeviceAnisetteManager.swift) —
  `OnDeviceAnisetteManager`, `fetchAnisetteData`.

<a id="e32"></a>

### E32 — Provider selection and ADI

- [SideStore/Core/Anisette/AnisetteConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteConfigManager.swift) —
  `AnisetteConfigManager`, `anisetteAdiBlob`, `resolveDeviceIdentifier`.
- [SideStore/Core/Anisette/AnisetteServersManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteServersManager.swift) —
  `AnisetteServersManager`, `getActiveServerURLs`, `performDailySyncIfNeeded`.

<a id="e33"></a>

### E33 — SideSign provider cache and ODA

- [Dependencies/SideSign/Sources/Anisette/AnisetteDataManager.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Sources/Anisette/AnisetteDataManager.swift) —
  `AnisetteDataManager`, `fetchAnisetteData`, `fetchAnisetteDataWithFailover`, `downloadAndCacheLibs`,
  `setupFromRemote`, `ensureProviderLoaded`.

<a id="e34"></a>

### E34 — Secret persistence

- [AltStore/Core/Components/Keychain.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Components/Keychain.swift) —
  `Keychain`, `KeychainItem`, `migrateLegacyKeychainItems`, `clearSignInInfo`.

<a id="e35"></a>

### E35 — Database lifecycle and shared store

- [AltStore/Core/Model/DatabaseManager/DatabaseManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/DatabaseManager/DatabaseManager.swift) —
  `DatabaseManager`, `start`, `prepareDatabase`.
- [AltStore/Core/Model/DatabaseManager/PersistentContainer.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/DatabaseManager/PersistentContainer.swift) —
  `PersistentContainer`, `defaultDirectoryURL`, `progressivelyMigratePersistentStore`.
- [AltStore/Core/Model/AltStore.xcdatamodeld](https://github.com/SideStore/SideStore/tree/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/AltStore.xcdatamodeld).

<a id="e36"></a>

### E36 — Installed state and eligibility

- [AltStore/Core/Model/InstalledApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/InstalledApp.swift) —
  `InstalledApp`, `update`, `fetchAppsForBackgroundRefresh`.
- [AltStore/Core/Model/Team.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/Team.swift) —
  `Team`, `maximumFreeAppIDs`.

<a id="e37"></a>

### E37 — Cache and shared paths

- [SideStore/Core/Storage/CacheManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Storage/CacheManager.swift) —
  `CacheManager`, `fetchInternalApps`, `fetchResignedApps`.
- [Shared/Extensions/FileManager+SharedDirectories.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Shared/Extensions/FileManager%2BSharedDirectories.swift) —
  `altstoreSharedDirectory`, `backupDirectoryURL`.
- [AltStore/Extensions/FileManager+URLs.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Extensions/FileManager%2BURLs.swift) —
  `uniqueTemporaryURL`, `prepareTemporaryURL`.

<a id="e38"></a>

### E38 — Catalog decode and validation

- [SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift) —
  `FetchSourceOperation`, `performDecodeAndSave`, `verifySourceNotBlocked`.
- [AltStore/Core/Model/Source.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/Source.swift) —
  `Source`, `sourceID`, `setSourceURL`.
- [AltStore/Core/Model/StoreApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/StoreApp.swift) —
  `StoreApp`.
- [AltStore/Core/Model/AppVersion.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/AppVersion.swift) —
  `AppVersion`.

<a id="e39"></a>

### E39 — Background work and runtime support

- [SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift) —
  `BackgroundRefreshAppsOperation`, `startListeningForRunningApps`, `scheduleFinishedRefreshingNotification`.
- [SideStore/Core/BackgroundServices/BackgroundService.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/BackgroundServices/BackgroundService.swift) —
  `BackgroundServiceManager`.
- [SideStore/Core/BackgroundServices/BackgroundAudioService.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/BackgroundServices/BackgroundAudioService.swift) —
  `BackgroundAudioService`.
- [SideStore/Core/BackgroundServices/BackgroundLocationService.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/BackgroundServices/BackgroundLocationService.swift) —
  `BackgroundLocationService`.

<a id="e40"></a>

### E40 — Refresh intents and older background helper

- [AltStore/Components/BackgroundTaskManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Components/BackgroundTaskManager.swift) —
  `BackgroundTaskManager`, `performExtendedBackgroundTask`.
- [AltStore/Intents/App Intents/RefreshAllAppsIntent.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/App%20Intents/RefreshAllAppsIntent.swift) —
  `RefreshAllAppsIntent`.
- [AltStore/Intents/Legacy/IntentHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Intents/Legacy/IntentHandler.swift) —
  `IntentHandler`.

<a id="e41"></a>

### E41 — User install and refresh actions

- [AltStore/App Detail/AppViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/App%20Detail/AppViewController.swift) —
  `downloadApp`, `updateApp`.
- [AltStore/My Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift) —
  `refreshAllApps`, `refreshApp`, `reinstallFromCache`, `reinstallFromSource`.

<a id="e42"></a>

### E42 — Manual identity and profile tools

- [SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificatesViewModel.swift) —
  `CertificatesViewModel`, `importPrivateKey`, `makeCertificateActive`.
- [SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Certificates/CertificateExporter.swift) —
  `CertificateExporter`, `shareP12`, `sharePrivateKeyAsPEM`.
- [SideStore/Core/Profiles/ProfileManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Profiles/ProfileManager.swift) —
  `ProfileManager`, `getMatchingCertificate`, `getAssignedProfile`, `assignProfile`.

<a id="e43"></a>

### E43 — Widget data boundary

- [SideStore/Widget/WidgetData/WidgetDataManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Widget/WidgetData/WidgetDataManager.swift) —
  `WidgetDataManager`, `publishWidgetData`, `writeSnapshot`.
- [AltWidget/AltWidgetBundle.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltWidget/AltWidgetBundle.swift) —
  `AltWidgetBundle`.
- [AltWidget/Model/AppSnapshot.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltWidget/Model/AppSnapshot.swift) —
  `AppSnapshot`.

<a id="e44"></a>

### E44 — Backup helper orchestration

- [SideStore/Core/Operations/PipelineOperations/PerformBackupRestoreOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/PerformBackupRestoreOperation.swift) —
  `PerformBackupRestoreOperation`, `openAppAndObserve`.
- [SideBackup/SideBackupApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideBackup/SideBackupApp.swift) —
  `SideBackupApp`, `AppState`, `operationDidFinish`.
- [SideBackup/BackupEngine.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideBackup/BackupEngine.swift) —
  `BackupEngine`, `performBackup`, `restoreBackup`.
- [SideBackup/SideBackupAppLauncher.m](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideBackup/SideBackupAppLauncher.m).

<a id="e45"></a>

### E45 — Build and CI

- [Makefile](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Makefile).
- [scripts/ci/workflow.py](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/scripts/ci/workflow.py).
- [.github/workflows/pr.yml](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/.github/workflows/pr.yml).
- [.github/workflows/alpha.yml](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/.github/workflows/alpha.yml).
- [.github/workflows/nightly.yml](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/.github/workflows/nightly.yml).
- [.github/workflows/stable.yml](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/.github/workflows/stable.yml).

<a id="e46"></a>

### E46 — Existing test source

- [SideStore/Tests/UITests/UITests.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Tests/UITests/UITests.swift) —
  `testBulkAddRecommendedSources`, `testRepeatabilityForStagingInputSources`.
- [SideStore/Tests/UnitTests/datastructures/LinkedHashMapTests.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Tests/UnitTests/datastructures/LinkedHashMapTests.swift) —
  `testInsertionAndOrder`.
- [SideStore/Tests/UnitTests/datastructures/TreeMapTests.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Tests/UnitTests/datastructures/TreeMapTests.swift).
- [Dependencies/SideSign/Tests/SideSignTests/SideSignTests.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Tests/SideSignTests/SideSignTests.swift) —
  `certificateRequestCSRGeneration`, `archiveDeflateRoundtrip`.
- [Dependencies/minimuxer/Tests/EMProxyTests.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Tests/EMProxyTests.swift) —
  `testEMProxyWireGuardDeviceHandshake`.

<a id="e47"></a>

### E47 — Error and user-decision contracts

- [SideStore/Handlers/PipelineHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Handlers/PipelineHandler.swift) —
  `PipelineHandler`.
- [SideStore/Handlers/SignInFlowHandler.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Handlers/SignInFlowHandler.swift) —
  `SignInFlowHandler`.
- [SideStore/Core/Operations/Errors/OperationError.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/Errors/OperationError.swift) —
  `OperationError`.
- [SideStore/Core/Operations/Errors/VerificationError.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/Errors/VerificationError.swift) —
  `VerificationError`.
- [SideStore/Core/Operations/Errors/SourceError.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/Errors/SourceError.swift) —
  `SourceError`.
- [AltStore/Managing Apps/AppManagerErrors.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Managing%20Apps/AppManagerErrors.swift).

<a id="e48"></a>

### E48 — Identity defaults and route configuration

- [SideStore/AppConstants.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/AppConstants.swift) —
  `AppConstants`, `Anisette`, `Pairing`.
- [Shared/Extensions/Bundle+AltStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/Shared/Extensions/Bundle%2BAltStore.swift) —
  `appbundleIdentifier`, `altstoreAppGroup`, `certificateURL`.
- [AltStore/Core/Extensions/UserDefaults+AltStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Extensions/UserDefaults%2BAltStore.swift) —
  `registerDefaults`, `hasCompletedOnboarding`, `useOnDeviceAnisette`, `preferResignedIPA`.
- [SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift) —
  `ConnectionConfig`.
- [SideStore/Core/Shortcuts/CellularRefreshManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift) —
  `CellularRefreshManager`.

<a id="e49"></a>

### E49 — Dependency declarations and resolution

- [.gitmodules](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/.gitmodules).
- [Dependencies/SideSign/Package.swift](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Package.swift).
- [Dependencies/SideSign/Package.resolved](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/Package.resolved).
- [Dependencies/minimuxer/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Package.swift).
- [Dependencies/minimuxer/Package.resolved](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Package.resolved).
- [Dependencies/minimuxer/Common/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/Common/Package.swift).
- [Dependencies/minimuxer/DeviceGateway/Package.swift](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/DeviceGateway/Package.swift).
- [AltStore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved).

<a id="e50"></a>

### E50 — License and attribution evidence

- [LICENSE](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/LICENSE).
- [Dependencies/minimuxer/LICENSE](https://github.com/SideStore/minimuxer/blob/12be70dc2627307a16bfd2dc7a009080d5bec909/LICENSE).
- [Dependencies/SideSign/README.md](https://github.com/SideStore/SideSign/blob/752d1ef602aa792a432ffa1e71646dc1ecf7363c/README.md).

<a id="e51"></a>

### E51 — Functional settings and version-based update selection

- [AltStore/Core/Extensions/UserDefaults+AltStore.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Extensions/UserDefaults%2BAltStore.swift) —
  registered defaults, pairing/gateway settings, verification, retention, install, background, cellular, diagnostics and
  beta-track values.
- [SideStore/Core/Anisette/AnisetteConfigManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteConfigManager.swift) —
  offline-catalog mode, provider/header configuration and persistence.
- [SideStore/Core/Anisette/AnisetteServersManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Anisette/AnisetteServersManager.swift) —
  imported server catalog, remote registry and rotation state.
- [SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/Connection/ConnectionConfig.swift)
  and [SideStore/Core/DeviceApi/MinimuxerWrapper.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/DeviceApi/MinimuxerWrapper.swift) —
  local/remote route defaults, endpoint overrides and pairing-port/probe behavior.
- [SideStore/Core/Operations/PipelineRunner.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineRunner.swift) —
  idle timer and verification-mode selection.
- [SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift) —
  IPA verification switches and checks.
- [SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift)
  and [SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Views/Settings/Advanced/UserCustomizations/UserCustomizationsView.swift) —
  App Group repair and manual install/customization controls.
- [SideStore/Core/Shortcuts/CellularRefreshManager.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/SideStore/Core/Shortcuts/CellularRefreshManager.swift) —
  opt-in cellular refresh and shortcut behavior.
- [AltStore/Core/Model/InstalledApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/InstalledApp.swift) —
  `updateAvailable` version/beta comparison and legacy fallback.
- [AltStore/Core/Model/StoreApp.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/Core/Model/StoreApp.swift) —
  stable/beta catalog release ordering.
- [AltStore/My%20Apps/MyAppsViewController.swift](https://github.com/SideStore/SideStore/blob/cd260851ae99bf1fc946b123db24e89c8cd21dc6/AltStore/My%20Apps/MyAppsViewController.swift) —
  parsed semantic-version rendering in the installed-app list.
- [SemanticVersion/Package.swift](https://github.com/SwiftPackageIndex/SemanticVersion/blob/ea8eea9d89842a29af1b8e6c7677f1c86e72fa42/Package.swift) —
  pinned version-comparison dependency manifest.

[E01]: #e01
[E02]: #e02
[E03]: #e03
[E04]: #e04
[E05]: #e05
[E06]: #e06
[E07]: #e07
[E08]: #e08
[E09]: #e09
[E10]: #e10
[E11]: #e11
[E12]: #e12
[E13]: #e13
[E14]: #e14
[E15]: #e15
[E16]: #e16
[E17]: #e17
[E18]: #e18
[E19]: #e19
[E20]: #e20
[E21]: #e21
[E22]: #e22
[E23]: #e23
[E24]: #e24
[E25]: #e25
[E26]: #e26
[E27]: #e27
[E28]: #e28
[E29]: #e29
[E30]: #e30
[E31]: #e31
[E32]: #e32
[E33]: #e33
[E34]: #e34
[E35]: #e35
[E36]: #e36
[E37]: #e37
[E38]: #e38
[E39]: #e39
[E40]: #e40
[E41]: #e41
[E42]: #e42
[E43]: #e43
[E44]: #e44
[E45]: #e45
[E46]: #e46
[E47]: #e47
[E48]: #e48
[E49]: #e49
[E50]: #e50
[E51]: #e51

## Final validation record

- **Coverage:** all 34 requested architecture sections are populated; integration call chains and state boundaries are
  source-grounded. Native binary internals, complete third-party license/provenance review and runtime compatibility
  remain explicitly unverified follow-up work, not fabricated conclusions.
- **Sources:** 165 source-path entries exist at the pinned official/submodule checkouts. All 290 named symbol tokens in
  the index occur in their cited files; principal call chains were also inspected through semantic declarations/bodies.
  Fifty-one evidence groups have defined anchors. This is navigation/integration verification, not exhaustive formal
  verification of every implementation.
- **Diagrams:** 13 Mermaid diagrams in this document and three in REF.md cover runtime/dependencies, launch, onboarding,
  auth, certificate/profile flow, signing, pairing, transport/VPN, install, refresh, background, persistence and
  proposed modules. No Mermaid CLI or Node Mermaid module was available. Fence/type structure and
  node/participant/control-block syntax were reviewed manually; no renderer success is claimed.
- **Git:** reference worktrees and both pinned submodules remain clean at their original revisions; no branch or
  remote was changed. The initial audit began at `5f2b591c6c6e9684b77ca7af43e87e8324b60f7f` on `dev`; the
  documentation-only finalization is recorded in the functional-reference follow-up. The pre-existing
  `.idea/.gitignore` was preserved. Additional untracked `.idea` project metadata appeared during the session and was
  left untouched; it is not part of the documentation deliverables.
- **Isolation:** `/ref/` matches the anchored ignore rule; both requested documentation files are trackable, and
  `/docs/ref/` is not ignored. No nested reference source is staged.
- **Material tooling deviation:** semantic source queries caused automatic SwiftPM resolution and native indexing. The
  resulting new `.serena` metadata, four `.build/index-build` trees and Minimuxer `DeviceGateway/Package.resolved` were
  confirmed absent at baseline and created during this audit, then removed. No tracked source/pin was changed. Possible
  shared SwiftPM cache population was not pruned or independently audited. No application packaging build, tests,
  account/device actions or reference setup scripts were deliberately run.

The remaining feasibility gates and evidence needed to close them are listed in §33 and REF.md's dependency backlog. The
proposed byStore module design is guidance; no application implementation was created.

**Functional-reference follow-up (2026-11-05):** Added the SemanticVersion `0.4.0` source at its locked commit and
documented its update-selection role, SideStore functional defaults and the external-only byStore VPN decision. The
source index now contains 165 source-path entries and 51 evidence groups. These documentation and ignore-comment
changes are committed locally on `dev` as `docs: establish SideStore architecture and dependency references`; nothing
was pushed.
