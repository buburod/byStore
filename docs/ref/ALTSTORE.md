# AltStore heritage and architecture audit

## 1. Executive Summary

This is a static, source-grounded audit of AltStore-related architecture preserved in the pinned SideStore checkout,
followed by a direct comparison with the pinned AltSideStore checkout. It is intended to inform an independent byStore
design. It is not a runtime or production-readiness assessment.

**What the evidence establishes**

- **Verified local ancestry:** SideStore retains an older AltStore-shaped application tree and local Git history with a
  2019 “Initial Commit” authored by Riley Testut. The Account/Core Data layer appears in the locally retained history
  shortly after that. Source headers also credit Riley Testut in those older files. This is evidence of preserved
  AltStore-era code ancestry inside the local repository history.
- **Unverified exact upstream provenance:** neither pinned checkout contains a local remote/ref identifying a specific
  historical commit of altstoreio/AltStore. No exact upstream SHA, release tag, complete upstream authorship map, or
  historical license grant chain can therefore be asserted. Similarity or a filename containing “AltStore” is not
  treated as proof.
- **Verified current architecture:** the SideStore pin remains a UIKit application with SwiftUI-hosted onboarding and
  newer panels, Core Data, a manager/operation pipeline, SideSign-mediated authentication/signing, and Minimuxer device
  operations. The AltStore-era model and UI concepts survive alongside substantial SideStore-specific device and
  background work.
- **Verified model:** the current Core Data model is version 17_7 and contains 19 entities. It represents installed
  applications/extensions, source catalog records, Apple accounts, teams, App IDs, errors, refresh attempts, news, and
  Patreon-oriented records. Its catalog domain and commercial/news entities are much broader than the minimum needed
  to sign and install a user-supplied IPA.
- **Verified refresh distinction:** normal SideStore refresh uses certificate validation and renewed provisioning
  profiles, then installs profile data through the device layer. The declared refresh sequence does not include IPA
  creation, bundle signing, archive reconstruction, or app upload. Full install, update, reinstall, and resign use the
  much larger signing/reconstruction/install path.
- **Verified comparison scope:** the AltSideStore checkout is a descendant of the pinned SideStore revision, with that
  revision as the local merge base. It is not an untouched historical AltStore checkout. The comparison snapshot
  modifies product identity, source/update configuration, pairing persistence and validation, onboarding/readiness,
  signing guards, and diagnostics while retaining the model and core pipeline structure.
- **Recommendation:** byStore should create a new, smaller data model and explicit service boundaries. Retain concepts
  such as a clear installed-app record, source/app/version identity, operation progress, safe account/team selection,
  and distinct install versus profile-refresh workflows. Do not inherit the 19-entity schema, identity coupling,
  legacy migration chain, rich catalog/business features, or implicit global operation state.
- **Migration recommendation:** start with an independent database and no automatic SideStore/AltSideStore import.
  If a later product decision requires continuity, offer an explicit metadata-only import with a reviewed mapping.
  Never assume Keychain secrets, signing identities, App Group files, or device-pairing material are portable.

The detailed SideStore signing, archive, and device mechanics are covered in
[SideSign](SIDESIGN.md), [CodeSignKit](CODESIGNKIT.md), [Archives](ARCHIVES.md), [Minimuxer](MINIMUXER.md), and
[IDevice](IDEVICE.md). This document cites those references where repeating low-level audits would add little value.

## 2. Scope and Methodology

This audit uses only local, pinned source checkouts and existing documentation. The work reads source, Core Data XML,
project configuration, license files, and local Git metadata. It does not clone/fetch upstream repositories, resolve
dependencies, build, execute tests, access Apple services, or claim observed device behavior.

Evidence labels:

| Label          | Meaning                                                                                                  |
|----------------|----------------------------------------------------------------------------------------------------------|
| **Verified**   | Directly supported by inspected source/configuration or local Git metadata at a stated pin.              |
| **Inferred**   | An architectural conclusion derived from verified evidence; not itself a runtime fact.                   |
| **Unverified** | The needed source, historical provenance, environment, or execution evidence is unavailable.             |
| **Not found**  | A bounded search did not find an implementation; this is not a claim about unsearched or generated code. |

Paths under “SideStore source” refer to the pinned SideStore repository. Paths under “AltSideStore comparison” refer
to the pinned comparison checkout. Evidence ranges are repository-relative and inclusive. Git ancestry and merge-base
observations are explicitly identified as Git-metadata evidence because they have no source line range.

The audit also checked the required prior documentation: docs/REF.md, SIDESTORE.md, SIDESIGN.md, CODESIGNKIT.md,
MINIMUXER.md, IDEVICE.md, and ARCHIVES.md. Their established cryptographic, archive, and gateway findings are
cross-referenced, not restated wholesale.

## 3. Pinned Revisions

| Role                   | Checkout                             | Required revision                        | Verification            |
|------------------------|--------------------------------------|------------------------------------------|-------------------------|
| Primary application    | ref/SideStore                        | cd260851ae99bf1fc946b123db24e89c8cd21dc6 | **Verified exact HEAD** |
| Comparison application | ref/AltSideStore                     | b71105e804ee3184ed840be27d7664a327cb989e | **Verified exact HEAD** |
| SideSign dependency    | ref/SideStore/Dependencies/SideSign  | 752d1ef602aa792a432ffa1e71646dc1ecf7363c | **Verified exact HEAD** |
| Minimuxer dependency   | ref/SideStore/Dependencies/minimuxer | 12be70dc2627307a16bfd2dc7a009080d5bec909 | **Verified exact HEAD** |

All four inspected reference worktrees were clean at verification. The comparison checkout has an upstream SideStore
remote, but no historical AltStore remote was present in either checkout. No pin was changed. The SideSign and Minimuxer
interfaces below are grounded in these exact dependency revisions; see their detailed audits for full source maps.

## 4. Historical Provenance

### 4.1 Provenance classifications

| Relationship or component                                                            | Classification                                                           | Local evidence and boundary                                                                                                                                                                                                                                                           |
|--------------------------------------------------------------------------------------|--------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Older AltStore-era files in SideStore history                                        | **Verified local ancestry; upstream SHA unverified**                     | The SideStore local history contains a 2019 initial commit authored by Riley Testut, an Account/Core Data introduction shortly after, and later SideStore fork commits. Headers in older files credit Riley Testut. Git history does not identify the exact upstream source revision. |
| Account/Core Data lineage                                                            | **Verified in retained history**                                         | Account model history includes the 2019 “Switches to Core Data model objects” commit. This proves presence in the local ancestry, not that every present field or migration was in AltStore upstream.                                                                                 |
| UIKit application shell, scene lifecycle, original model/view patterns               | **Verified as retained code; exact upstream source snapshot unverified** | The current source tree and file headers preserve those structures. The local repository history is the provenance evidence; names alone are not used.                                                                                                                                |
| SideStore device gateway, pairing, VPN, device-service operations                    | **Verified SideStore-era specialization**                                | Current source imports and invokes Minimuxer/SideSign through SideStore-owned device and operation layers. These behaviors are not attributed to AltStore merely because they sit beside AltStore-named files.                                                                        |
| Pinned AltSideStore checkout                                                         | **Verified SideStore descendant**                                        | Local Git metadata shows the pinned SideStore commit is the merge base of the AltSideStore comparison checkout’s SideStore upstream/develop and develop histories. Its checked-out head is a later byStore-modified snapshot.                                                         |
| Certificate-provisioning safety additions and pairing-file hardening in AltSideStore | **Verified comparison-checkout additions**                               | The comparison source has explicit byStore modification headers and validation/atomic-write logic not present in the SideStore pin. These are not evidence of original AltStore behavior.                                                                                             |
| Independent byStore                                                                  | **No source ancestry asserted**                                          | The recommendation here is a clean independent implementation informed by concepts. This audit does not establish source reuse or a code fork in the new byStore repository.                                                                                                          |
| Exact historical altstoreio/AltStore revision and complete attribution chain         | **Unverified**                                                           | No local AltStore remote/ref or locally provable matching upstream commit was found. No upstream fetch was performed, as required.                                                                                                                                                    |

The **2019 AltStore-era provenance** statement is deliberately narrower than “the entire application comes from a known
AltStore release.” Local commit ancestry and headers establish that older source survives; they do not establish the
complete upstream revision, whether all present lines existed in that revision, or authorship of every later
contribution.

### 4.2 Heritage diagram

```mermaid
flowchart LR
    U["altstoreio/AltStore upstream<br/>exact local revision Unverified"]
    S["SideStore pinned history<br/>older Riley Testut-authored files<br/>local 2019 history retained"]
    A["AltSideStore comparison pin<br/>SideStore pin is merge base"]
    B["Independent byStore"]
    U -. historical source relationship not tied to exact SHA .-> S
    S -->|" verified local ancestry and fork history "| A
    A -. conceptual reference only with no source ancestry asserted .-> B
```

## 5. AltStore-to-SideStore Heritage Map

This map separates lineage from present behavior. “Inherited” means the local source/history supports continuity; it
does not mean the present code is unchanged.

| Area                       | What survives                                                                                       | Later changes or replacement                                                                                                                                  | byStore treatment                                                                                             |
|----------------------------|-----------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------|
| App lifecycle              | UIKit AppDelegate/SceneDelegate, storyboard-hosted navigation, app-wide boot work                   | SideStore adds pairing/device readiness, background services, widgets, database migration coordination, and newer SwiftUI surfaces.                           | Keep a small lifecycle boundary; avoid putting device operations in global launch code.                       |
| UI and persistence pattern | Core Data objects are read by UIKit data sources/controllers; model-backed app/source views persist | Current tree adds modern catalog and SideStore operations, with shared singleton managers.                                                                    | Keep clear observable state ownership; do not bind views directly to a legacy schema or global managers.      |
| Application management     | AppManager-like façade and operation abstractions                                                   | SideStore’s explicit install/resign/refresh pipelines integrate SideSign, archive helpers, Minimuxer, VPN/gateway state, and self-update handling.            | Keep use-case orchestration and progress/error contracts; implement smaller explicit workflows.               |
| Account/team records       | Account, Team, AppID model concepts and active markers survive                                      | Current authentication and portal actions are delegated to SideSign; SideStore adds device and account lifecycle handling.                                    | Keep Apple account identity separate from developer-team and paired-device identity.                          |
| Catalog                    | Source, StoreApp, versions, permissions, screenshots, news, release tracks                          | Current source protocol supports multiple catalog generations and SideStore-maintained sources; AltSideStore changes its configured catalog/update endpoints. | Catalog UI is optional to basic sideloading. Start with local import; add a narrow catalog later if required. |
| Installation               | Inspect app metadata, prepare an app bundle, sign, produce an IPA, install, and update app metadata | Device transfer/install is SideStore-specific and delegated across operation layer and Minimuxer.                                                             | Preserve distinct stages and validation, not historical implementation details.                               |
| Refresh                    | Track expiration/refreshed date and refresh status/history                                          | SideStore’s standard refresh path installs renewed profiles without re-signing/reconstructing the IPA; background attempts are best-effort.                   | Keep profile-only refresh distinct from re-sign/reinstall and disclose prerequisites.                         |
| Persistence migration      | Versioned Core Data model, explicit mapping models and custom policies                              | SideStore adds progressive temporary-store migration, mismatch/downgrade checks, App Group database storage, and reset/recovery UI.                           | Create a new schema/version path; do not promise compatibility with this legacy database.                     |
| Background work            | Refresh-attempt history and background app refresh concepts                                         | SideStore adds UIKit assertions, background fetch, notifications, App Intents, and audio/location keepalive services.                                         | Treat background execution as opportunistic and optional; no refresh guarantee.                               |
| Licensing/attribution      | Historical source headers and AGPL-3.0 license file are locally visible                             | Source lineage is mixed and later contributions are extensive. Exact upstream tag and rights chain remain unverified.                                         | Implement independently; retain required notices if any source is ever reused, subject to legal review.       |

## 6. Current Application Architecture

### 6.1 Runtime composition

**Verified:** the primary app uses UIKit application and scene delegates. AppDelegate initializes process-wide services
and
selects a scene configuration; SceneDelegate resolves incoming URL contexts and reconciles installed-app and widget
state as scenes foreground. LaunchViewController embeds SwiftUI onboarding/splash content and gates entry on async
database startup. (SideStore source: AltStore/AppDelegate.swift:62-78, 127-213, 283-296; AltStore/SceneDelegate.swift:
12-45;
AltStore/LaunchViewController.swift:16-43, 77-88.)

The primary navigation is still organized around UIKit controllers for My Apps, Browse, Sources and Settings, with
SwiftUI used for selected newer flows. AppDelegate also coordinates deep links, import handoff, background fetch,
notifications, image cache, widgets and self-reinstall recovery. (SideStore source: AltStore/iOS/Main.storyboard:1-45;
AltStore/My Apps/MyAppsViewController.swift:1-80; AltStore/Browse/BrowseViewController.swift:1-80;
AltStore/Sources/SourcesViewController.swift:1-80; AltStore/Settings/SettingsViewController.swift:1-80;
AltStore/AppDelegate.swift:127-213, 332-375, 657-686.)

**Verified:** the Xcode target graph includes the main SideStore app, AltWidgetExtension and SideBackup helper target.
The widget extension shares app-group data; SideBackup provides a separate backup/restore app workflow. No claim is made
that every build configuration embeds or executes every target. (SideStore source: AltStore.xcodeproj/project.pbxproj:
306-384,
914-941; SideStore/Widget/WidgetData/WidgetDataManager.swift:121-140;
SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift:43-58.)

**Not found in bounded search:** no application-wide Coordinator type was found under tracked Swift source in
AltStore/ and SideStore/. SwiftUI representable coordinators exist for UIKit interop, but that is not an app-level
navigation coordinator. The navigation/storyboard and controller ownership remain distributed.

### 6.2 Managers, operations, queues, and injection

AppManager is the main application façade for source fetch, IPA import, install, update, refresh, app lifecycle actions,
and pipeline creation. PipelineRunner maps a semantic AppOperation into ordered PipelineExecutionStep definitions;
PipelineExecutor executes those steps sequentially and fails by throwing from the current step. RefreshGroup collects
per-app outcomes, cancellation and progress for grouped operations. (SideStore source: AltStore/Managing
Apps/AppManager.swift:268-340,
444-520, 523-577, 579-653; SideStore/Core/Operations/AppOperation.swift:13-44;
SideStore/Core/Operations/OperationStepDefinition.swift:35-88, 258-279;
SideStore/Core/Operations/PipelineExecutor.swift:18-50, 293-296;
SideStore/Core/Operations/PipelineRunner.swift:236-310, 313-378;
SideStore/Core/Operations/RefreshGroup.swift:13-59.)

Despite the legacy “Operation” naming, the current execution layer is mostly async Swift operations and task groups,
not a single Foundation OperationQueue pipeline. Source refresh and batch app refresh launch task-group work. The
pipeline’s inner steps are flat and sequential by design. (SideStore source:
AltStore/Managing Apps/AppManager.swift:268-338; SideStore/Core/Operations/OperationStepDefinition.swift:35-38;
SideStore/Core/Operations/PipelineExecutor.swift:18-50; SideStore/Core/Operations/PipelineRunner.swift:102-145.)

Dependency injection is local and partial: PipelineRunner accepts progress, context, and logging protocols; sign-in
accepts selected handler/flow inputs. Core managers remain static/shared singletons, so device/auth/database
dependencies
are not consistently replaceable at the application boundary. (SideStore source:
SideStore/Core/Operations/PipelineRunner.swift:13-45; SideStore/Core/Operations/PipelineExecutionHandler.swift:12-30;
SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:18-55.)

### 6.3 Current architecture diagram

```mermaid
flowchart TD
    App["UIKit AppDelegate / SceneDelegate"]
    Launch["LaunchViewController<br/>SwiftUI onboarding / splash"]
    UI["UIKit tabs and view controllers<br/>selected SwiftUI panels"]
    AM["AppManager"]
    PR["PipelineRunner"]
    EX["PipelineExecutor"]
    OP["Ordered async operation steps"]
    DB["DatabaseManager / Core Data"]
    SS["SideSign<br/>auth, portal, profile, signing contracts"]
    DEV["Minimuxer / DeviceGateway<br/>pairing and device services"]
    EXT["AltWidgetExtension"]
    HB["SideBackup helper target"]
    App --> Launch --> DB
    App --> UI --> AM --> PR --> EX --> OP
    OP --> DB
    OP --> SS
    OP --> DEV
    DB --> EXT
    AM --> HB
```

This is a static responsibility map. It omits individual operation classes and does not imply synchronous calls,
successful device connectivity, or a guarantee that a background task completes.

## 7. Core Data Entity Inventory

### 7.1 Model versions and conventions

The model bundle contains the base AltStore model, versions 2–11, and versions 17_1–17_7. The current-version marker
selects AltStore 17_7. The current model has 19 entities. Attribute syntax below is name:type; ? means optional,
=value is an XML default, and “secure transformable” means the model names ALTSecureValueTransformer. It does not
mean this audit has proved every possible transformable payload is safe. (SideStore source:
AltStore/Core/Model/AltStore.xcdatamodeld/.xccurrentversion:1-8;
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:1-322.)

### 7.2 Complete current entity and attribute inventory

| Entity             | Attributes in current 17_7 model                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 | Purpose evidenced by names and consumers                                                                                                                                                            |
|--------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Account            | appleID:String; firstName:String; identifier:String; isActiveAccount:Boolean=NO; lastName:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 | Apple account display/identity record, active-account marker, and Team ownership. No password/token attribute.                                                                                      |
| AppID              | bundleIdentifier:String; expirationDate:Date?; features:Transformable (secure); identifier:String; name:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Registered developer portal App ID/capability metadata, owned by optional Team.                                                                                                                     |
| AppPermission      | appBundleID:String?; permission:String?; sourceID:String?; type:String; usageDescription:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | Catalog-reported app permission/privacy declaration, tied optionally to StoreApp.                                                                                                                   |
| AppScreenshot      | appBundleID:String?; deviceType:Int16=0; height:Int16?; imageURL:URI; sourceID:String?; width:Int16?                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | Catalog screenshot metadata, tied optionally to StoreApp.                                                                                                                                           |
| AppVersion         | appBundleID:String?; buildVersion:String?; channel:String?; date:Date; downloadURL:URI; localizedDescription:String?; maxOSVersion:String?; minOSVersion:String?; sha256:String?; size:Int64=0; sourceID:String?; version:String                                                                                                                                                                                                                                                                                                                                                 | Downloadable catalog release, optionally belonging to an app, latest-version pointer and release track.                                                                                             |
| InstalledApp       | appBundleFingerprint:String?; buildVersion:String?; bundleIdentifier:String; customBundleIdentifier:String?; certificateSerialNumber:String?; certificateStatusRaw:String?; expirationDate:Date; hasAlternateIcon:Boolean=NO; hasUpdate:Boolean=NO; installedDate:Date; isActive:Boolean=YES; isRefreshing:Boolean=NO; name:String; needsResign:Boolean=NO; refreshedDate:Date; resignedBundleIdentifier:String; storeBuildVersion:String?; useMainProfile:Boolean?; version:String                                                                                              | Installed/resigned application record, local refresh/certificate/update state, and relationships to team, catalog app, extensions, errors, release track. isRefreshing is transient in source code. |
| InstalledExtension | bundleIdentifier:String; customBundleIdentifier:String?; expirationDate:Date; installedDate:Date; name:String; refreshedDate:Date; resignedBundleIdentifier:String; version:String                                                                                                                                                                                                                                                                                                                                                                                               | Extension metadata owned by an installed parent app.                                                                                                                                                |
| LoggedError        | appBundleID:String; appName:String; code:Int32=0; date:Date; domain:String; operation:String?; userInfo:Transformable (secure)                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Error history with optional links to installed/catalog app.                                                                                                                                         |
| NewsItem           | appID:String?; caption:String; date:Date; externalURL:URI?; identifier:String; imageURL:URI?; isSilent:Boolean=YES; sortIndex:Int32=0; sourceIdentifier:String?; tintColor:Transformable? (secure); title:String                                                                                                                                                                                                                                                                                                                                                                 | Source and app news/promotion record.                                                                                                                                                               |
| PatreonAccount     | firstName:String?; identifier:String; isPatron:Boolean=NO; name:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | Patreon-oriented account/pledge association, not an Apple developer account.                                                                                                                        |
| Patron             | identifier:String; name:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Patron display record; no relationship is declared in the model.                                                                                                                                    |
| Pledge             | amount:Decimal=0; campaignURL:URI; identifier:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | Patreon pledge details, account, tiers and rewards.                                                                                                                                                 |
| PledgeReward       | identifier:String; name:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Reward child of a pledge.                                                                                                                                                                           |
| PledgeTier         | amount:Decimal=0.0; identifier:String; name:String?                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Tier child of a pledge.                                                                                                                                                                             |
| RefreshAttempt     | date:Date; errorDescription:String?; identifier:String; isSuccess:Boolean=YES                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | A global refresh-attempt summary record; no per-app or team relationship exists in the model.                                                                                                       |
| ReleaseTrack       | appBundleID:String?; sourceID:String?; track:String                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Catalog release channel grouping with optional installed/catalog app pointers and ordered releases.                                                                                                 |
| Source             | error:Transformable? (secure); featuredSortID:String?; groupID:String?; hasFeaturedApps:Boolean=NO; headerImageURL:URI?; iconURL:URI?; identifier:String; localizedDescription:String?; name:String; patreonURL:URI?; sourceURL:URI; subtitle:String?; tintColor:Transformable? (secure); version:Int64=1; websiteURL:URI?                                                                                                                                                                                                                                                       | Catalog source identity, display metadata, fetch error, apps, featured apps and news.                                                                                                               |
| StoreApp           | bundleIdentifier:String; category:String?; developerName:String; downloadURL:URI?; featuredSortID:String?; iconURL:URI; isHiddenWithoutPledge:Boolean=NO; isPledged:Boolean=NO; isPledgeRequired:Boolean=NO; localizedDescription:String; marketplaceID:String?; name:String; pledgeAmount:Decimal?; pledgeCurrency:String?; prefersCustomPledge:Boolean?; screenshotURLs:Transformable (secure); size:Int64=0; sortIndex:Int32=0; sourceIdentifier:String?; subtitle:String?; tintColor:Transformable? (secure); version:String?; versionDate:Date?; versionDescription:String? | Catalog application metadata, version snapshots, permission/screenshot lists and optional installed-app association.                                                                                |
| Team               | identifier:String; isActiveTeam:Boolean=NO; name:String; type:Int16=0                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | Developer team, account ownership, App IDs and installed-app associations.                                                                                                                          |

The “purpose” column uses the model relationships and call sites, not a claim that the app has executed each operation.
Entity and field definitions are in the current XML; generated NSManagedObject wrappers and workflows are indexed in
§25.

### 7.3 Constraints, uniqueness, and missing indexes

Current model uniqueness constraints are:

| Entity         | Model constraint                                |
|----------------|-------------------------------------------------|
| Account        | identifier                                      |
| AppID          | identifier                                      |
| AppPermission  | sourceID + appBundleID + type + permission      |
| AppScreenshot  | sourceID + appBundleID + imageURL               |
| AppVersion     | sourceID + appBundleID + version + buildVersion |
| InstalledApp   | resignedBundleIdentifier                        |
| NewsItem       | identifier + sourceIdentifier                   |
| PatreonAccount | identifier                                      |
| Patron         | identifier                                      |
| Pledge         | identifier                                      |
| PledgeReward   | identifier                                      |
| PledgeTier     | identifier                                      |
| RefreshAttempt | identifier                                      |
| ReleaseTrack   | sourceID + appBundleID + track                  |
| Source         | identifier                                      |
| StoreApp       | sourceIdentifier + bundleIdentifier             |
| Team           | identifier                                      |

InstalledExtension and LoggedError have no uniqueness constraint in the current model. These are Core Data model-level
constraints, not a guarantee of conflict-free application writes under every concurrency pattern. (SideStore source:
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:3-321.)

**Not found:** the current model XML has no fetchIndex or named fetchRequest declarations. This is a targeted search of
the current 17_7 model XML, not an assertion about SQLite’s internal indexes, runtime-generated constraints, or
fetch-request code declared in Swift. No application-level uniqueness beyond listed model constraints is assumed.

**Default/optionality notes:** XML does not mark an attribute optional unless shown above; absent explicit default is
reported as no model default, not as a Swift initializer default. Several legacy generated properties may provide
different runtime behavior or computed fallbacks; consult wrapper sources before changing semantics.

## 8. Core Data Relationships

### 8.1 Relationship inventory

The relationship graph below is taken only from the 17_7 model. 1 — 0..* and 0..1 — 0..* communicate the declared
to-one/to-many directions; delete rules are stated separately. The model does not declare a relationship for a
certificate, raw Keychain value, Apple session, pairing identity, or refresh-attempt-to-app link.

| Source relationship          | Inverse / destination        | Optionality and delete rule              |
|------------------------------|------------------------------|------------------------------------------|
| Account.teams                | Team.account                 | to-many; Cascade from Account to teams   |
| AppID.team                   | Team.appIDs                  | optional to-one; Nullify                 |
| AppPermission.app            | StoreApp.permissions         | optional to-one; Nullify                 |
| AppScreenshot.app            | StoreApp.screenshots         | optional to-one; Nullify                 |
| AppVersion.app               | StoreApp.versions            | optional to-one; Nullify                 |
| AppVersion.latestVersionApp  | StoreApp.latestVersion       | optional to-one; Nullify                 |
| AppVersion.releaseTrack      | ReleaseTrack.releases        | optional to-one; Nullify                 |
| InstalledApp.appExtensions   | InstalledExtension.parentApp | to-many; Cascade                         |
| InstalledApp.loggedErrors    | LoggedError.installedApp     | to-many; Nullify                         |
| InstalledApp.releaseTrack    | ReleaseTrack.installedApp    | optional to-one; Nullify                 |
| InstalledApp.storeApp        | StoreApp.installedApp        | optional to-one; Nullify                 |
| InstalledApp.team            | Team.installedApps           | optional to-one; Nullify                 |
| InstalledExtension.parentApp | InstalledApp.appExtensions   | optional to-one; Nullify                 |
| LoggedError.installedApp     | InstalledApp.loggedErrors    | optional to-one; Nullify                 |
| LoggedError.storeApp         | StoreApp.loggedErrors        | optional to-one; Nullify                 |
| NewsItem.source              | Source.newsItems             | optional to-one; Nullify                 |
| NewsItem.storeApp            | StoreApp.newsItems           | optional to-one; Nullify                 |
| PatreonAccount.pledges       | Pledge.account               | to-many; Cascade from account to pledges |
| Pledge.account               | PatreonAccount.pledges       | optional to-one; Nullify                 |
| Pledge.rewards               | PledgeReward.pledge          | optional to-many; Cascade                |
| Pledge.tiers                 | PledgeTier.pledge            | optional to-many; Cascade                |
| PledgeReward.pledge          | Pledge.rewards               | optional to-one; Nullify                 |
| PledgeTier.pledge            | Pledge.tiers                 | optional to-one; Nullify                 |
| ReleaseTrack.installedApp    | InstalledApp.releaseTrack    | optional to-one; Nullify                 |
| ReleaseTrack.releases        | AppVersion.releaseTrack      | ordered optional to-many; Cascade        |
| ReleaseTrack.storeApp        | StoreApp.releaseTracks       | optional to-one; Nullify                 |
| Source.apps                  | StoreApp.source              | ordered to-many; Cascade                 |
| Source.featuredApps          | StoreApp.featuringSource     | ordered optional to-many; Nullify        |
| Source.newsItems             | NewsItem.source              | ordered to-many; Cascade                 |
| StoreApp.featuringSource     | Source.featuredApps          | optional to-one; Nullify                 |
| StoreApp.installedApp        | InstalledApp.storeApp        | optional to-one; Nullify                 |
| StoreApp.latestVersion       | AppVersion.latestVersionApp  | optional to-one; Nullify                 |
| StoreApp.loggedErrors        | LoggedError.storeApp         | to-many; Nullify                         |
| StoreApp.newsItems           | NewsItem.storeApp            | to-many; Nullify                         |
| StoreApp.permissions         | AppPermission.app            | to-many; Cascade                         |
| StoreApp.releaseTracks       | ReleaseTrack.storeApp        | ordered optional to-many; Cascade        |
| StoreApp.screenshots         | AppScreenshot.app            | to-many; Cascade                         |
| StoreApp.source              | Source.apps                  | optional to-one; Nullify                 |
| StoreApp.versions            | AppVersion.app               | ordered to-many; Cascade                 |
| Team.account                 | Account.teams                | optional to-one; Nullify                 |
| Team.appIDs                  | AppID.team                   | to-many; Cascade                         |
| Team.installedApps           | InstalledApp.team            | to-many; Nullify                         |

The XML includes inverse declarations and ordered flags for the relationships shown. Only Source.apps,
Source.newsItems, StoreApp.versions, StoreApp.screenshots, StoreApp.releaseTracks, Source.featuredApps, and
ReleaseTrack.releases are declared ordered. Model lines for each entity are listed in §25. The diagram omits scalar
identifier fields intentionally; an equal bundle ID string is not a Core Data relationship.

### 8.2 Relationship diagram

```mermaid
erDiagram
    Account o|--o{ Team: teams_cascade
    Team o|--o{ AppID: appIDs_cascade
    Team o|--o{ InstalledApp: installedApps_nullify
    InstalledApp o|--o{ InstalledExtension: extensions_cascade
    InstalledApp o|--o{ LoggedError: errors_nullify
    InstalledApp o|--o| StoreApp: storeApp_nullify
    InstalledApp o|--o| ReleaseTrack: releaseTrack_nullify
    Source o|--o{ StoreApp: apps_cascade_ordered
    Source o|--o{ StoreApp: featuredApps_nullify_ordered
    Source o|--o{ NewsItem: news_cascade_ordered
    StoreApp o|--o{ AppVersion: versions_cascade_ordered
    StoreApp o|--o{ AppPermission: permissions_cascade
    StoreApp o|--o{ AppScreenshot: screenshots_cascade_ordered
    StoreApp o|--o{ LoggedError: errors_nullify
    StoreApp o|--o{ NewsItem: news_nullify
    StoreApp o|--o| AppVersion: latestVersion_nullify
    StoreApp o|--o{ ReleaseTrack: tracks_cascade_ordered
    ReleaseTrack o|--o{ AppVersion: releases_cascade_ordered
    PatreonAccount o|--o{ Pledge: pledges_cascade
    Pledge o|--o{ PledgeReward: rewards_cascade
    Pledge o|--o{ PledgeTier: tiers_cascade
```

The ER diagram shows the model’s app/catalog/account graph and pledge subgraph. Core Data has both sides of the
relationships in XML; the one direction drawn represents one declared inverse pair. It does not invent links between
RefreshAttempt, an installed app, a team, or certificate records.

## 9. Database Versions and Migrations

### 9.1 Available model and map history

The checked-in model bundle contains 18 versions: AltStore (base), AltStore 2 through 11, and AltStore 17_1 through
17_7. The 17_7 marker is selected. The available explicit mapping bundles are listed below; full XML ranges and policy
source paths appear in §25. (SideStore source: AltStore/Core/Model/AltStore.xcdatamodeld/.xccurrentversion:1-8.)

| Mapping bundle           | Custom policy evidence                                                |
|--------------------------|-----------------------------------------------------------------------|
| AltStoreToAltStore2      | StoreAppToStoreAppMigrationPolicy                                     |
| AltStore2ToAltStore3     | InstalledAppToInstalledAppMigrationPolicy                             |
| AltStore3ToAltStore4     | No custom entity policy found in mapping XML                          |
| AltStore4ToAltStore5     | InstalledAppToInstalledAppMigrationPolicy                             |
| AltStore5ToAltStore6     | No custom entity policy found in mapping XML                          |
| AltStore6ToAltStore7     | No custom entity policy found in mapping XML                          |
| AltStore8ToAltStore9     | No custom entity policy found in mapping XML                          |
| AltStore9ToAltStore10    | No custom entity policy found in mapping XML                          |
| AltStore10ToAltStore11   | StoreApp10ToStoreApp11Policy                                          |
| AltStore11ToAltStore17   | StoreApp and Source 11-to-17 policies                                 |
| AltStore11ToAltStore17_1 | StoreApp, Source, ReleaseTrack, and AppPermission 11-to-17_1 policies |
| AltStore17ToAltStore17_1 | AppPermission, StoreApp, ReleaseTrack, and Source 17-to-17_1 policies |

**Not found in the checked-in mapping bundle list:** an explicit AltStore7→AltStore8 map and explicit maps for
17_1→17_2 through 17_6→17_7. The migration manager contains an inferred mapping path. No runtime migration was
executed, so this inventory does not establish which combinations Core Data successfully migrates on supported iOS
versions.

### 9.2 Schema evolution

| Transition  | Model change visible in local versions                                                                                              | Interpretation                                                                           |
|-------------|-------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------|
| Base → 2    | NewsItem and PatreonAccount catalog records, source/news links and StoreApp catalog display changes                                 | Initial source/news and pledge-oriented catalog growth.                                  |
| 2 → 3       | Account, Team, InstalledApp and InstalledExtension; installed dates and ownership links                                             | Adds persistent Apple account/team and installed-app state.                              |
| 3 → 4       | AppID and Team.appIDs                                                                                                               | Adds developer-portal identifier records.                                                |
| 4 → 5       | InstalledApp certificate serial and active-state metadata                                                                           | Adds certificate and app activation bookkeeping.                                         |
| 5 → 6       | Source identifiers and related source/app/news identity links                                                                       | Moves catalog records toward source-qualified IDs.                                       |
| 6 → 7       | Source error field                                                                                                                  | Persists source-fetch failure state.                                                     |
| 7 → 8       | InstalledApp.isRefreshing, marked transient in generated model code                                                                 | Adds in-memory refresh display state, not durable pipeline recovery.                     |
| 8 → 9       | InstalledApp alternate-icon/update/re-sign flags                                                                                    | Adds app UI and update eligibility flags.                                                |
| 9 → 10      | Patron entity                                                                                                                       | Adds pledge/patron identity display data.                                                |
| 10 → 11     | AppVersion and LoggedError plus links and transformables                                                                            | Adds catalog version history and per-app/operation error records.                        |
| 11 → 17_1   | Larger catalog redesign: channels, permissions, screenshots, release tracks, pledge data and source/version-qualified relationships | Adds richer marketplace-style catalog and campaign metadata.                             |
| 17_1 → 17_2 | StoreApp.size changes from Int32 to Int64                                                                                           | Width correction for size; both files identify v17.1 as the user-defined version string. |
| 17_2 → 17_3 | Custom bundle identifier on installed app/extensions                                                                                | Persists renamed/resigned app identity data.                                             |
| 17_3 → 17_4 | Cross-signed/revoked booleans on InstalledApp                                                                                       | Tracks certificate status in schema.                                                     |
| 17_4 → 17_5 | InstalledApp↔ReleaseTrack association                                                                                               | Persists installed release channel.                                                      |
| 17_5 → 17_6 | Replaces status booleans with certificateStatusRaw                                                                                  | Encodes certificate state as a string.                                                   |
| 17_6 → 17_7 | Adds appBundleFingerprint                                                                                                           | Adds a cache/signature lookup key for the app payload.                                   |

The current user-defined model version string is v17.7. The Int32→Int64 change between 17_1 and 17_2 while both XML
files say v17.1 is a source-level version-label anomaly; it is not evidence by itself of a migration failure.
Additionally, historical mapping names refer to AltStore17, while the checked-in model version directories do not
contain an AltStore 17.xcdatamodel. Treat this as a maintenance question to resolve against the actual deployed stores,
not as proof of a broken migration.

### 9.3 Store initialization, migration, failure, and recovery

PersistentContainer places the SQLite store under the App Group’s Database directory. On non-tvOS, failure to resolve
the App Group is rejected when loading stores; a temporary “MissingAppGroupContainer” URL is only the default-directory
placeholder and is not used as a private fallback. Migration detection short-circuits to false if the group is missing,
but the later load path fails closed. (SideStore source:
AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:53-69, 77-119.)

On store incompatibility, the code validates compatibility/downgrade direction, then enters migration only when
NSPersistentStoreDescription.shouldMigrateStoreAutomatically is true. The inspected path did not explicitly assign
that property; do not assume a custom configured value from this source. Migration is detached/asynchronous and reports
failure by throwing. (SideStore source: AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:121-162,
204-209.)

The progressive migrator tries a direct explicit mapping, scans bundled source models for a migration chain, then falls
back to Core Data’s inferred mapping toward the requested destination. This uses an explicit NSMigrationManager path,
not merely one automatic lightweight-migration option. Each stage migrates to a temporary URL and replaces the
store only after stage completion; temporary-store cleanup errors are logged. Database startup coalesces concurrent
starts and clears its cached start task after a failed start. Launch UI retries startup up to three times and offers a
user-visible reset only on its designated migration/downgrade path. (SideStore source:
AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:211-312;
AltStore/Core/Model/DatabaseManager/DatabaseManager.swift:50-111;
AltStore/LaunchViewController.swift:77-88, 134-160.)

**Failure/recovery classification**

- **Verified:** migration failure is surfaced; generic source does not silently delete the original database and create
  a blank one.
- **Verified:** an explicit delete/recreate operation exists and destroys the SQLite store when invoked.
- **Inferred:** temporary destination and store-replacement design aims to preserve the previous store until the
  replacement step, but crash consistency and rollback are unverified.
- **Not found:** durable migration journal/recovery UI covering arbitrary interruption, backup/restore of the database
  around schema changes, or an automatic destructive fallback.
- **Unverified:** real-world compatibility for every historical model and current platform version; no migration test or
  database fixture was executed.

### 9.4 byStore database decision

An independent byStore should **not** reuse this schema or claim compatibility. The existing model encodes a different
product history, market/catalog features, Patreon content, persistent SideStore-specific state, and identity
assumptions.
A compact v1 model can represent installed app metadata, source/catalog records only if the product requires them,
operation history, and stable account/team references. Keep credentials, private keys and pairing data outside Core
Data. Adopt explicit versioned migrations from the first release and test preservation on fixture databases.

## 10. Persistent Identity and Storage

### 10.1 Identity layers

| Identity                  | Owner and representation                                                                                                        | Do not conflate with                                                |
|---------------------------|---------------------------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------|
| Apple Account             | Account record and global Keychain email/password/ADSID/token slots                                                             | Developer team or physical-device pairing                           |
| Developer team            | Team identifier/type/name and active marker; mapped to SideSign ALTTeam for portal operations                                   | Apple account login identity; one account may expose multiple teams |
| Signing identity          | Certificate plus matching private key and associated profile authorization; certificate serial can be reflected in InstalledApp | Account login token, team record, or device-pairing trust           |
| Apple device registration | Developer portal/device operation and provisioning-profile device scope                                                         | Pairing record used to establish device-service trust               |
| Device pairing            | Pairing plist files in Documents and active/preferred protocol in standard UserDefaults                                         | Apple account or signing-team identity                              |
| Application identity      | Original bundle ID, resigned/custom bundle IDs, app group, URL schemes, Keychain service                                        | Catalog source ID or developer team                                 |
| Anisette identity/state   | Device identifier and ADI blob in Keychain; selected config/header JSON in Library                                              | Apple Account ID or device UDID                                     |

### 10.2 App identity and storage boundaries

The SideStore xcconfig derives app bundle ID from ORG_IDENTIFIER and configuration, and derives APP_GROUP_IDENTIFIER
from the main bundle ID. The entitlement consumes that group. The pinned AltSideStore comparison changes product name,
organization and app ID to com.buburo.bystore, uses one ID for both debug/release, and derives the group from that ID.
This changes application and shared-container identity; it is not a transparent data migration. The SideStore app
registers sidestore and a product-bundle-qualified backup URL scheme; AltSideStore changes these to bystore and its
corresponding qualified backup scheme. This is configuration evidence, not proof that an external caller is trusted.
(SideStore source: Build.xcconfig:7-23; AltStore/AltStore.entitlements:13-16; AltStore/Info.plist:49-70.
AltSideStore comparison: Build.xcconfig:8-24; AltStore/Info.plist:51-73.)

SideStore’s database file is named SideStore.sqlite while a legacy AltStore.sqlite name is recorded. The persistent
container stores in the App Group’s Database subdirectory. Installed app payloads are stored under Apps/Payloads and
fingerprinted payload directories; backups use Backups/<resignedBundleIdentifier>. Resigned and original bundle
identifiers are both stored because the installed app’s Apple-visible identifier can differ from the original
catalog/import ID. (SideStore source: SideStore/AppConstants.swift:19-24;
AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:77-119;
AltStore/Core/Model/InstalledApp.swift:39-122, 181-190, 477-495;
Shared/Extensions/FileManager+SharedDirectories.swift:11-35.)

Cached data crosses several boundaries: payloads and app data under the shared App Group, staged/resigned files and
temporary imports under app/document/temp directories, Nuke image cache, and a self-reinstall handoff JSON file.
The main bundle identifier also determines Keychain service selection. A self-reinstall path serializes installed-app
metadata to the shared container and reconciles it after launch. (SideStore source:
SideStore/Core/Storage/CacheManager.swift:18-25, 74-106;
AltStore/AppDelegate.swift:332-375, 657-686;
SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:151-171;
AltStore/Core/Model/DatabaseManager/DatabaseManager.swift:202-375.)

KeychainAccess uses a service derived from the app’s bundle identifier, stores account credentials/tokens, signing
certificate material and several Anisette/device-related values, and sets accessibility/synchronization options.
Changing the bundle ID can make existing service-scoped items invisible to the new app identity unless there is an
authorized transfer strategy; the App Group change similarly disconnects shared database/files. (SideStore source:
AltStore/Core/Components/Keychain.swift:43-99, 106-175.)

Pairing files are distinct local Documents files, not Core Data or Keychain records in this flow. Selected protocol
state is standard UserDefaults. Anisette identifier and ADI blob use Keychain, while config/header JSON uses Library.
Widget data has its own shared preference suite. (SideStore source:
SideStore/Core/Pairing/PairingFileManager.swift:20-42, 88-117;
SideStore/Core/Anisette/AnisetteConfigManager.swift:49-82;
SideStore/Core/Anisette/OnDeviceAnisetteManager.swift:46-83;
SideStore/Widget/WidgetData/WidgetDataManager.swift:121-140.)

### 10.3 Persistence-boundary diagram

```mermaid
flowchart LR
    BID["Main bundle identifier"]
    BID --> KEY["Keychain service namespace"]
    BID --> GROUP["App Group entitlement"]
    GROUP --> DB["Database/SideStore.sqlite"]
    GROUP --> APPS["Apps/Payloads and backups"]
    GROUP --> STAGE["Self-reinstall handoff"]
    DOC["App Documents"]
    DOC --> PAIR["Pairing plist files"]
    STD["UserDefaults.standard"]
    STD --> PROTO["Active/preferred pairing protocol"]
    STD --> FLAGS["Background and UI flags"]
    LIB["Library"]
    LIB --> ANI["Anisette config/header JSON"]
    KEY --> SECRET["Credentials, tokens, certificate and ADI state"]
    BUNDLE["Bundle identifiers"]
    BUNDLE --> INSTALLED["Original / resigned / custom app IDs"]
    BUNDLE -. identity continuity is required for in - place access .-> GROUP
    BUNDLE -. service name depends on bundle ID .-> KEY
```

The diagram describes source-level locations and identity ties. It does not imply that every file can be restored,
shared across app identities, or migrated to an unrelated app container.

### 10.4 Identity change implications

- **Re-signing/self-update:** preserving the running product’s bundle ID, App Group entitlement, Keychain service and
  required URL schemes is central to continuity. The self-update reconciliation path is evidence that its own installed
  metadata and app binary are coupled.
- **App replacement:** a different bundle ID may create a different installed app and service namespace; a different
  App Group loses direct access to the old database/cache. Automatic adoption is not established.
- **Account switching:** AuthManager clears global Keychain sign-in fields and separately deactivates active Core Data
  Account/Team flags. It optionally retains certificate and Anisette state; the model does not contain account-scoped
  Keychain keys.
- **Team switching:** team selection must be paired with team-authorized certificates and provisioning profiles. A
  Team row is not the private key, and the app’s account login does not by itself prove signing authorization.
- **Restoration:** the database stores metadata and cache fingerprints; signing state and pairing are separate stores.
  Restoring the database alone is insufficient to restore credentials, local private keys, profiles, or device trust.

These are architectural implications of bundle/group/keychain/service source wiring, not verified outcomes of an
identity-migration experiment.

## 11. Application Installation Architecture

### 11.1 Current SideStore path

**IPA import and metadata.** AppManager resolves a URL/file target, opens an IPA through the archive abstraction, finds
Payload/*.app/Info.plist, extracts bundle ID/name, then converts it to an app model. Imported files are inspected before
being represented in the operation pipeline. (SideStore source: AltStore/Managing Apps/AppManager.swift:444-520.)

**Source selection/download.** Catalog applications and local imports both become AppProtocol/InstallTarget inputs.
The install pipeline begins with download, verify and cache, followed by staging and user customization. The source
catalog is not a prerequisite for local IPA import. (SideStore source:
AltStore/Managing Apps/AppManager.swift:444-486;
SideStore/Core/Operations/OperationStepDefinition.swift:39-60.)

**Preparation and signing.** The pipeline updates/checks signing certificate, removes unsupported extension data when
required, fetches per-bundle profiles, prepares extension identifiers, embeds certificate material and signs the
staged app tree. The archive is then created/exported and sent to the device. (SideStore source:
SideStore/Core/Operations/OperationStepDefinition.swift:39-60;
SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:193-210.)

**Device install and persistence.** InstallAppOperation validates context/signing inputs and provisioning presence,
uses the active authenticated team and device installation path, then updates the InstalledApp record and related
metadata after the device outcome. The exact device service contract belongs to Minimuxer, not the Core Data layer;
see [Minimuxer](MINIMUXER.md) and [IDevice](IDEVICE.md). (SideStore source:
SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:38-90, 92-210;
AltStore/Core/Model/InstalledApp.swift:124-185.)

### 11.2 Install flow diagram

```mermaid
flowchart TD
    I["IPA file or catalog app"]
    META["Inspect metadata / resolve bundle identity"]
    DL["Download when required"]
    VERIFY["Verify archive and app metadata"]
    CACHE["Cache payload"]
    STAGE["Stage isolated app bundle"]
    PREP["Customize IDs, extensions, icons and entitlements"]
    AUTH["Resolve account, active team and signing identity"]
    PROFILE["Register/check App IDs and fetch profiles"]
    SIGN["Sign app and extension bundles"]
    IPA["Rebuild and export IPA"]
    SEND["Transfer archive to paired device"]
    INSTALL["Device installation service"]
    DB["Persist InstalledApp metadata and cached payload state"]
    FAIL["Throw/map/log failure; current pipeline stops"]
    I --> META --> DL --> VERIFY --> CACHE --> STAGE --> PREP --> AUTH --> PROFILE --> SIGN --> IPA --> SEND --> INSTALL --> DB
    META -. bad input .-> FAIL
    VERIFY -. verification error .-> FAIL
    AUTH -. missing or unauthorized identity .-> FAIL
    PROFILE -. portal or profile error .-> FAIL
    SIGN -. signing error .-> FAIL
    INSTALL -. device service result or error .-> FAIL
```

This is the SideStore install pipeline’s stage order, not a claim that every install always performs a portal App ID
registration or that each failure is automatically rolled back. See the archive audit for ZIP handling and
reconstruction risks and the SideSign audit for signing inputs and native library boundaries.

### 11.3 Failure and recovery boundary

The sequential executor throws when a step fails; PipelineRunner catches, maps, logs, and records a per-app result.
Staging cleanup is itself a pipeline step at the successful end of install/re-sign. No durable operation journal makes
an interrupted install resumable. A failed device install can occur after archive preparation/signing; recovery is
retry from a new orchestration run after checking device and file state, not automatic stage resumption. (SideStore
source: SideStore/Core/Operations/PipelineExecutor.swift:18-50, 293-296;
SideStore/Core/Operations/PipelineRunner.swift:236-310;
SideStore/Core/Operations/OperationStepDefinition.swift:39-60.)

## 12. Refresh and Update Architecture

### 12.1 Separate workflows

| Workflow                   | Source sequence                                                                                                  | Credential/provisioning/device needs                                                                                                | Mutation                                                                                                                |
|----------------------------|------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------|
| Profile-only refresh       | update certificate; verify certificate without re-sign mode; fetch profiles; cache metadata; RefreshAppOperation | Authenticated Apple session and authorized signing identity/profile operation; paired device/service access to install profile data | Updates embedded provisioning profiles and InstalledApp expiration/refresh/certificate metadata; does not build an IPA. |
| Full re-sign/reinstall     | Stage; patch metadata; certificate/profile work; sign; build/export IPA; send; install; cache metadata; cleanup  | Signing certificate with private key, profiles, team context, device connection                                                     | Rebuilds and reinstalls application bundle.                                                                             |
| Catalog application update | Uses the install pipeline; context marks store update and reviews newly added permissions                        | Source release plus normal signing/install prerequisites                                                                            | Downloads and replaces app with release version; not equivalent to profile-only refresh.                                |
| Self-update                | Reinstall/update of the app’s own identity with staged metadata reconciliation                                   | Same app identity continuity plus signing/device path                                                                               | Replaces the manager app and reconciles its own Core Data record on relaunch.                                           |
| Background refresh attempt | Background fetch / App Intent invokes source checks and selected refresh operations                              | OS grant/time, app/background services, device path, account/team and profiles; varies by mode                                      | Best effort only; records RefreshAttempt/global results and not a durable scheduled guarantee.                          |

The exact profile-only sequence is OperationStepDefinition.refresh: updateAppCertificate, verifyCertificate,
fetchProvisioningProfiles, cacheResignedMetadata, refreshApp. The verifier is called with willResign: false in that
path. RefreshAppOperation installs profile bytes and updates app/extension metadata. It has no signing or IPA/archive
creation or upload step. (SideStore source: SideStore/Core/Operations/OperationStepDefinition.swift:82-88;
SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift:25-62;
SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:13-88.)

Full re-sign uses the separate resign sequence, whose stages include resignApp, createIPA, exportResignedIPA, sendApp,
and installApp. Store update maps to the install sequence. (SideStore source:
SideStore/Core/Operations/OperationStepDefinition.swift:62-79, 256-279.)

### 12.2 Profile-only refresh diagram

```mermaid
flowchart TD
    TRIGGER["User refresh or best-effort background trigger"]
    READY["Resolve installed app, active account/team and device readiness"]
    CERT["Update/select certificate"]
    CHECK["Verify identity authorization without willResign"]
    PROFILE["Fetch renewed provisioning profiles"]
    DEVICE["Install profile bytes through device gateway"]
    META["Update app/extension expiration and certificate status"]
    DONE["Per-app success result"]
    ERR["Per-app failure, error mapping/logging, no durable resume"]
    TRIGGER --> READY --> CERT --> CHECK --> PROFILE --> DEVICE --> META --> DONE
    READY -. missing prerequisite .-> ERR
    CERT -. portal or auth error .-> ERR
    CHECK -. invalid identity or profile .-> ERR
    PROFILE -. profile fetch error .-> ERR
    DEVICE -. device install error .-> ERR
```

The “profile-only” label describes the declared normal SideStore refresh workflow. A separate resign/reinstall or
catalog
update should not be described with the same label.

### 12.3 Triggers, states, and partial failure

Foreground refresh enters through AppManager/PipelineRunner. The background AppDelegate path calls source fetch and,
when enabled, obtains installed apps selected for background refresh. BackgroundRefreshAppsOperation detects running
apps and excludes them before refreshing. App Intents can request refresh, but the intent source uses bounded execution
and continuation/foreground messaging. (SideStore source: AltStore/AppDelegate.swift:403-477;
SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift:49-105;
AltStore/Intents/App Intents/RefreshAllAppsIntent.swift:103-229.)

Per-app progress and outcomes are aggregated by RefreshGroup. One app’s error is represented in its result and
LoggedError; there is no persisted stage enum from which interrupted pipeline execution can resume. RefreshAttempt is a
global summary with identifier, date, success and optional error description, not a per-app relationship. (SideStore
source: SideStore/Core/Operations/RefreshGroup.swift:13-59;
SideStore/Core/Operations/PipelineRunner.swift:236-310;
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:215-225.)

Cancellation propagates through Progress and async operation cancellation flags. The precise stop point depends on the
current step; already-installed profiles or completed device operations are not rolled back as a transaction. This
partial-completion consequence is an inference from ordered side-effecting steps and per-step cancellation, not an
executed failure experiment. (SideStore source:
SideStore/Core/Operations/AsyncOperation.swift:11-18, 21-91;
SideStore/Core/Operations/PipelineExecutor.swift:18-50;
SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:48-67.)

## 13. Source Catalog Architecture

### 13.1 Source format and update path

Source records hold a source URL, identifier, display metadata, error and app/featured/news relationships.
FetchSourceOperation
performs a reload request with a timeout, decodes JSON in a background context, validates the top-level/source identity,
filters duplicate apps and releases, and saves the merged records. Source and StoreApp decoders support legacy and newer
catalog field layouts. (SideStore source:
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:241-307;
SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:50-180, 183-260;
AltStore/Core/Model/Source.swift:19-21, 297-338;
AltStore/Core/Model/StoreApp.swift:258-310, 400-424.)

Source-level failures are captured as Source.error; AppManager aggregates per-source errors and persists sanitized
error data. An HTTP response is not proof that metadata is trusted: the inspected source-fetch path has schema and
identity checks, but no source-signature validation was found in that bounded search. Redirect/blocked-source checks
are present; trust remains URL/configuration policy rather than cryptographic catalog authority. (SideStore source:
SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:183-260;
AltStore/Managing Apps/AppManager.swift:268-340;
AltStore/Core/Model/Source.swift:297-338.)

### 13.2 Catalog data and optional product behavior

Catalog objects include app metadata, release/version rows, download URL, build/version dates, platform compatibility,
size/hash fields, permissions/privacy strings, screenshots, featured ordering, release tracks, news, and pledge-related
metadata. AppManager can fetch/update sources and resolve a catalog app into the install pipeline. Image assets are
cached separately; the Core Data model is the persistence layer for catalog records. (SideStore source:
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:139-159, 215-307;
AltStore/Managing Apps/AppManager.swift:268-340, 444-470;
AltStore/AppDelegate.swift:305-329.)

**Essential to basic sideloading:** validated local IPA import, metadata/bundle identity inspection, explicit user
selection, install pipeline, and installed-app state. A remote catalog is not a signing prerequisite.

**Optional for a minimal first release:** many sources, featured apps, news, Patreon/pledges, community catalogs,
release-channel browsing, remote screenshots, widgets, and catalog-specific permissions UI. Permissions that affect
signing/entitlements still require an explicit security policy even if the marketplace UI is omitted.

**Not found in bounded fetch flow:** a catalog signature, publisher key trust framework, or a cryptographic source
attestation requirement. Downloaded app archives must remain untrusted and independently inspected, bounded, staged,
signed and verified. See ARCHIVES.md for the source-level archive security audit.

## 14. Account and Developer-Team Models

Account stores Apple ID text, name fields, a persistent identifier and an active flag; it relates to Teams. Team stores
team identifier/name/type and active flag and owns AppID records, while InstalledApp can point to a Team. AppID stores
portal identifier, bundle ID, name, optional expiration, and transformable feature data. No password, Xcode token,
private
key, certificate bytes, or pairing blob is a Core Data Account/Team field in the current model. (SideStore source:
AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:3-28, 86-116, 308-321.)

SignInOperation collects credentials/authentication state through AuthManager and Keychain, obtains Apple account/team
objects through SideSign, and upserts Core Data Account/Team records. Multi-team selection is explicit; Account and Team
identifiers are not interchangeable. Active flags in Core Data are then the source used by AuthManager to resolve its
active team. (SideStore source:
SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:95-119, 145-170, 255-347;
SideStore/Core/Auth/AuthManager.swift:26-59, 121-138;
AltStore/Core/Model/DatabaseManager/DatabaseManager.swift:186-200.)

Signing identity lifecycle is different: CertificateManager retrieves certificate/private-key material through the
Keychain-facing layer; SideSign models/operations own Apple portal authorization, App ID registration, certificate
requests and provisioning profile data. SideStore operation context consumes those results and associates app metadata
with team/certificate status. See SIDESIGN.md for full cryptographic and portal-contract findings. (SideStore source:
SideStore/Core/Certificates/CertificateManager.swift:29-110, 129-182;
SideStore/Core/Operations/OperationStepDefinition.swift:39-59;
AltStore/Core/Model/InstalledApp.swift:124-185.)

Account switching clears or preserves specific Keychain entries according to AuthManager options, deactivates Core Data
account/team flags, and clears in-memory session caches. Team switching must re-check certificate/profile authorization.
Device pairing remains outside these operations. Do not persist an “account” abstraction that silently bundles together
Apple login, selected developer team, signing private key and paired-device trust.

## 15. Application State and Operation Pipelines

### 15.1 Explicit and implicit state

The code declares an AppOperation enum for install, update, reinstall, refresh, activate/deactivate, delete, backup,
restore, resign and remove. Each operation maps to a sequence of PipelineExecutionStep values. AsyncOperation exposes a
Progress object and cancellation state, while PipelineRunner/RefreshGroup own live task progress and per-app results.
(SideStore source: SideStore/Core/Operations/AppOperation.swift:13-44;
SideStore/Core/Operations/OperationStepDefinition.swift:35-88, 258-279;
SideStore/Core/Operations/AsyncOperation.swift:11-91;
SideStore/Core/Operations/RefreshGroup.swift:13-59.)

This is an explicit workflow graph, but it is not a durable persisted state machine. The current stage lives in the
running call/task and its Progress object. InstalledApp flags such as isActive, hasUpdate, needsResign and isRefreshing
are display/domain flags, not a complete transition log. RefreshAttempt and LoggedError preserve summaries rather than
resume tokens. **Inference:** process death can leave external side effects without corresponding completed metadata;
the app reconciles some installed-app/self-update state on relaunch, but no generic operation replay ledger was found.

### 15.2 Operation state table

| Operation     | Entry and progression                                                               | Cancellation/retry/partial completion                                                                         |
|---------------|-------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------|
| Download      | Install/update pipeline download step, with Progress                                | A failed step throws; retry starts through a new operation. Cache/stage cleanup is later in flow.             |
| Prepare       | Verify, cache, stage and customize                                                  | Staged changes may exist before signing; cleanup step runs only if pipeline reaches it.                       |
| Sign          | Certificate/profile preparation, then bundle signer                                 | Failure is thrown and mapped; no transaction rolls back certificate/profile portal effects.                   |
| Install       | IPA export, send, device install, metadata persistence                              | Device result/error is per app; local cache/database update may not be atomic with device-side install.       |
| Refresh       | Cert check, profile fetch, device profile install, metadata update                  | If profile injection partially succeeds, it is not undone; per-app failure is recorded.                       |
| Update        | Uses full install pipeline with update context                                      | Update can replace app before all local metadata has been reconciled; no durable multi-step journal.          |
| Remove/delete | AppOperation maps to remove/delete steps                                            | Different operations exist for local record/cache vs device removal; behavior must be chosen explicitly.      |
| Recover       | DB migration startup, installed-app reconciliation, self-reinstall metadata handoff | Recovery is targeted; no general recovery state machine or operation resumption found.                        |
| Fail          | PipelineRunner maps/logs errors and records per-app result                          | Retry policy is caller/UI driven; automatic bounded retry exists for database startup, not generic pipelines. |

Download/prepare/sign/install stages are grounded in the operation definitions and runner; cancellation semantics are
grounded in AsyncOperation and RefreshGroup. No runtime fault injection was performed.

### 15.3 State ownership recommendation

For byStore, model user-visible operation states explicitly at the orchestration boundary:
queued → validating input → preparing → signing → transferring → installing → persisting → succeeded/failed/cancelled.
Profile refresh should have its own state path and must never show signing/repackaging stages. Persist only enough
operation metadata for recovery and user explanation; avoid storing secrets or treating a transient Progress object as
durable truth. Make irreversible device/portal side effects explicit and idempotency-aware.

## 16. Background Execution

### 16.1 Mechanisms found

| Mechanism                              | Source-level behavior                                                                                                                    | Guarantee limit                                                                                                  |
|----------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------|
| Background fetch / remote notification | AppDelegate starts an extended service wrapper, ensures DB startup, fetches sources and optionally refreshes installed apps.             | OS-scheduled entry may be delayed, withheld, expired or limited; code path does not guarantee scheduled refresh. |
| UIKit background task                  | PipelineRunner requests a background assertion and ends it on expiration/defer.                                                          | Assertion grants finite continuation time and is not a durable worker.                                           |
| Audio keepalive                        | BackgroundTaskManager uses an audio engine/loop to extend work.                                                                          | Declared audio mode and a keepalive workaround are not a system guarantee or proof of policy approval.           |
| Location keepalive                     | BackgroundServiceManager can select a location service mode.                                                                             | Location permission/capability does not mean refresh will run at a desired time.                                 |
| Notifications                          | Remind user about background behavior and report refresh results/errors.                                                                 | Notifications communicate outcomes; they do not execute the work.                                                |
| App Intents / Shortcuts                | RefreshAllAppsIntent and install intent expose system-invoked paths; refresh intent enforces its own short budget/continuation behavior. | Invocation availability and execution time are OS/user controlled.                                               |
| App lifecycle / restoration            | Scene callbacks reconcile app state, update widgets, purge old errors and handle self-reinstall.                                         | This is reconciliation on callback, not automatic restoration of an interrupted pipeline stage.                  |

Background service enablement and mode are stored in UserDefaults; ensureBackgroundServicesStarted starts selected
audio/location service when configured. AppDelegate’s background fetch reports source fetch success separately from
refresh completion and can return while a refresh group continues under its task wrapper. (SideStore source:
SideStore/Core/BackgroundServices/BackgroundService.swift:11-91;
AltStore/AppDelegate.swift:403-477;
AltStore/Components/BackgroundTaskManager.swift:11-100;
SideStore/Core/Operations/PipelineRunner.swift:109-143;
AltStore/Intents/App Intents/RefreshAllAppsIntent.swift:103-229;
AltStore/Info.plist:230-247.)

BackgroundRefreshAppsOperation detects running apps through process notifications, filters those apps from the batch,
and saves a RefreshAttempt and a user notification. Expiration of the OS execution window can still interrupt
operations; there is no source evidence of a system guarantee or durable job continuation. (SideStore source:
SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift:49-105, 153-158, 160-245.)

**byStore recommendation:** omit audio/location keepalive and unattended refresh claims in the first release. Expose
manual refresh and clear expiration dates first. Consider App Intents and OS background refresh only after platform
policy review and physical-device validation.

## 17. UI Architecture

The inherited UI pattern combines a storyboard/tab-based UIKit shell, view controllers and fetched-result data sources
with SwiftUI hosting for onboarding and newer configuration/diagnostics. My Apps is the installed-app management
surface;
Browse and Sources consume source/catalog records; Settings exposes account, source, background, pairing, certificate,
and advanced device controls. AppViewController and AppDetailCollectionViewController render catalog app details and
permission/entitlement sections; MyAppsViewController attaches live Progress to install/update controls and presents
per-app errors. (SideStore source: AltStore/iOS/Main.storyboard:1-45;
AltStore/My Apps/MyAppsViewController.swift:1-80;
AltStore/Browse/BrowseViewController.swift:1-80;
AltStore/Sources/SourcesViewController.swift:1-80;
AltStore/Settings/SettingsViewController.swift:1-80;
AltStore/App Detail/AppViewController.swift:13-40, 66-99;
AltStore/App Detail/AppDetailCollectionViewController.swift:43-85;
AltStore/My Apps/MyAppsViewController.swift:713-765, 840-889, 902-940;
AltStore/LaunchViewController.swift:16-43.)

State ownership is split: Core Data/FetchedResultsDataSource drives persisted app/source rows; AppManager and
PipelineRunner own in-flight progress; global AuthManager/CertificateManager/DatabaseManager hold process-level
session state; operation handlers present prompts/errors. This preserves a responsive UI but couples UI actions to
database and device services through singleton managers. (SideStore source:
AltStore/Core/DataSources/FetchedResultsDataSource.swift:1-166;
AltStore/Managing Apps/AppManager.swift:444-520;
SideStore/Core/Operations/PipelineRunner.swift:28-45, 236-310;
SideStore/Core/Operations/PipelineExecutionHandler.swift:12-30.)

**Reusable interaction concepts:** show installed status separately from catalog availability; expose progress and
per-app result; ask for permission review during install/update; make pairing/account prerequisites visible before
device-dependent actions; provide a recoverable error route and onboarding check status. **Avoid copying wholesale:**
legacy tab/storyboard composition, Core Data objects as view models, deeply global manager access, Patreon/news
surfaces, nested advanced diagnostics, and controls that expose signing/device state without a focused first-release
need.

byStore should give the UI value-type or observable presentation state from use cases. Views should not own Core Data
context policy, Apple portal lifecycle, IPA staging, Keychain access, or device transport details.

## 18. SideStore versus AltSideStore

The comparison target is the pinned byStore-modified AltSideStore checkout, not a pristine upstream AltStore release.
Source evidence supports only the differences below.

| Area                                    | SideStore pin cd260851                                                                                                                                                                                                                                               | AltSideStore comparison pin b71105e                                                                                                                                                                                                                                                                       | Classification                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
|-----------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Lineage                                 | SideStore source/revision with SideStore product IDs and its pairing baseline.                                                                                                                                                                                       | Git metadata gives the SideStore pin as merge base; HEAD adds later changes.                                                                                                                                                                                                                              | **Verified** Git history.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| App identity                            | Product SideStore; ORG_IDENTIFIER com.SideStore; Debug ID appends development team; App Group follows main ID.                                                                                                                                                       | Product byStore; org com.buburo; Debug/Release use com.buburo.bystore; group follows it.                                                                                                                                                                                                                  | **Verified** Build.xcconfig diff.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| Application lifecycle/bootstrap         | UIKit AppDelegate/SceneDelegate and existing global service startup.                                                                                                                                                                                                 | Retains that shell; AppDelegate applies byStore SideSign configuration at startup and disables verbose AltSign/SideSign library logging. No new application-wide coordinator replaces the existing composition.                                                                                           | **Verified** paired sources: SideStore and AltSideStore `AltStore/AppDelegate.swift:127-145`; SideStore `AltStore/SceneDelegate.swift:12-45`.                                                                                                                                                                                                                                                                                                                                                                                                                         |
| Database model and model wrappers       | Current model 17_7; wrappers expose installed-app, Source and StoreApp behavior.                                                                                                                                                                                     | The 17_7 XML is unchanged, while wrapper code rebrands self-app records and the app URL/UTI identity. No schema compatibility claim follows from identical model XML.                                                                                                                                     | **Verified** model tree comparison and paired sources: SideStore `AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:1-322`, `AltStore/Core/Model/InstalledApp.swift:469-510`, `AltStore/Core/Model/StoreApp.swift:632-713`; AltSideStore same paths and ranges.                                                                                                                                                                                                                                                                            |
| Persistent container                    | SideStore error domain/messages and common migration code.                                                                                                                                                                                                           | Error domain/messages are branded for com.buburo.bystore; migration design remains structurally equivalent.                                                                                                                                                                                               | **Verified** paired sources: SideStore `AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:1-312`; AltSideStore same path and range.                                                                                                                                                                                                                                                                                                                                                                                                                       |
| Account and team lifecycle              | Core Data account/team abstractions and SignInOperation persist selected account/team records.                                                                                                                                                                       | The model and common account upsert path remain; AltSideStore additionally applies its SideSign header configuration before authentication, selectively clears cached Anisette ADI after recognized auth errors, and scopes device-registration evidence to a team after forcing a live UDID lookup.      | **Verified** source comparison: SideStore `SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:130-175, 190-255`, `SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift:17-88`; AltSideStore `SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:130-175, 190-255`, `SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift:17-103`, `SideStore/Core/Auth/SideSignConfigManager.swift:11-110`. These changes do not make Apple Account, team, signing identity, and device-pairing identity interchangeable.                     |
| LocalDevVPN return callback             | Opens `localdevvpn://enable?scheme=sidestore`; the SideStore plist registers `sidestore`.                                                                                                                                                                            | Copies the same `scheme=sidestore` callback, while its app plist registers `bystore`; LocalDevVPN opens the supplied scheme one second after handling the URL, without proving tunnel readiness.                                                                                                          | **Verified source-level integration mismatch**, not runtime-tested. SideStore: `SideStore/Views/Onboarding/OnboardingView.swift:332`, `AltStore/Info.plist:56-59`; AltSideStore: `SideStore/Views/Onboarding/OnboardingView.swift:316`, `AltStore/Info.plist:58-61`; LocalDevVPN: `LocalDevVPN/LocalDevVPNApp.swift:21-34`. byStore should pass its registered callback scheme and then re-evaluate route and device-service readiness.                                                                                                                               |
| Pairing persistence                     | Reads Documents pairing file, parses with Minimuxer parser, uses standard defaults; saving removes prior destination before atomic write.                                                                                                                            | Injects defaults/path, validates key presence and types, rejects ambiguous files, saves atomically and verifies readback.                                                                                                                                                                                 | **Verified** SideStore source: SideStore/Core/Pairing/PairingFileManager.swift:29-41, 88-117; AltSideStore source: SideStore/Core/Pairing/PairingFileManager.swift:21-29, 97-160.                                                                                                                                                                                                                                                                                                                                                                                     |
| Onboarding/readiness                    | The completion screen treats a saved pairing file as the setup-complete condition and shows Apple ID state separately.                                                                                                                                               | Adds live readiness reporting for imported/loaded pairing, device connection, registration, signing identity, provisioning, and a separately recorded successful installation; boot management also reports pairing recovery state.                                                                       | **Verified** paired sources: SideStore `SideStore/Views/Onboarding/OnboardingView.swift:645-700`, `SideStore/AppBootManager.swift:33-95`; AltSideStore `SideStore/Views/Onboarding/OnboardingView.swift:619-725`, `SideStore/AppBootManager.swift:19-148`. The source explicitly says onboarding does not itself verify installation.                                                                                                                                                                                                                                 |
| Certificate provisioning and revocation | The flow already resolves/reuses an active certificate, fetches portal inventory, and presents a certificate-selection flow. Its custom-certificate bypass checks team text in certificate subject/issuer, and the free-team cancel path warns that apps may expire. | Tightens reuse to a locally available matching private key authorized for the selected team, tracks confirmed portal-limit state per team, preserves a “keep” path, and checks revocation selection against portal inventory. The UI adds an explicit second confirmation naming certificates and impact. | **Verified** paired sources: SideStore `SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift:50-100, 145-192`, `SideStore/SideStore/Handlers/SignInFlowHandler.swift:447-515`; AltSideStore `SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift:81-188, 209-234`, `SideStore/SideStore/Handlers/SignInFlowHandler.swift:467-508`. This is a modification of an existing flow, not an AltSideStore-only feature.                                                                                                                                       |
| Signing authorization                   | ResignAppOperation passes profiles and signer to ALTSigner without the comparison’s all-profile team/identity guard in this function.                                                                                                                                | Checks nonempty profiles, team IDs, and certificate authorization before ALTSigner.                                                                                                                                                                                                                       | **Verified** SideStore source: SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:191-195; AltSideStore source: SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:193-209.                                                                                                                                                                                                                                                                                                                                                     |
| Source catalog/self-update behavior     | Constants point to SideStore-hosted catalog/update URLs; source fetching uses the shared fetch/merge/filter pipeline.                                                                                                                                                | Constants point to a byStore distribution source and enable self-updates; source seeding is rebranded, and the fetch operation has an explicit no-self-update compatibility branch.                                                                                                                       | **Verified** paired sources: SideStore `SideStore/AppConstants.swift:38-44`, `SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:50-80`, `AltStore/Core/Model/Source.swift:350-370`; AltSideStore `SideStore/AppConstants.swift:38-48`, `SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:50-80`, `AltStore/Core/Model/Source.swift:350-370`. Configuration does not itself prove a request succeeded or that catalog metadata is signed.                                                                             |
| Install and profile refresh             | Full install and separate profile-only refresh pipeline.                                                                                                                                                                                                             | The operation-step definitions and PipelineRunner remain unchanged at these pins; AltSideStore adds pre-sign profile/team authorization checks and emits readiness/diagnostics for installation, while preserving the same install and profile-only refresh step order.                                   | **Verified** paired sources: SideStore and AltSideStore `SideStore/Core/Operations/OperationStepDefinition.swift:35-88, 256-279`, `SideStore/Core/Operations/PipelineRunner.swift:236-310`; SideStore `SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:57-83`, AltSideStore `SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:57-83`, and `SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:190-209`. Targeted Git comparison found no changes in the operation-step definitions or PipelineRunner. |
| UI/diagnostics                          | UIKit shell and setup completion UI; existing pairing and certificate prompts.                                                                                                                                                                                       | Adds byStore readiness summaries and setup diagnostics in onboarding/settings, improved pairing recovery, and certificate decision/revocation prompts.                                                                                                                                                    | **Verified** paired onboarding and handler sources above plus AltSideStore `SideStore/Core/Auth/SetupDiagnostics.swift:1-33`; exact behavior remains unexecuted.                                                                                                                                                                                                                                                                                                                                                                                                      |
| Background execution                    | Background fetch/services/App Intents are present.                                                                                                                                                                                                                   | The same declared mechanisms remain in the checked app delegate/service files; no source change proves more reliable scheduling.                                                                                                                                                                          | **Verified** paired sources: SideStore and AltSideStore `AltStore/AppDelegate.swift:403-477`, `SideStore/Core/BackgroundServices/BackgroundService.swift:11-91`; delivery guarantees **Unverified**.                                                                                                                                                                                                                                                                                                                                                                  |
| Error handling                          | Pipeline maps/logs errors into per-app results and LoggedError; user-facing messages refer to SideStore.                                                                                                                                                             | The common pipeline/error mapping remains, operation/source error text is rebranded, and new structured setup diagnostics report pairing, registration, provisioning, signing and installation states.                                                                                                    | **Verified** paired sources: SideStore and AltSideStore `SideStore/Core/Operations/PipelineRunner.swift:236-310`, `SideStore/Core/Operations/Errors/OperationError.swift:50-115`, `SideStore/Core/Operations/Errors/SourceError.swift:78-110`; AltSideStore `SideStore/Core/Auth/SetupDiagnostics.swift:1-33`. Exhaustive equivalence outside compared files is not claimed.                                                                                                                                                                                          |

The comparison worktree has 881 insertions and 489 deletions across 35 files relative to the SideStore comparison
base at the time inspected; the count is descriptive of that local diff, not a semantic measure. Distinct changes are
not attributed to AltStore upstream.

## 19. Security and Privacy

### 19.1 Findings

| Priority          | Finding                                                                                                                                                                                                                                                    | Evidence and confidence                                                                                                                                                                                                                                                                                                                                                                                                 | byStore action                                                                                                                                                                    |
|-------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| P0 design gate    | App bundle ID is coupled to Keychain service namespace; App Group is derived from app identity and contains the database/payload state. Identity changes can strand credentials/data.                                                                      | **Verified** configuration and Keychain/container paths; consequence is **Inferred**. SideStore source: Build.xcconfig:17-23; AltStore/Core/Components/Keychain.swift:43-99; PersistentContainer.swift:77-119.                                                                                                                                                                                                          | Freeze IDs/group/Keychain policy before data release; add explicit export/import and recovery design before any identity change.                                                  |
| P0 design gate    | Global credential slots and active Core Data account/team flags are separate stores and not visibly namespaced per Apple account. Account changes could leave retained certificate/Anisette state.                                                         | **Verified** Keychain/AuthManager code. SideStore source: AltStore/Core/Components/Keychain.swift:43-99, 151-175; SideStore/Core/Auth/AuthManager.swift:61-96, 194-218.                                                                                                                                                                                                                                                 | Partition account secrets or enforce one explicit active identity; clear/retain each credential class deliberately.                                                               |
| P0 input boundary | Imported/downloaded IPA and source catalog fields feed archive, plist and UI logic. The archive audit reports specific path/resource-limit concerns; this audit does not repeat that full analysis.                                                        | **Verified** import path; see ARCHIVES.md for parser/extraction details. SideStore source: AltStore/Managing Apps/AppManager.swift:473-520.                                                                                                                                                                                                                                                                             | Treat all files/metadata as hostile; enforce size/path limits, isolated staging and independent output verification.                                                              |
| P1                | Source catalog validation checks schema/identity/duplicates and blocked URLs, but cryptographic source signing was not found in the inspected fetch path.                                                                                                  | **Not found** in bounded search of FetchSourceOperation and Source decode path, not a global proof. SideStore source: SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:183-260.                                                                                                                                                                                                                | Make source trust policy explicit; never treat a source download as trusted signing input.                                                                                        |
| P1                | Pairing plist contains device-service trust material and is stored as a Documents file; protocol choice is in standard UserDefaults. The pinned AltSideStore adds validation/atomic write, but does not move secrets into an independent vault.            | **Verified** location and code; file protection/backup exclusion not established here. SideStore source: SideStore/Core/Pairing/PairingFileManager.swift:20-42, 44-58; AltSideStore source: SideStore/Core/Pairing/PairingFileManager.swift:122-160.                                                                                                                                                                    | Define file protection, backup policy, import validation, redacted diagnostics, and explicit reset semantics.                                                                     |
| P1                | Error userInfo and Source.error use secure transformable transformer in the model, but sensitive payload redaction and transformer threat model need separate confirmation.                                                                                | **Verified** transformable model declarations; complete payload safety **Unverified**. SideStore source: AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:128-159, 241-265.                                                                                                                                                                                                                 | Persist normalized error codes/messages; redact tokens, headers, private-key data, URLs with credentials and userInfo.                                                            |
| P1                | App update/self-reinstall writes serialized app metadata in the shared group and reconciles on launch. This data is integrity-sensitive because it can influence installed identity/cache state.                                                           | **Verified** handoff path; malicious modification model not tested. SideStore source: SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:151-171; AltStore/AppDelegate.swift:657-686.                                                                                                                                                                                                               | Version and validate handoff schema; use atomic writes and restrict fields; do not use it to transport credentials.                                                               |
| P2                | URL schemes/deep links dispatch source/import actions and file import accepts external URLs with security-scoped access. Bounded source audit did not prove all scheme handlers validate origins/contents consistently.                                    | **Verified** entry points; whole-scheme security review not performed. SideStore source: AltStore/AppDelegate.swift:19-27, 252-258, 332-375; AltStore/SceneDelegate.swift:16-27.                                                                                                                                                                                                                                        | Validate scheme, file type, origin and content; avoid trust based on filename or URL alone.                                                                                       |
| P1 conditional    | SideSign's verbose authentication trace includes the DSID and decrypted IDMS token. The SideStore logger emits verbose messages only when enabled; official SideStore exposes a toggle, while AltSideStore explicitly disables SideSign logging at launch. | **Verified source path; runtime log emission not observed.** Both app pins point to SideSign `752d1ef`. SideSign source: `Dependencies/SideSign/Sources/DeveloperPortal/Authentication.swift:183-191`, `Dependencies/SideSign/Sources/Logging.swift:12-20, 48-56`; SideStore toggle: `SideStore/Views/Settings/Diagnostics/DeveloperOptionsView.swift:116`; AltSideStore startup: `AltStore/AppDelegate.swift:133-137`. | Remove secret values from messages at source; retain the AltSideStore-style default-off behavior only as defense in depth, and verify release sinks without emitting credentials. |
| P2                | Remaining app debug logs can include operation/source/app context. This row does not certify SideSign's separate conditional token log above or prove that all sinks redact sensitive fields.                                                              | **Unverified** globally; bounded app-level logging search only.                                                                                                                                                                                                                                                                                                                                                         | Centralize structured redaction and audit release log sinks before distribution.                                                                                                  |

### 19.2 Database and migration safety

Uniqueness constraints and temporary-store replacement help structure persistence and migration, but they are not a
backup/restore guarantee. The explicit reset path deletes data, and migration support includes many custom policies.
Corrupt-store behavior, crash-interruption recovery and preservation of every historical fixture remain untested.
**Confidence: Verified source control flow; runtime integrity: Unverified.**

### 19.3 Trust-domain separation

Apple account authentication, developer team authorization, local signing identity, Apple device registration, and
pairing trust are separate authorities. A Core Data Team record cannot authorize a private key; a paired device cannot
prove Apple portal authorization; an Apple login cannot grant device-service pairing. byStore should model these as
distinct capability checks and error domains.

## 20. Licensing and Attribution

Both pinned app checkouts contain GNU Affero General Public License version 3 text in their root LICENSE files. Older
source headers identify Riley Testut and 2019 dates; later SideStore files carry SideStore authorship/copyright headers,
and the comparison checkout adds explicit byStore modification notices. (SideStore source: LICENSE:1-8;
AltStore/AppDelegate.swift:1-7; AltStore/Core/Model/Account.swift:1-7;
SideStore source: SideStore/AppConstants.swift:1-8;
AltSideStore comparison: LICENSE:1-8; SideStore/AppConstants.swift:1-3.)

This is evidence of the license text present in these checkouts and of retained attribution notices. It does not prove
which AltStore upstream revision was copied, the full authorship of every file, or the exact historical grant for each
contribution. This audit makes no legal conclusion about compatibility or distribution obligations.

An independently written byStore implementation can adopt general product and architecture concepts without copying
the audited source. Direct source reuse, including generated/model/migration code or substantial copied UI, needs a
separate license and attribution review. Preserve license notices and source attribution if any covered code is reused.
The provenance limitation is not permission to remove existing notices.

## 21. byStore Architecture Recommendations

### 21.1 Minimal responsibility boundaries

| Boundary            | v1 responsibility                                                                                      | Explicitly keep out                                                                                                |
|---------------------|--------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------|
| Application state   | Small observable app/session state, selected workflow, readiness and recovery status                   | Core Data objects as global UI state; one global “authenticated” boolean that implies signing and device readiness |
| Persistence         | Versioned, independent metadata store; app/source/version and operation summaries only as required     | SideStore schema compatibility; tokens/private keys/pairing secrets in the database                                |
| Apple accounts      | Auth session lifecycle and account selection through a narrow auth service                             | Persisting passwords/tokens in model rows or coupling account ID to team ID                                        |
| Developer teams     | Selected team and capability/authorization query through signing adapter                               | Assuming an account has only one team or that Team row is signing authority                                        |
| Signing identity    | Certificate/private-key inventory and explicit valid identity selection                                | Treating a portal certificate as usable without matching private key and team authorization                        |
| Provisioning        | Profile fetch/validation and app-ID/capability mapping                                                 | Hidden implicit profile fallback or silent team switching                                                          |
| IPA management      | Import/download, inspect, validate, stage in isolated temp root, build and independently verify output | AppManager singleton owning archive policy; unbounded extraction; trusting source metadata                         |
| Archive processing  | One archive service with explicit input/output limits, containment, cleanup and validation             | Multiple incidental ZIP stacks or use of parser internals as an app-level trust policy                             |
| Device connectivity | Adapter exposing readiness, paired identity, install and profile injection outcomes                    | Pairing protocol details in UI or Apple Account model                                                              |
| Installation        | Explicit prepare/sign/package/transfer/install/persist phases with progress/error types                | Treating metadata save as proof the device install succeeded                                                       |
| Refresh             | Distinct profile-only flow and an explicit full-reinstall path if needed                               | Calling profile refresh a re-sign or IPA update                                                                    |
| Background work     | Best-effort requests with user-visible expiry/status and safe cancellation                             | Product guarantees based on audio/location modes or scheduled callback assumptions                                 |
| UI                  | Local import, installed apps, account/team readiness, progress and recovery                            | Patreon/news/featured catalog, widget/backup/JIT and broad diagnostics in first release                            |

### 21.2 Retain, replace, omit

**Retain as concepts:** stable app identity tracking; explicit account/team selection; pipeline stage visibility;
validation before signing; per-app errors; clear profile-only refresh; app metadata reconciliation after self-update;
separate pairing/device readiness.

**Replace:** the 19-entity Core Data schema; global singleton ownership; legacy database migration chain; broad catalog
protocol; implicit identity wiring; UI-controller-to-operation coupling; transient progress as the only workflow state.

**Omit from the first release unless product requirements change:** public catalog/browse/news/Patreon, source
marketplace, multiple release tracks, widgets, SideBackup helper, JIT, several background keepalive modes, custom
permissions marketplace UI, and legacy AltStore database import. Local IPA installation and manual app refresh are
independent of most of these.

SideSign, CodeSignKit and archive implementation choices must follow their own completed audits and validation gates.
Do not add a dependency simply because SideStore has it; justify each dependency by a concrete byStore contract.

### 21.3 Proposed byStore architecture

```mermaid
flowchart TD
    UI["Minimal SwiftUI presentation"]
    UC["Use-case orchestration<br/>explicit operation state"]
    STORE["Independent metadata store"]
    AUTH["Apple account / team adapter"]
    SIGN["Signing identity and provisioning adapter"]
    IPA["IPA inspection and bounded archive service"]
    DEVICE["Device readiness / pairing adapter"]
    INSTALL["Install use case"]
    REFRESH["Profile-only refresh use case"]
    VERIFY["Independent output verification"]
    BG["Optional best-effort background trigger"]
    UI --> UC
    UC --> STORE
    UC --> AUTH
    UC --> SIGN
    UC --> IPA
    UC --> DEVICE
    UC --> INSTALL
    UC --> REFRESH
    INSTALL --> IPA --> SIGN --> VERIFY --> DEVICE
    REFRESH --> SIGN
    REFRESH --> DEVICE
    BG -. requests work without an execution guarantee .-> UC
```

This is a proposed byStore decomposition (**Inferred/recommended**, not an existing implementation). The profile-only
refresh edge goes through profile provisioning and device profile installation; it does not pass through IPA packaging
or output verification.

## 22. Migration Strategy

### Recommendation: A — independent database, with no initial import

| Option                                         | Decision                                                  | Reason                                                                                                                               |
|------------------------------------------------|-----------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|
| A. Start with an independent database          | **Recommend**                                             | Clean product ownership and smaller schema; avoids inheriting legacy semantic drift and identity assumptions.                        |
| B. Import selected SideStore/AltSideStore data | Defer; if later needed, metadata-only and explicit opt-in | Mapping app IDs/teams and install records can be reviewed; Keychain access and device trust cannot be inferred from exported rows.   |
| C. Maintain schema compatibility               | Reject                                                    | Requires preserving 19 entities, uniqueness behavior, model history and hidden assumptions despite a new product identity.           |
| D. One-time migration tool                     | Defer until a concrete user need exists                   | Adds parsing, authorization, privacy, rollback and support obligations; only consider after field mapping and data ownership review. |

Start with a versioned byStore schema and normal forward migrations. If an import tool is later authorized, read an
exported source through a separate, read-only importer; validate each record, show a preview, map only non-secret
metadata, and write atomically into a fresh byStore store. Do not import Core Data SQLite/WAL files as the interface.
Do not copy Keychain records, signing private keys, certificates, pairing files, Anisette state or App Group containers.

| Dimension              | Independent database                                                 | Reuse/import implications                                                                                |
|------------------------|----------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------|
| Complexity             | One new model and controlled forward migrations                      | Legacy model imports require version detection/custom policies and long-lived compatibility support.     |
| Security               | Explicit data-minimization and clean trust boundaries                | Foreign store may contain stale errors, URLs, identifiers and transformables.                            |
| Reliability            | Fresh initialization can be tested from a known empty state          | SQLite/WAL migration across unrelated app IDs and schema versions is harder to make transactional.       |
| Ownership              | byStore controls schema and retention from day one                   | Reusing schema confuses product ownership and preserves unused catalog/business features.                |
| Identity compatibility | No expectation that old Keychain/App Group identity is accessible    | Bundle/App Group/service mismatch can strand or expose state; no safe automatic transfer is established. |
| Signing state          | Require account sign-in and revalidation of team/certificate/profile | Database metadata cannot prove private-key possession or current portal authorization.                   |
| Pairing state          | Re-pair/import using a validated byStore flow                        | Pairing records contain device trust material and may not be accessible in the new sandbox.              |
| Maintenance            | Small migration surface, explicit tests                              | Permanent legacy migration burden without guaranteed user benefit.                                       |

## 23. Validation Matrix

**All checks below are NOT EXECUTED.** This is a proposed acceptance matrix, not a result report. Runtime/device tests
were intentionally outside this documentation-only task.

| ID  | Scenario                      | Expected result                                                                                                 | Required environment                                                  | Acceptance criteria                                                                | Status       |
|-----|-------------------------------|-----------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------|------------------------------------------------------------------------------------|--------------|
| V01 | Fresh database initialization | Creates only the byStore store in its designated container; reports failure clearly if container is unavailable | Supported iOS simulator and physical device; empty data               | One valid schema/store, no fallback to an unintended private path                  | NOT EXECUTED |
| V02 | Forward schema migration      | Preserves all supported records and relationships                                                               | Fixtures for every shipped byStore model version                      | Field/relationship parity and no orphaned records                                  | NOT EXECUTED |
| V03 | Unsupported/downgrade schema  | Fails closed with actionable recovery and preserves original bytes                                              | Versioned fixtures and older app build                                | Original store remains recoverable; no silent reset                                | NOT EXECUTED |
| V04 | Corrupted SQLite/WAL store    | Reports corruption and offers documented backup/repair/reset path                                               | Corrupt fixtures, simulator/device filesystem                         | No silent destructive fallback; diagnostics redact sensitive data                  | NOT EXECUTED |
| V05 | Account switching             | Clears/partitions auth state by policy; selected account visible and reauthentication required as needed        | Two test Apple accounts                                               | No token/session leakage between identities                                        | NOT EXECUTED |
| V06 | Team switching                | Revalidates certificate/private-key/team/profile compatibility                                                  | Account with multiple developer teams and fixtures                    | No profile from one team used to sign for another                                  | NOT EXECUTED |
| V07 | App identity change           | Detects bundle/App Group/Keychain changes and refuses false continuity assumptions                              | Two signed app identities, upgrade/install matrix                     | Migration explicitly authorized; no inaccessible-state success claim               | NOT EXECUTED |
| V08 | Re-sign                       | Rewrites only supported bundle identifiers, signs every required bundle, verifies the result                    | Valid/invalid IPA fixtures and signing identity                       | Independent verification passes before output is installed/exported                | NOT EXECUTED |
| V09 | Self-update                   | Preserves app identity and recovers metadata after replacement                                                  | Two signed byStore releases on physical device                        | App relaunches, database and Keychain access remain correct                        | NOT EXECUTED |
| V10 | Profile-only refresh          | Installs renewed profiles without rebuilding/signing/replacing IPA                                              | Paired physical device, near-expiry test profile                      | Installed binary unchanged; profile and expiration metadata update                 | NOT EXECUTED |
| V11 | Full install                  | Import→inspect→sign→package→transfer→install→persist completes or reports exact failing phase                   | Physical device, test account/team, sample IPA                        | Device result agrees with persisted state; temporary files cleaned                 | NOT EXECUTED |
| V12 | Partial failures              | Failed phase produces a truthful result and safe retry path                                                     | Fault injection at portal, signing, transfer, install and DB save     | Completed external effects are reconciled; no false success or duplicate state     | NOT EXECUTED |
| V13 | Cancellation                  | Cancellation reaches active work and stops next stages                                                          | Instrumented operation pipeline and physical install mock/device      | No later stage starts; partial side effects are reported accurately                | NOT EXECUTED |
| V14 | Background expiration         | App stops/continues according to OS grant and records incomplete status                                         | Physical iOS devices, background fetch/intent invocation              | No refresh guarantee claim; no corrupt or falsely-successful state                 | NOT EXECUTED |
| V15 | Source import                 | Valid source is stored; duplicate and malformed records are rejected predictably                                | Local HTTP fixture server and signed/unsigned metadata fixtures       | URL, schema, identity and trust policy enforced; errors are actionable             | NOT EXECUTED |
| V16 | Invalid catalog metadata      | Invalid identifiers/URLs/versions cannot enter install flow                                                     | Fuzzed JSON fixtures and source fixtures                              | Invalid values rejected before download/signing                                    | NOT EXECUTED |
| V17 | Keychain accessibility        | Required credentials and private keys are accessible only under designed device lock/backup conditions          | Physical device, locked/unlocked states, restore tests                | Correct accessibility behavior; no secret in logs or database                      | NOT EXECUTED |
| V18 | Shared-container behavior     | App, widget/helper (if shipped) read only intended shared records                                               | Signed entitlements and physical device                               | Group IDs match; unauthorized group access fails closed                            | NOT EXECUTED |
| V19 | App restoration               | Restored metadata does not falsely imply credential, signing or pairing restoration                             | Device backup/restore and fresh-install matrix                        | App requests missing auth/pairing, then reconciles installed apps                  | NOT EXECUTED |
| V20 | iOS compatibility             | Storage, signing, device and background flows behave on the declared supported OS range                         | Minimum/current iOS physical devices and supported simulator runtimes | Each supported OS meets functional/security criteria; unsupported OS fails clearly | NOT EXECUTED |

## 24. Unresolved Questions

1. Which exact upstream altstoreio/AltStore revision corresponds to the earliest retained SideStore history?
   **Unverified**
   locally; resolving it would require later external evidence, explicitly outside this task.
2. What data stores and historical model versions exist in real installed AltStore/SideStore user bases? No deployed
   store
   was examined; migration risk cannot be quantified from XML alone.
3. Does every mapping policy and every Core Data automatic/inferred path preserve all historical fields on supported
   iOS releases? No migration execution was run.
4. Why do 17_1 and 17_2 both carry userDefinedModelVersionIdentifier v17.1, and why do mapping model names mention an
   AltStore17 model not present in the checked-in model directories?
5. What file-protection and backup-exclusion attributes apply to every credential, pairing, cache and self-update
   handoff file on a production device?
6. Are all userInfo/source error transformables sanitized by every producer and encrypted/protected as intended?
7. What are the exact lifecycle guarantees and product policy for each background audio/location technique on currently
   supported iOS versions?
8. Which URL schemes and external file-import paths are reachable in each release configuration, and what origin
   validation is enforced outside the cited handlers?
9. What subset of the app-management flow can be retained after implementing byStore-specific signing/device adapters?
   Static architecture does not prove feasibility or Apple acceptance.
10. What source notices and attribution obligations apply to any future direct reuse? Exact historical upstream
    provenance and contribution grants remain unverified; obtain legal review before reuse/distribution.

## 25. Source Reference Index

Source paths are relative to the named pinned checkout. Ranges are inclusive. “SideStore” and “AltSideStore” identify
which repository the path belongs to. Existing audit links point to the full native/archive/dependency evidence.

### Provenance and product identity

| Checkout     | Reference                                      | Claim supported                                                 |
|--------------|------------------------------------------------|-----------------------------------------------------------------|
| SideStore    | AltStore/AppDelegate.swift:1-7                 | Riley Testut source-header attribution and date on app delegate |
| SideStore    | AltStore/Core/Model/Account.swift:1-7          | Account model header attribution                                |
| SideStore    | SideStore/AppConstants.swift:1-8, 19-24, 38-44 | SideStore model/database naming and source URLs                 |
| SideStore    | Build.xcconfig:7-23                            | Product, bundle ID and App Group derivation                     |
| SideStore    | LICENSE:1-8                                    | Root AGPL-3.0 license text                                      |
| AltSideStore | Build.xcconfig:8-24                            | byStore product and bundle/group identity changes               |
| AltSideStore | LICENSE:1-8                                    | Root AGPL-3.0 license text                                      |

Git-metadata evidence (not line-numbered): SideStore initial retained commit 979eda65e176633d73e7c43e3cadf5559ce960b1
(2019-05-09, “Initial Commit”); Account/Core Data history commit c3a8abf8dc90699554c6f01fe58fe43e25da3209 (2019-05-20);
SideStore fork marker 073f2cb50ed5a0e82044ba6406b0fdb0cd9b0d03 (2026-06-16); AltSideStore comparison
HEAD b71105e804ee3184ed840be27d7664a327cb989e; local merge base cd260851ae99bf1fc946b123db24e89c8cd21dc6.
No exact altstoreio/AltStore commit was identified locally.

### Application architecture, operations, and UI

| Checkout  | Reference                                                                                            | Claim supported                                                     |
|-----------|------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------|
| SideStore | AltStore/AppDelegate.swift:62-78, 127-213, 283-296, 332-375, 403-477, 657-686                        | UIKit lifecycle, startup/deep links/background and self-reinstall   |
| SideStore | AltStore/SceneDelegate.swift:12-45, 62-84                                                            | Scene URL routing, foreground reconciliation and background cleanup |
| SideStore | AltStore/LaunchViewController.swift:16-43, 77-88, 134-160                                            | SwiftUI launch host, DB retry and reset UI                          |
| SideStore | AltStore.xcodeproj/project.pbxproj:306-384, 914-941                                                  | App, AltWidgetExtension and SideBackup targets                      |
| SideStore | AltStore/My Apps/MyAppsViewController.swift:1-80                                                     | My Apps controller                                                  |
| SideStore | AltStore/Browse/BrowseViewController.swift:1-80                                                      | Browse controller                                                   |
| SideStore | AltStore/Sources/SourcesViewController.swift:1-80                                                    | Sources controller                                                  |
| SideStore | AltStore/Settings/SettingsViewController.swift:1-80                                                  | Settings controller                                                 |
| SideStore | SideStore/Views/Onboarding/OnboardingView.swift:645-700                                              | Baseline setup completion check and Apple ID summary                |
| SideStore | SideStore/AppBootManager.swift:33-95                                                                 | Baseline pairing activation and prompt flow                         |
| SideStore | AltStore/AppDelegate.swift:127-145                                                                   | Baseline launch logging and service configuration                   |
| SideStore | AltStore/Core/DataSources/FetchedResultsDataSource.swift:1-166                                       | Fetched-results UI data source                                      |
| SideStore | AltStore/Managing Apps/AppManager.swift:268-340, 444-520, 523-577, 579-653                           | Source, import, install/update/refresh and app management façade    |
| SideStore | SideStore/Core/Operations/AppOperation.swift:13-44                                                   | Declared app-operation cases                                        |
| SideStore | SideStore/Core/Operations/OperationStepDefinition.swift:35-88, 256-279                               | Install/resign/refresh sequence definitions and mapping             |
| SideStore | SideStore/Core/Operations/PipelineExecutor.swift:18-50, 293-296                                      | Sequential step execution and thrown failure                        |
| SideStore | SideStore/Core/Operations/PipelineRunner.swift:13-45, 102-145, 236-378                               | Progress, background assertion, errors and operation context        |
| SideStore | SideStore/Core/Operations/AsyncOperation.swift:11-91                                                 | Async operation contract, progress/cancel state                     |
| SideStore | SideStore/Core/Operations/RefreshGroup.swift:13-59                                                   | Grouped per-app results and cancellation                            |
| SideStore | SideStore/Core/Operations/PipelineExecutionHandler.swift:12-30                                       | Handler abstraction boundary                                        |
| SideStore | SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:18-55, 95-119, 145-170, 255-347 | Injected auth inputs, account/team sign-in and upsert               |
| SideStore | SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift:17-88                                         | Baseline device-registration lookup and global registration flag    |
| SideStore | SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift:50-100, 145-192                          | Baseline certificate reuse, portal lookup and revocation path       |
| SideStore | SideStore/Handlers/SignInFlowHandler.swift:447-515                                                   | Baseline certificate revocation prompt and free-team warning        |
| SideStore | SideStore/Core/Operations/Errors/OperationError.swift:50-115                                         | Operation error descriptions                                        |
| SideStore | SideStore/Core/Operations/Errors/SourceError.swift:78-110                                            | Catalog source error descriptions                                   |

### Core Data, migration, storage, and identity

| Checkout  | Reference                                                                                                  | Claim supported                                                           |
|-----------|------------------------------------------------------------------------------------------------------------|---------------------------------------------------------------------------|
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/.xccurrentversion:1-8                                            | Current model version                                                     |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:1-322                         | All current entities, attributes, relationships, defaults and constraints |
| SideStore | AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:53-69, 77-119, 121-162, 204-312              | Store location, compatibility checks, migration chain and failure path    |
| SideStore | AltStore/Core/Model/DatabaseManager/DatabaseManager.swift:50-125, 186-200, 202-375                         | Explicit reset, startup coalescing, active records and app reconciliation |
| SideStore | AltStore/Core/Model/InstalledApp.swift:39-122, 124-185, 477-510                                            | Installed identity, metadata, relationships, app payload path             |
| SideStore | AltStore/Core/Model/InstalledExtension.swift:1-90                                                          | Extension model wrapper                                                   |
| SideStore | AltStore/Core/Model/Account.swift:1-66                                                                     | Account model wrapper                                                     |
| SideStore | AltStore/Core/Model/Team.swift:1-89                                                                        | Team model wrapper                                                        |
| SideStore | AltStore/Core/Model/AppID.swift:1-52                                                                       | Developer portal App ID wrapper                                           |
| SideStore | AltStore/Core/Model/StoreApp.swift:258-310, 400-424, 632-713                                               | Catalog decode/compatibility and self-app record/icon behavior            |
| SideStore | AltStore/Core/Model/Source.swift:19-21, 297-338, 350-370                                                   | Source identity, JSON decoding and seeded source behavior                 |
| SideStore | AltStore/Core/Model/LoggedError.swift:1-70, 100-140                                                        | Error records and user-facing operation mapping                           |
| SideStore | AltStore/Core/Model/RefreshAttempt.swift:1-59                                                              | Refresh history mapping                                                   |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore.xcdatamodel/contents:1-101                              | Base Core Data model                                                      |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 2.xcdatamodel/contents:1-136                            | Model version 2                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 3.xcdatamodel/contents:1-151                            | Model version 3                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 4.xcdatamodel/contents:1-166                            | Model version 4                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 5.xcdatamodel/contents:1-169                            | Model version 5                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 6.xcdatamodel/contents:1-172                            | Model version 6                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 7.xcdatamodel/contents:1-174                            | Model version 7                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 8.xcdatamodel/contents:1-174                            | Model version 8                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 9.xcdatamodel/contents:1-178                            | Model version 9                                                           |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 10.xcdatamodel/contents:1-187                           | Model version 10                                                          |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 11.xcdatamodel/contents:1-208                           | Model version 11                                                          |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_1.xcdatamodel/contents:1-315                         | Model version 17_1                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_2.xcdatamodel/contents:1-315                         | Model version 17_2                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_3.xcdatamodel/contents:1-318                         | Model version 17_3                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_4.xcdatamodel/contents:1-320                         | Model version 17_4                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_5.xcdatamodel/contents:1-322                         | Model version 17_5                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_6.xcdatamodel/contents:1-321                         | Model version 17_6                                                        |
| SideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:1-322                         | Model version 17_7                                                        |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStoreToAltStore2.xcmappingmodel/xcmapping.xml:1-425       | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore2ToAltStore3.xcmappingmodel/xcmapping.xml:1-487      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore3ToAltStore4.xcmappingmodel/xcmapping.xml:1-523      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore4ToAltStore5.xcmappingmodel/xcmapping.xml:1-536      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore5ToAltStore6.xcmappingmodel/xcmapping.xml:1-546      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore6ToAltStore7.xcmappingmodel/xcmapping.xml:1-544      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore8ToAltStore9.xcmappingmodel/xcmapping.xml:1-552      | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore9ToAltStore10.xcmappingmodel/xcmapping.xml:1-569     | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore10ToAltStore11.xcmappingmodel/xcmapping.xml:1-693    | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore11ToAltStore17.xcmappingmodel/xcmapping.xml:1-988    | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore11ToAltStore17_1.xcmappingmodel/xcmapping.xml:1-998  | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Mapping Models/AltStore17ToAltStore17_1.xcmappingmodel/xcmapping.xml:1-1006 | Explicit model map and entity policies                                    |
| SideStore | AltStore/Core/Model/Migrations/Policies/StoreAppPolicy.swift:11-25                                         | StoreApp legacy migration policy                                          |
| SideStore | AltStore/Core/Model/Migrations/Policies/InstalledAppPolicy.swift:12-58                                     | InstalledApp migration policy                                             |
| SideStore | AltStore/Core/Model/Migrations/Policies/StoreApp10ToStoreApp11Policy.swift:1-111                           | StoreApp 10-to-11 migration policy                                        |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17/Source11To17MigrationPolicy.swift:1-128                 | Source 11-to-17 migration policy                                          |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17/StoreApp11To17MigrationPolicy.swift:1-149               | StoreApp 11-to-17 migration policy                                        |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17_1/AppPermission11To17_1MigrationPolicy.swift:1-28       | AppPermission 11-to-17_1 policy                                           |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17_1/ReleaseTrack11To17_1MigrationPolicy.swift:1-26        | ReleaseTrack 11-to-17_1 policy                                            |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17_1/Source11To17_1MigrationPolicy.swift:1-23              | Source 11-to-17_1 policy                                                  |
| SideStore | AltStore/Core/Model/Migrations/Policies/v11-to-v17_1/StoreApp11To17_1MigrationPolicy.swift:1-62            | StoreApp 11-to-17_1 policy                                                |
| SideStore | AltStore/Core/Model/Migrations/Policies/v17-to-v17_1/AppPermission17To17_1MigrationPolicy.swift:1-100      | AppPermission 17-to-17_1 policy                                           |
| SideStore | AltStore/Core/Model/Migrations/Policies/v17-to-v17_1/ReleaseTrack17To17_1MigrationPolicy.swift:1-57        | ReleaseTrack 17-to-17_1 policy                                            |
| SideStore | AltStore/Core/Model/Migrations/Policies/v17-to-v17_1/Source17To17_1MigrationPolicy.swift:1-191             | Source 17-to-17_1 policy                                                  |
| SideStore | AltStore/Core/Model/Migrations/Policies/v17-to-v17_1/StoreApp17To17_1MigrationPolicy.swift:1-57            | StoreApp 17-to-17_1 policy                                                |
| SideStore | AltStore/Core/Components/Keychain.swift:43-99, 106-175                                                     | Keychain service, stored credentials/cert/Anisette values and clearing    |
| SideStore | SideStore/Core/Auth/AuthManager.swift:26-96, 121-138, 194-218                                              | Auth state, sign-out lifecycle and active-team lookup                     |
| SideStore | SideStore/Core/Certificates/CertificateManager.swift:29-110, 129-182                                       | Active signing-certificate cache                                          |
| SideStore | Shared/Extensions/FileManager+SharedDirectories.swift:11-35                                                | Shared container and backup path                                          |
| SideStore | SideStore/Core/Storage/CacheManager.swift:18-25, 74-106                                                    | Cached payload/resigned/temp directory roles                              |
| SideStore | SideStore/Core/Anisette/AnisetteConfigManager.swift:49-82                                                  | Anisette Keychain and Library JSON persistence                            |
| SideStore | SideStore/Core/Anisette/OnDeviceAnisetteManager.swift:46-83                                                | ADI blob reuse/update                                                     |
| SideStore | SideStore/Core/Pairing/PairingFileManager.swift:20-42, 44-60, 88-117                                       | Pairing file and protocol preference locations                            |
| SideStore | SideStore/Widget/WidgetData/WidgetDataManager.swift:121-140                                                | Widget shared-defaults boundary                                           |

### Install, refresh, source catalog, and background

| Checkout  | Reference                                                                                                    | Claim supported                                        |
|-----------|--------------------------------------------------------------------------------------------------------------|--------------------------------------------------------|
| SideStore | SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:38-90, 92-210                         | Install context, team/device result and persistence    |
| SideStore | SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:191-195                                | SideStore signer call without added comparison guard   |
| SideStore | SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift:13-88                                 | Profile bytes install and metadata-only refresh update |
| SideStore | SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift:25-62                          | Certificate verification mode                          |
| SideStore | SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:50-180, 183-260                    | Request/decode/merge/filter/blocked-source checks      |
| SideStore | SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift:49-105, 153-158, 160-245 | Running-app filtering, notifications and attempt save  |
| SideStore | AltStore/Components/BackgroundTaskManager.swift:11-100                                                       | Extended background wrapper                            |
| SideStore | SideStore/Core/BackgroundServices/BackgroundService.swift:11-91                                              | Audio/location service selector and lifecycle          |
| SideStore | AltStore/Intents/App Intents/RefreshAllAppsIntent.swift:103-229                                              | Refresh App Intent budget and continuation behavior    |
| SideStore | AltStore/Info.plist:230-247                                                                                  | Declared background modes                              |
| SideStore | SideStore/Core/Operations/PipelineOperations/StageBackupAppOperation.swift:43-58                             | SideBackup helper payload staging                      |

### AltSideStore comparison

| Checkout     | Reference                                                                                | Claim supported                                                                                            |
|--------------|------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------|
| AltSideStore | Build.xcconfig:8-24                                                                      | byStore product, bundle ID and App Group derivation                                                        |
| AltSideStore | AltStore/Info.plist:51-73                                                                | byStore URL scheme registrations                                                                           |
| AltSideStore | AltStore/Core/Model/AltStore.xcdatamodeld/AltStore 17_7.xcdatamodel/contents:1-322       | Current model XML; identical to SideStore's pinned current model                                           |
| AltSideStore | AltStore/Core/Model/InstalledApp.swift:469-510                                           | Rebranded app URL scheme and installed-app UTI                                                             |
| AltSideStore | AltStore/Core/Model/StoreApp.swift:632-713                                               | Current-bundle self-app icon and byStore self-app catalog record                                           |
| AltSideStore | AltStore/Core/Model/Source.swift:350-370                                                 | byStore source seed label                                                                                  |
| AltSideStore | AltStore/Core/Model/DatabaseManager/PersistentContainer.swift:1-312                      | Branded errors with structurally retained migration path                                                   |
| AltSideStore | SideStore/Core/Pairing/PairingFileManager.swift:21-29, 97-160                            | Injected file/defaults, ambiguity/key validation and atomic readback                                       |
| AltSideStore | SideStore/Views/Onboarding/OnboardingView.swift:619-725                                  | Live readiness summary, including explicit not-verified installation state                                 |
| AltSideStore | SideStore/AppBootManager.swift:19-148                                                    | Pairing activation/recovery diagnostics                                                                    |
| AltSideStore | SideStore/Core/Auth/SetupDiagnostics.swift:1-33                                          | Structured setup diagnostic event vocabulary                                                               |
| AltSideStore | SideStore/Core/Auth/SideSignConfigManager.swift:11-110                                   | byStore authentication-header defaults/sanitization and persisted config                                   |
| AltSideStore | SideStore/Core/Auth/Flows/DeviceRegistrationFlow.swift:17-103                            | Forced live UDID check and team-scoped device registration state                                           |
| AltSideStore | SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift:130-175, 190-255    | SideSign config application and selective ADI cleanup on recognized auth errors                            |
| AltSideStore | SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift:81-188, 209-234              | Usable identity selection, team-scoped limit handling and guarded revocation                               |
| AltSideStore | SideStore/Handlers/SignInFlowHandler.swift:467-508                                       | Keep-certificates choice and named second revocation confirmation                                          |
| AltSideStore | SideStore/Core/Operations/PipelineOperations/ResignAppOperation.swift:193-209            | Team/profile/certificate authorization check                                                               |
| AltSideStore | SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift:57-83             | Installation diagnostics and successful-install readiness record                                           |
| AltSideStore | SideStore/Core/Operations/Errors/OperationError.swift:50-115                             | byStore-branded operation error messages                                                                   |
| AltSideStore | SideStore/Core/Operations/Errors/SourceError.swift:78-110                                | byStore-branded source error messages                                                                      |
| AltSideStore | SideStore/AppConstants.swift:1-8, 38-48                                                  | Modified byStore source/self-update configuration                                                          |
| AltSideStore | SideStore/Core/Operations/OperationStepDefinition.swift:35-88, 256-279                   | Unchanged install/resign/refresh operation-step definitions                                                |
| AltSideStore | SideStore/Core/Operations/PipelineRunner.swift:236-310                                   | Common operation error/result mapping                                                                      |
| AltSideStore | SideStore/Core/Operations/StandaloneOperations/FetchSourceOperation.swift:50-80, 183-260 | Self-update compatibility branch and catalog validation path                                               |
| AltSideStore | AltStore/AppDelegate.swift:127-145, 403-477                                              | SideSign configuration/logging at startup; background fetch and notification hooks compared with SideStore |
| AltSideStore | SideStore/Core/BackgroundServices/BackgroundService.swift:11-91                          | Shared background-service selection/lifecycle                                                              |

## 26. Final Verdict

The local evidence proves that AltStore-era source history and Riley Testut-attributed files survive in SideStore’s
history, and that SideStore’s current architecture evolved into a larger UIKit/SwiftUI, Core Data, SideSign and
Minimuxer-based app-management system. It does not prove the exact upstream AltStore revision or the origin of every
present component. The pinned AltSideStore checkout is a SideStore descendant with byStore identity, pairing, readiness
and signing-safety modifications; it is not a suitable substitute for primary historical AltStore evidence.

The current Core Data schema has 19 entities and a multi-version migration chain, but its source-level breadth and
identity assumptions are poor defaults for an independent minimal app. byStore should begin with a fresh model,
explicitly separated identities and workflows, no legacy import, and a narrow v1 scope. It should preserve the
conceptual distinction between full installation and profile-only refresh, while replacing the old app’s global
manager coupling, expanded catalog schema and opportunistic background work with independently validated boundaries.

This audit is complete at the **static source** level for the requested local pins. It establishes no build success,
migration safety at runtime, signing acceptance, background reliability, physical-device install/refresh, or production
readiness. The audit documents can guide implementation planning, but those validation gates remain ahead.
